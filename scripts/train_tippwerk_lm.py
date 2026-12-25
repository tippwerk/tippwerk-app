#!/usr/bin/env python3
"""
Tippwerk Keyboard Language Model — End-to-End Training & GGUF Export Pipeline.

Trains a compact Llama-architecture (RMSNorm + RoPE + GQA + SwiGLU + tied embeddings) per-language
keyboard LM from scratch on open-licensed corpora and exports a llama.cpp-compatible GGUF
(Q4_0 / Q4_0_EMB8 / Q8_0 / F16) for Tippwerk (Sources/LatinLM) and `lmtest --bench/--eval`.

Pipeline stages (each resumable, all artifacts live in --out-dir):
  tokenizer  ByteLevel-BPE trained on the train split of the mix
  prepare    per-source uint16 token shards (<key>.pNNN.{train,val}.bin) with a hash-based
             train/val document split; sources can be prepared in parallel (--source/--part)
  evalset    eval_<lang>_chat.txt: ~2k held-out conversational sentences for `lmtest --eval`
  train      memmap mixture sampler with per-source repetition caps, WSD schedule with a
             conversational cooldown mix, per-source validation loss, resumable checkpoints
  export     GGUF

Local smoke test (Apple Silicon, few minutes):
  python scripts/train_tippwerk_lm.py --lang de --preset smoke --tokens 400000 \\
      --tokenizer-docs 2000 --micro-batch 16 --grad-accum 2 --eval-every 25 --n-parts 1 \\
      --out-dir /tmp/tippwerk-lm-smoke

Cloud runs: see scripts/modal_train.py and scripts/LM_TRAINING.md.
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import math
import queue
import random
import re
import struct
import sys
import threading
import time
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Dict, Iterator, List, Optional, Sequence, Tuple

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from tokenizers import Tokenizer, decoders, models, pre_tokenizers, trainers

# Optional hook invoked after every checkpoint/metrics write (Modal uses it to commit its Volume).
ON_CHECKPOINT: Optional[Callable[[], None]] = None

# ---------------------------------------------------------------------------
# Presets
# ---------------------------------------------------------------------------

@dataclass(frozen=True)
class ModelConfig:
    name: str
    vocab_size: int
    ctx_len: int
    d_model: int
    n_layers: int
    n_heads: int
    n_kv_heads: int
    ffn_dim: int
    rope_theta: float = 10000.0
    rms_eps: float = 1e-5

    @property
    def head_dim(self) -> int:
        return self.d_model // self.n_heads


PRESETS: Dict[str, ModelConfig] = {
    # Tiny ~5M model for local smoke testing of the full pipeline + GGUF export.
    "smoke": ModelConfig(
        name="smoke", vocab_size=8192, ctx_len=256,
        d_model=256, n_layers=4, n_heads=4, n_kv_heads=2, ffn_dim=704,
    ),
    # Compact ~30M model: secondary languages / cheap pilot runs.
    "small": ModelConfig(
        name="small", vocab_size=32768, ctx_len=256,
        d_model=384, n_layers=10, n_heads=6, n_kv_heads=2, ffn_dim=1024,
    ),
    # Flagship ~46M model for DE & EN.
    "base": ModelConfig(
        name="base", vocab_size=32768, ctx_len=256,
        d_model=512, n_layers=10, n_heads=8, n_kv_heads=4, ffn_dim=1408,
    ),
    # Larger ~78M model.
    "large": ModelConfig(
        name="large", vocab_size=32768, ctx_len=256,
        d_model=640, n_layers=12, n_heads=10, n_kv_heads=2, ffn_dim=1728,
    ),
}

# ---------------------------------------------------------------------------
# Data recipes
# ---------------------------------------------------------------------------

@dataclass(frozen=True)
class DatasetSource:
    key: str
    repo: str
    config: Optional[str]
    weight: float                 # share of the main (stable-LR) phase
    cooldown_weight: float        # share during the final LR-decay phase
    kind: str = "text"            # text | opus | oasst | local
    lang_key: Optional[str] = None
    max_epochs: float = 4.0       # hard cap on how often this source's unique tokens are repeated
    filler: bool = False          # absorbs the share freed by capped (too small) sources
    chat_filter: bool = False     # keep only conversational (1st/2nd-person heavy) documents
    partition: Tuple[int, int] = (0, 1)  # (index, count) file-level split keeps sources disjoint
    parallel: int = 1             # suggested number of parallel prepare workers
    val_per_mille: int = 5        # hash-based held-out share of documents
    eval_source: bool = False     # held-out docs feed the conversational eval set
    split: str = "train"
    min_chars: int = 12           # shorter docs are dropped (line sources: short messages count)
    sample_per_mille: int = 1000  # line sources: share of line groups kept (spreads a budget over the file)
    max_lines: int = 1            # line sources: consecutive lines per doc (1..max_lines, by hash)


def _recipe(fw_repo: str, fw_cfg: str, wiki_cfg: str, opus_cfg: str, opus_key: str, oasst_lang: str,
            chat: bool = True) -> List[DatasetSource]:
    srcs = [
        DatasetSource("web", fw_repo, fw_cfg, 0.50, 0.30, filler=True, max_epochs=2.0,
                      partition=(0, 2) if chat else (0, 1), parallel=16),
        DatasetSource("wiki", "wikimedia/wikipedia", wiki_cfg, 0.12, 0.05, max_epochs=2.0, parallel=4),
        DatasetSource("opus", "Helsinki-NLP/opus-100", opus_cfg, 0.13, 0.15, kind="opus",
                      lang_key=opus_key, val_per_mille=10, eval_source=True),
        DatasetSource("oasst", "OpenAssistant/oasst2", None, 0.05, 0.10, kind="oasst",
                      lang_key=oasst_lang, val_per_mille=40, eval_source=True),
    ]
    if chat:
        srcs.append(DatasetSource("web_chat", fw_repo, fw_cfg, 0.20, 0.40, max_epochs=2.0,
                                  chat_filter=True, partition=(1, 2), parallel=16, eval_source=True))
    return srcs


LANG_RECIPES: Dict[str, List[DatasetSource]] = {
    "de": _recipe("HuggingFaceFW/fineweb-2", "deu_Latn", "20231101.de", "de-en", "de", "de"),
    "en": _recipe("HuggingFaceFW/fineweb", "sample-10BT", "20231101.en", "de-en", "en", "en"),
    "fr": _recipe("HuggingFaceFW/fineweb-2", "fra_Latn", "20231101.fr", "en-fr", "fr", "fr"),
    "es": _recipe("HuggingFaceFW/fineweb-2", "spa_Latn", "20231101.es", "en-es", "es", "es"),
    "it": _recipe("HuggingFaceFW/fineweb-2", "ita_Latn", "20231101.it", "en-it", "it", "it"),
    "pt_br": _recipe("HuggingFaceFW/fineweb-2", "por_Latn", "20231101.pt", "en-pt", "pt", "pt-BR"),
    "ru": _recipe("HuggingFaceFW/fineweb-2", "rus_Cyrl", "20231101.ru", "en-ru", "ru", "ru"),
}

# First/second-person words used to pick conversational web documents (forums, comments, blogs).
CHAT_WORDS: Dict[str, frozenset] = {
    "de": frozenset("ich du mir mich dir dich wir uns euch ihr mein meine meinen meinem dein deine deinen".split()),
    "en": frozenset("i you me my your we us i'm you're i've i'll don't".split()),
    "fr": frozenset("je tu moi toi nous vous mon ma mes ton ta tes j'ai c'est".split()),
    "es": frozenset("yo tú me te mi mis nosotros vosotros estoy tengo".split()),
    "it": frozenset("io tu mi ti me te noi voi mio mia sono ho".split()),
    "pt_br": frozenset("eu você me te meu minha nós estou tenho".split()),
    "ru": frozenset("я ты мне меня тебе тебя мы нас вы мой моя твой".split()),
}
CHAT_MIN_RATIO = 0.035

SAMPLE_PROMPTS: Dict[str, List[str]] = {
    "de": ["Ich bin ", "Wir sehen uns ", "Danke für die ", "Sag mir einfach ", "Ich bin gleich im "],
    "en": ["I am ", "See you ", "Thanks for the ", "Let me know ", "I'm in a "],
    "fr": ["Je suis ", "Merci pour ", "On se voit "],
    "es": ["Estoy ", "Gracias por ", "Nos vemos "],
    "it": ["Sono ", "Grazie per ", "Ci vediamo "],
    "pt_br": ["Eu estou ", "Obrigado pela ", "A gente se vê "],
    "ru": ["Я сейчас ", "Спасибо за ", "Увидимся "],
}

BOS_TOKEN = "<|begin_of_text|>"
EOS_TOKEN = "<|end_of_text|>"
PAD_TOKEN = "<|pad|>"
BOS_ID = 0
EOS_ID = 1
PAD_ID = 2
# Reserved for in-model autocorrect / swipe (typed-letter tokens + correction markers),
# including German umlauts/ß. Fixed IDs 3..66 so a correction-capable fine-tune can reuse base shards.
CORRECTION_TOKENS = (["<XBU>", "<XBC>", "<XEC>", "<XC0>"]
                     + [f"<CHAR_{c}>" for c in "ABCDEFGHIJKLMNOPQRSTUVWXYZ"]
                     + ["<CHAR_AE>", "<CHAR_OE>", "<CHAR_UE>", "<CHAR_SS>"])
RESERVED_TOKENS = CORRECTION_TOKENS + [f"<|reserved_{i}|>" for i in range(64 - 3 - len(CORRECTION_TOKENS))]
SPECIAL_TOKENS = [BOS_TOKEN, EOS_TOKEN, PAD_TOKEN] + RESERVED_TOKENS


def recipe_for(lang: str, local_texts: Sequence[Path] = (), local_weight: float = 0.0) -> List[DatasetSource]:
    if lang not in LANG_RECIPES:
        raise ValueError(f"Unsupported language '{lang}'. Available: {sorted(LANG_RECIPES)}")
    srcs = list(LANG_RECIPES[lang])
    if local_texts and local_weight > 0:
        srcs.append(DatasetSource("local", "local", None, local_weight, local_weight * 1.5, kind="local",
                                  max_epochs=4.0, val_per_mille=20, eval_source=True))
    return srcs


# Correction examples (typo_noise.py) derived from the conversational train shards; only used by
# fine-tunes that name it in --mix.
TYPO_SOURCE = DatasetSource("typo", "derived", None, 0.0, 0.0, kind="typo", max_epochs=3.0)
# Same examples, plus a key mix per typed letter (typo.pNNN.{split}.mix.bin, see typo_noise.key_mix).
TYPOMIX_SOURCE = DatasetSource("typomix", "derived", None, 0.0, 0.0, kind="typo", max_epochs=3.0)
# typomix plus words cut while typing (partial marker, see typo_noise.partial_sample).
TYPOPART_SOURCE = DatasetSource("typopart", "derived", None, 0.0, 0.0, kind="typo", max_epochs=3.0)
# typopart plus real-word slips and more of the weak kinds (typo_noise.KINDS_REAL).
TYPOREAL_SOURCE = DatasetSource("typoreal", "derived", None, 0.0, 0.0, kind="typo", max_epochs=3.0)
# Short conversational lines, only used by fine-tunes that name them in --mix (each line or a few
# consecutive lines is a document, so the model also learns how messages start):
#   subs        OPUS OpenSubtitles v2018 monolingual (legacy; NOT used in shipped open builds)
#   tatoeba     Tatoeba sentences (CC-BY 2.0 FR): short everyday sentences
#   wildchat    allenai/WildChat-1M (ODC-BY): authentic human user turns only (non-toxic, short)
#   synth_chat  Local synthetic everyday messenger dialogues (Apache 2.0 + CC-BY 4.0 SODA seeds)
DIALOG_SOURCES: Dict[str, List[DatasetSource]] = {
    "de": [
        DatasetSource("subs", "https://object.pouta.csc.fi/OPUS-OpenSubtitles/v2018/mono/de.txt.gz", None,
                      0.0, 0.0, kind="lines", lang_key="subs", max_epochs=2.0, parallel=4, val_per_mille=5,
                      eval_source=True, min_chars=2, sample_per_mille=500, max_lines=4),
        DatasetSource("tatoeba", "https://downloads.tatoeba.org/exports/per_language/deu/deu_sentences.tsv.bz2",
                      None, 0.0, 0.0, kind="lines", lang_key="tsv3", max_epochs=4.0, val_per_mille=10,
                      eval_source=True, min_chars=2),
        DatasetSource("wildchat", "allenai/WildChat-1M", None, 0.0, 0.0, kind="wildchat",
                      lang_key="German", max_epochs=4.0, parallel=4, val_per_mille=20,
                      eval_source=True, min_chars=6),
        DatasetSource("synth_chat", "local", None, 0.0, 0.0, kind="local",
                      max_epochs=4.0, parallel=1, val_per_mille=20,
                      eval_source=True, min_chars=6),
    ],
    "en": [
        DatasetSource("subs", "https://object.pouta.csc.fi/OPUS-OpenSubtitles/v2018/mono/en.txt.gz", None,
                      0.0, 0.0, kind="lines", lang_key="subs", max_epochs=2.0, parallel=4, val_per_mille=5,
                      eval_source=True, min_chars=2, sample_per_mille=200, max_lines=4),
        DatasetSource("tatoeba", "https://downloads.tatoeba.org/exports/per_language/eng/eng_sentences.tsv.bz2",
                      None, 0.0, 0.0, kind="lines", lang_key="tsv3", max_epochs=4.0, val_per_mille=10,
                      eval_source=True, min_chars=2),
        DatasetSource("wildchat", "allenai/WildChat-1M", None, 0.0, 0.0, kind="wildchat",
                      lang_key="English", max_epochs=4.0, parallel=4, val_per_mille=20,
                      eval_source=True, min_chars=6),
        DatasetSource("synth_chat", "local", None, 0.0, 0.0, kind="local",
                      max_epochs=4.0, parallel=1, val_per_mille=20,
                      eval_source=True, min_chars=6),
    ],
}
TYPO_KEYS = ("typo", "typomix", "typopart", "typoreal")
MIX_KEYS = ("typomix", "typopart", "typoreal")  # with key mixes
PARTIAL_KEYS = ("typopart", "typoreal")  # with words cut while typing
PARTIAL_SHARE = 0.35  # typopart: extra partial example per sampled word (single words of 4+ letters)
MIX_SLOTS = 4  # per token: MIX_SLOTS alphabet indices (255 = none) + MIX_SLOTS weights (/255), uint8
TYPO_FROM = ("web_chat", "opus", "oasst")


def apply_mix(sources: Sequence[DatasetSource], mix: str, lang: str = "de") -> List[DatasetSource]:
    """--mix "typo=0.35,web_chat=0.3,web=0.25": same weights for main and cooldown phase; web fills."""
    weights = {k.strip(): float(v) for k, v in (kv.split("=") for kv in mix.split(",") if kv.strip())}
    pool = list(sources) + [t for t in (TYPO_SOURCE, TYPOMIX_SOURCE, TYPOPART_SOURCE, TYPOREAL_SOURCE) if t.key in weights]
    pool += [d for d in DIALOG_SOURCES.get(lang, []) if d.key in weights]
    return [dataclasses.replace(s, weight=weights[s.key], cooldown_weight=weights[s.key], filler=s.key == "web")
            for s in pool if weights.get(s.key, 0) > 0]


def source_by_key(lang: str, key: str, local_texts: Sequence[Path] = (), local_weight: float = 0.0) -> DatasetSource:
    for s in recipe_for(lang, local_texts, local_weight):
        if s.key == key:
            return s
    raise KeyError(f"Unknown source '{key}' for lang '{lang}'")

# ---------------------------------------------------------------------------
# Text cleaning & single-pass source streams
# ---------------------------------------------------------------------------

_MULTI_SPACE = re.compile(r"[ \t]{2,}")
_MULTI_NL = re.compile(r"\n{3,}")
_URL_RE = re.compile(r"https?://\S+|www\.\S+")
_WORD_RE = re.compile(r"[^\W\d_]+(?:'[^\W\d_]+)?")


def clean_text(text: str, min_chars: int = 12) -> Optional[str]:
    if not text:
        return None
    text = text.replace("\r\n", "\n").replace("\r", "\n").strip()
    if len(text) < min_chars:
        return None
    # Strip bare URLs so the keyboard doesn't predict URL fragments.
    if "http" in text or "www." in text:
        text = _URL_RE.sub("", text)
    text = _MULTI_SPACE.sub(" ", text)
    text = _MULTI_NL.sub("\n\n", text).strip()
    if len(text) < min_chars:
        return None
    # Reject code dumps / tables / symbol soup (>35% non-letter/space).
    sample = text[:512]
    letters = sum(1 for c in sample if c.isalpha() or c.isspace())
    if letters / len(sample) < 0.65:
        return None
    return text


def is_chatty(text: str, lang: str) -> bool:
    vocab = CHAT_WORDS.get(lang)
    if not vocab:
        return True
    words = [w.lower() for w in _WORD_RE.findall(text[:6000])]
    if len(words) < 20:
        return False
    return sum(1 for w in words if w in vocab) / len(words) >= CHAT_MIN_RATIO


def is_val_doc(text: str, per_mille: int) -> bool:
    return zlib.crc32(text[:256].encode("utf-8", "ignore")) % 1000 < per_mille


def _iter_local(paths: Sequence[Path]) -> Iterator[str]:
    for p in paths:
        with p.open("r", encoding="utf-8", errors="ignore") as f:
            buf: List[str] = []
            for line in f:
                s = line.strip()
                if s:
                    buf.append(s)
                if (not s and buf) or len(buf) >= 20:
                    yield "\n".join(buf)
                    buf = []
            if buf:
                yield "\n".join(buf)


_SUB_SKIP = re.compile(r"[♪#\[\]<>{}|]|untertitel|subtitle|übersetzung|opensubtitles|synchro", re.I)


def _download(url: str, max_retries: int = 10) -> Path:
    """Downloads `url` once per container to /tmp (resumes nothing; retries on errors)."""
    import urllib.request

    dest = Path("/tmp") / ("dl-" + str(zlib.crc32(url.encode())) + "-" + url.rsplit("/", 1)[-1])
    if dest.exists():
        return dest
    for attempt in range(1, max_retries + 1):
        try:
            tmp = Path(str(dest) + ".part")
            with urllib.request.urlopen(url, timeout=120) as r, tmp.open("wb") as f:
                while True:
                    chunk = r.read(1 << 20)
                    if not chunk:
                        break
                    f.write(chunk)
            tmp.replace(dest)
            return dest
        except Exception as e:
            if attempt == max_retries:
                raise
            print(f"[warn] download {url}: {e}; retry {attempt}", file=sys.stderr, flush=True)
            time.sleep(min(60, 5 * attempt))
    return dest


def _iter_lines(src: DatasetSource, part: int, n_parts: int) -> Iterator[str]:
    """Docs of 1..max_lines consecutive lines from a downloaded text file (gz/bz2/plain); lines are
    cleaned per source (lang_key "subs": subtitle dashes/credits, "tsv3": third TSV column)."""
    import bz2
    import gzip

    path = _download(src.repo)
    opener = gzip.open if path.name.endswith(".gz") else bz2.open if path.name.endswith(".bz2") else open
    seen: set = set()
    buf: List[str] = []
    want = 1
    group = 0

    def take() -> Optional[str]:
        nonlocal group, want
        doc = "\n".join(buf)
        g = group
        group += 1
        want = 1 + zlib.crc32(f"{g}".encode()) % src.max_lines
        if g % n_parts != part or zlib.crc32(doc.encode("utf-8", "ignore")) % 1000 >= src.sample_per_mille:
            return None
        h = zlib.crc32(doc.lower().encode("utf-8", "ignore"))
        if h in seen:  # subtitle files repeat lines (several versions of the same film)
            return None
        if len(seen) < 20_000_000:
            seen.add(h)
        return doc

    with opener(path, "rt", encoding="utf-8", errors="ignore") as f:
        for line in f:
            if src.lang_key == "tsv3":
                cols = line.rstrip("\n").split("\t")
                line = cols[2] if len(cols) >= 3 else ""
            line = line.strip()
            if src.lang_key == "subs":
                line = line.lstrip("-–— ").strip()
                if not line or _SUB_SKIP.search(line) or not any(c.isalpha() for c in line):
                    if buf:  # a break in the dialogue ends the doc
                        d = take()
                        buf = []
                        if d:
                            yield d
                    continue
            if not line:
                continue
            buf.append(line)
            if len(buf) >= want:
                d = take()
                buf = []
                if d:
                    yield d
    if buf:
        d = take()
        if d:
            yield d


_WILDCHAT_SKIP = re.compile(
    r"```|<html|<div|def |function |SELECT |INSERT |"
    r"^(?:write a|translate |summarize |act as |as an ai|schreibe (?:mir )?eine?[nm]? |"
    r"übersetze |fasse .* zusammen|erstelle eine?[nm]? |erkläre .* ausführlich)",
    re.I,
)


def _extract_wildchat(row: dict, lang_key: Optional[str]) -> Optional[str]:
    """Extracts short, non-toxic human user turns from allenai/WildChat-1M (ODC-BY)."""
    if row.get("toxic"):
        return None
    if lang_key and row.get("language") != lang_key:
        return None
    conv = row.get("conversation")
    if not isinstance(conv, list):
        return None
    turns: List[str] = []
    for t in conv:
        if not isinstance(t, dict) or t.get("role") != "user":
            continue
        msg = (t.get("content") or "").strip()
        if not (6 <= len(msg) <= 280):
            continue
        if "\n\n" in msg or _WILDCHAT_SKIP.search(msg):
            continue
        if "{" in msg and "}" in msg:
            continue
        turns.append(msg.replace("\n", " ").strip())
        if len(turns) >= 6:
            break
    return "\n".join(turns) if turns else None


def iter_source(
    src: DatasetSource,
    lang: str,
    split: str = "train",          # train | val | all
    part: int = 0,
    n_parts: int = 1,
    seed: int = 0,
    local_texts: Sequence[Path] = (),
    max_retries: int = 30,
) -> Iterator[str]:
    """Single pass over one source, yielding cleaned docs of the requested split."""

    def accept(raw: object) -> Optional[str]:
        if not isinstance(raw, str):
            return None
        c = clean_text(raw, src.min_chars)
        if not c:
            return None
        if split != "all" and is_val_doc(c, src.val_per_mille) != (split == "val"):
            return None
        if src.chat_filter and not is_chatty(c, lang):
            return None
        return c

    if src.kind == "lines":
        for raw in _iter_lines(src, part, n_parts):
            c = accept(raw)
            if c:
                yield c
        return

    if src.kind == "local":
        files = [p for i, p in enumerate(sorted(local_texts)) if i % n_parts == part]
        for raw in _iter_local(files):
            c = accept(raw)
            if c:
                yield c
        return

    from datasets import load_dataset

    ds = load_dataset(src.repo, src.config, split=src.split, streaming=True)
    p_idx, p_cnt = src.partition
    if p_cnt > 1:
        ds = ds.shard(num_shards=p_cnt, index=p_idx, contiguous=False)
    if n_parts > 1:
        ds = ds.shard(num_shards=n_parts, index=part, contiguous=False)
    ds = ds.shuffle(seed=seed, buffer_size=4096)

    state = None
    retries = 0
    while True:
        try:
            if state is not None:
                ds.load_state_dict(state)
            for i, row in enumerate(ds):
                if src.kind == "text":
                    raw = row.get("text")
                elif src.kind == "opus":
                    tr = row.get("translation")
                    raw = tr.get(src.lang_key) if isinstance(tr, dict) else None
                elif src.kind == "oasst":
                    raw = row.get("text") if (row.get("lang") == src.lang_key and not row.get("deleted", False)) else None
                elif src.kind == "wildchat":
                    raw = _extract_wildchat(row, src.lang_key)
                else:
                    raw = None
                c = accept(raw)
                if c:
                    yield c
                if i % 2000 == 0:
                    state = ds.state_dict()
            return
        except Exception as e:  # network hiccups / HF 429s: resume from the last stream state
            retries += 1
            if retries > max_retries:
                raise
            wait = min(120, 5 * retries)
            print(f"[warn] {src.key} part {part}: stream error ({e}); resuming in {wait}s "
                  f"({retries}/{max_retries})", file=sys.stderr, flush=True)
            time.sleep(wait)


def mixed_stream(sources: Sequence[DatasetSource], lang: str, seed: int, split: str = "train",
                 local_texts: Sequence[Path] = ()) -> Iterator[str]:
    """Weighted interleave of single-pass sources (tokenizer training only)."""
    iters = [iter_source(s, lang, split=split, seed=seed + i * 31, local_texts=local_texts)
             for i, s in enumerate(sources)]
    weights = [s.weight for s in sources]
    rng = random.Random(seed)
    while iters:
        idx = rng.choices(range(len(iters)), weights=weights, k=1)[0]
        try:
            yield next(iters[idx])
        except StopIteration:
            iters.pop(idx)
            weights.pop(idx)

# ---------------------------------------------------------------------------
# Mixture planning (repetition caps + cooldown mix)
# ---------------------------------------------------------------------------

def plan_mixture(
    sources: Sequence[DatasetSource],
    sizes: Dict[str, float],
    total_tokens: float,
    cooldown_ratio: float,
) -> Tuple[Dict[str, float], Dict[str, float], List[Dict[str, float]]]:
    """
    Returns per-source sampling probabilities for the main and cooldown phases such that no source
    is repeated more than `max_epochs` times; the freed share goes to `filler` sources.
    `sizes` = unique train tokens per source (use math.inf when unknown).
    """
    srcs = [s for s in sources if sizes.get(s.key, 0) > 0]
    t_main = total_tokens * (1.0 - cooldown_ratio)
    t_cd = total_tokens * cooldown_ratio

    def norm(d: Dict[str, float]) -> Dict[str, float]:
        tot = sum(d.values())
        return {k: v / tot for k, v in d.items()} if tot > 0 else d

    wm = norm({s.key: s.weight for s in srcs})
    wc = norm({s.key: s.cooldown_weight for s in srcs})
    fillers = [s for s in srcs if s.filler] or srcs[:1]

    for _ in range(8):
        freed_m = freed_c = 0.0
        for s in srcs:
            if s.filler:
                continue
            need = wm[s.key] * t_main + wc[s.key] * t_cd
            cap = s.max_epochs * sizes[s.key]
            if need > cap * 1.0001:
                f = cap / need
                freed_m += wm[s.key] * (1 - f)
                freed_c += wc[s.key] * (1 - f)
                wm[s.key] *= f
                wc[s.key] *= f
        if freed_m + freed_c < 1e-9:
            break
        fm = sum(wm[s.key] for s in fillers) or 1.0
        fc = sum(wc[s.key] for s in fillers) or 1.0
        for s in fillers:
            wm[s.key] += freed_m * (wm[s.key] / fm)
            wc[s.key] += freed_c * (wc[s.key] / fc if fc else 1.0 / len(fillers))

    rows = []
    for s in srcs:
        need = wm[s.key] * t_main + wc[s.key] * t_cd
        rows.append({
            "key": s.key, "unique_tokens": sizes[s.key], "need_tokens": need,
            "main_share": wm[s.key], "cooldown_share": wc[s.key],
            "epochs": need / sizes[s.key] if math.isfinite(sizes[s.key]) else 0.0,
        })
    return wm, wc, rows


def print_plan(rows: List[Dict[str, float]]) -> None:
    print(f"{'source':<10} {'unique tok':>12} {'used tok':>12} {'main %':>7} {'cool %':>7} {'epochs':>7}")
    for r in rows:
        uniq = "?" if not math.isfinite(r["unique_tokens"]) else f"{r['unique_tokens'] / 1e6:,.1f}M"
        print(f"{r['key']:<10} {uniq:>12} {r['need_tokens'] / 1e6:>11,.1f}M "
              f"{100 * r['main_share']:>6.1f}% {100 * r['cooldown_share']:>6.1f}% {r['epochs']:>7.2f}")


def prepare_budgets(sources: Sequence[DatasetSource], total_tokens: float, cooldown_ratio: float) -> Dict[str, int]:
    """Unique train tokens to tokenize per source (small sources simply end early)."""
    _, _, rows = plan_mixture(sources, {s.key: math.inf for s in sources}, total_tokens, cooldown_ratio)
    by_key = {s.key: s for s in sources}
    out = {}
    for r in rows:
        s = by_key[r["key"]]
        # Expensive-to-filter sources may repeat up to max_epochs; everything else aims for 1 epoch.
        reps = s.max_epochs if s.chat_filter else 1.0
        if s.filler:  # fillers absorb the share freed by small capped sources
            reps /= 1.35
        out[s.key] = int(r["need_tokens"] / reps * 1.02) + 10_000
    return out

# ---------------------------------------------------------------------------
# Tokenizer
# ---------------------------------------------------------------------------

def train_tokenizer(lang: str, sources: Sequence[DatasetSource], vocab_size: int, out_path: Path,
                    num_docs: int, seed: int, local_texts: Sequence[Path] = ()) -> Tokenizer:
    print(f"[tokenizer] Training {vocab_size}-token ByteLevel BPE for '{lang}' on {num_docs:,} docs...")
    t0 = time.time()
    tok = Tokenizer(models.BPE(byte_fallback=False))
    # GPT-2 byte-level pre-tokenization attaches spaces to the start of the NEXT word ("ĠWort"),
    # matching LatinLM.cpp's `isLeadingSpace` word-boundary convention.
    tok.pre_tokenizer = pre_tokenizers.ByteLevel(add_prefix_space=False, use_regex=True)
    tok.decoder = decoders.ByteLevel()
    trainer = trainers.BpeTrainer(
        vocab_size=vocab_size,
        min_frequency=2,
        special_tokens=SPECIAL_TOKENS,
        initial_alphabet=pre_tokenizers.ByteLevel.alphabet(),
        show_progress=True,
    )
    stream = mixed_stream(sources, lang, seed=seed, split="train", local_texts=local_texts)

    def batch_iter(batch_size: int = 512) -> Iterator[List[str]]:
        count = 0
        batch: List[str] = []
        for doc in stream:
            batch.append(doc[:20000])
            count += 1
            if len(batch) >= batch_size:
                yield batch
                batch = []
            if count >= num_docs:
                break
        if batch:
            yield batch

    tok.train_from_iterator(batch_iter(), trainer=trainer, length=num_docs)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    tok.save(str(out_path))

    assert tok.token_to_id(BOS_TOKEN) == BOS_ID
    assert tok.token_to_id(EOS_TOKEN) == EOS_ID
    assert tok.token_to_id(PAD_TOKEN) == PAD_ID
    assert tok.token_to_id("<CHAR_SS>") == 3 + len(CORRECTION_TOKENS) - 1
    sample = "Ich bin gleich im Meeting, Grüße!" if lang == "de" else "See you tomorrow!"
    enc = tok.encode(sample)
    assert tok.decode(enc.ids) == sample, "Tokenizer roundtrip mismatch"
    print(f"[tokenizer] Saved {out_path} ({tok.get_vocab_size()} tokens) in {time.time() - t0:.1f}s")
    print(f"[tokenizer] Sample: {sample!r} -> {enc.tokens}")
    return tok

# ---------------------------------------------------------------------------
# Token shards
# ---------------------------------------------------------------------------

def shard_stem(shard_dir: Path, key: str, part: int) -> Path:
    return shard_dir / f"{key}.p{part:03d}"


def prepare_source(
    lang: str,
    src: DatasetSource,
    tokenizer: Tokenizer,
    shard_dir: Path,
    train_budget: int,
    part: int = 0,
    n_parts: int = 1,
    seed: int = 0,
    val_budget: int = 2_000_000,
    eval_docs: int = 4000,
    local_texts: Sequence[Path] = (),
) -> Dict[str, object]:
    """Tokenizes one (part of a) source into <key>.pNNN.{train,val}.bin (+ .val.txt for eval sources)."""
    assert tokenizer.get_vocab_size() <= 65535, "uint16 shards require vocab_size <= 65535"
    shard_dir.mkdir(parents=True, exist_ok=True)
    stem = shard_stem(shard_dir, src.key, part)
    meta_path = Path(f"{stem}" + ".meta.json")
    if meta_path.exists():
        meta = json.loads(meta_path.read_text())
        print(f"[prepare] {src.key} p{part}: reusing ({meta['train_tokens']:,} train tokens)")
        return meta

    tmp_train = Path(f"{stem}" + ".train.bin.tmp")
    tmp_val = Path(f"{stem}" + ".val.bin.tmp")
    val_txt: List[str] = []
    n_train = n_val = n_docs = 0
    t0 = last = time.time()
    print(f"[prepare] {src.key} p{part}/{n_parts}: budget {train_budget:,} train tokens", flush=True)

    with tmp_train.open("wb") as ft, tmp_val.open("wb") as fv:
        docs: List[str] = []

        def flush(batch: List[str], fh, is_val: bool) -> int:
            if not batch:
                return 0
            flat: List[int] = []
            for e in tokenizer.encode_batch(batch):
                if e.ids:
                    flat.append(BOS_ID)
                    flat.extend(e.ids)
                    flat.append(EOS_ID)
            np.asarray(flat, dtype=np.uint16).tofile(fh)
            return len(flat)

        val_batch: List[str] = []
        # split="all": the val/train decision happens here so one pass fills both files.
        for doc in iter_source(src, lang, split="all", part=part, n_parts=n_parts, seed=seed,
                               local_texts=local_texts):
            n_docs += 1
            if is_val_doc(doc, src.val_per_mille):
                if n_val < val_budget:
                    val_batch.append(doc)
                    if src.eval_source and len(val_txt) < eval_docs:
                        val_txt.append(doc)
                    if len(val_batch) >= 256:
                        n_val += flush(val_batch, fv, True)
                        val_batch = []
                continue
            docs.append(doc)
            if len(docs) >= 512:
                n_train += flush(docs, ft, False)
                docs = []
            if time.time() - last > 30:
                rate = n_train / max(1e-6, time.time() - t0)
                print(f"[prepare] {src.key} p{part}: {n_train:,}/{train_budget:,} train tokens "
                      f"({100 * n_train / max(1, train_budget):.1f}%, {rate / 1e3:.0f}k tok/s, {n_docs:,} docs)",
                      flush=True)
                last = time.time()
            if n_train >= train_budget:
                break
        n_train += flush(docs, ft, False)
        n_val += flush(val_batch, fv, True)

    tmp_train.replace(Path(f"{stem}" + ".train.bin"))
    tmp_val.replace(Path(f"{stem}" + ".val.bin"))
    if val_txt:
        with Path(f"{stem}" + ".val.txt").open("w", encoding="utf-8") as f:
            for d in val_txt:
                f.write(json.dumps(d, ensure_ascii=False) + "\n")
    meta = {"key": src.key, "part": part, "n_parts": n_parts, "train_tokens": n_train,
            "val_tokens": n_val, "docs": n_docs, "budget": train_budget,
            "exhausted": n_train < train_budget, "seconds": round(time.time() - t0, 1)}
    meta_path.write_text(json.dumps(meta, indent=1))
    print(f"[prepare] {src.key} p{part}: done, {n_train:,} train / {n_val:,} val tokens in "
          f"{time.time() - t0:.0f}s{' (source exhausted)' if meta['exhausted'] else ''}", flush=True)
    return meta


def prepare_typo(lang: str, tokenizer: Tokenizer, shard_dir: Path, budget: int, part: int, n_parts: int,
                 seed: int, val_budget: int = 300_000, key: str = "typo") -> Dict[str, object]:
    """Correction examples from decoded conversational train/val shards -> <key>.pNNN.{train,val}.bin.
    key "typomix" also writes <key>.pNNN.{split}.mix.bin: per token MIX_SLOTS key indices + weights
    for the typed letters (one-hot for ~15% of examples: taps without coordinates)."""
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import typo_noise

    stem = shard_stem(shard_dir, key, part)
    with_mix = key in MIX_KEYS
    with_partial = key in PARTIAL_KEYS
    kinds_w = typo_noise.KINDS_REAL if key == "typoreal" else typo_noise.KINDS
    vocab = typo_noise.Vocab() if "realword" in kinds_w else None
    char_ids = {tokenizer.token_to_id(typo_noise.char_token(c)) for c in typo_noise.MIX_ALPHABET}
    meta_path = Path(f"{stem}" + ".meta.json")
    if meta_path.exists():
        return json.loads(meta_path.read_text())
    kb = typo_noise.Keyboard("de" if lang == "de" else "en")
    rng = random.Random(seed * 1000 + part)
    t0 = time.time()

    def files(split: str) -> List[Path]:
        fs = sorted(p for k in TYPO_FROM for p in shard_dir.glob(f"{k}.p*.{split}.bin") if p.stat().st_size > 0)
        return [p for i, p in enumerate(fs) if i % n_parts == part]

    def docs(paths: List[Path]) -> Iterator[str]:
        for p in paths:
            mm = np.memmap(p, dtype=np.uint16, mode="r")
            bos = np.flatnonzero(mm == BOS_ID)
            for i in range(0, len(bos), 1024):
                chunk = bos[i:i + 1025]
                ends = list(chunk[1:]) + ([len(mm)] if i + 1024 >= len(bos) else [])
                spans = [mm[a + 1:b].tolist() for a, b in zip(chunk, ends)]
                for d in tokenizer.decode_batch([[t for t in sp if t > PAD_ID] for sp in spans]):
                    yield d

    counts: Dict[str, int] = {}

    def write(split: str, limit: int) -> int:
        n = 0
        mix_fh = Path(f"{stem}.{split}.mix.bin.tmp").open("wb") if with_mix else None
        with Path(f"{stem}.{split}.bin.tmp").open("wb") as fh:
            batch: List[str] = []
            mixes: List[Optional[List[List[Tuple[int, float]]]]] = []

            def flush() -> int:
                flat: List[int] = []
                mix_rows: List[np.ndarray] = []
                for e, mx in zip(tokenizer.encode_batch(batch), mixes if with_mix else [None] * len(batch)):
                    ids = [BOS_ID] + e.ids + [EOS_ID]
                    flat.extend(ids)
                    if mix_fh is None:
                        continue
                    m = np.zeros((len(ids), 2 * MIX_SLOTS), dtype=np.uint8)
                    m[:, :MIX_SLOTS] = 255
                    pos = [i for i, t in enumerate(ids) if t in char_ids]
                    if mx is not None and len(pos) == len(mx):
                        for i, km in zip(pos, mx):
                            for j, (ki, w) in enumerate(km[:MIX_SLOTS]):
                                m[i, j] = ki
                                m[i, MIX_SLOTS + j] = min(255, round(w * 255))
                    mix_rows.append(m)
                np.asarray(flat, dtype=np.uint16).tofile(fh)
                if mix_fh is not None:
                    np.concatenate(mix_rows).tofile(mix_fh)
                batch.clear()
                mixes.clear()
                return len(flat)

            for d in docs(files(split)):
                for kind, ctx, typed, taps, truth in typo_noise.doc_samples(kb, d, rng, per_sentence=1,
                                                                                kinds_w=kinds_w, vocab=vocab):
                    examples = [(kind, typed, taps, False)]
                    if with_partial and " " not in truth and rng.random() < PARTIAL_SHARE:
                        ps = typo_noise.partial_sample(kb, truth, rng)
                        if ps:
                            examples.append(("partial", ps[0], ps[1], True))
                    for k, ty, tp, partial in examples:
                        counts[k] = counts.get(k, 0) + 1
                        batch.append(typo_noise.correction_line(ctx, ty, truth, partial=partial))
                        if with_mix:
                            km = [typo_noise.key_mix(kb, c, dx, dy) for c, (dx, dy) in zip(ty, tp)]
                            mixes.append(None if rng.random() < 0.15 or not all(km) else km)
                    if len(batch) >= 2048:
                        n += flush()
                if n >= limit:
                    break
            if batch:
                n += flush()
        Path(f"{stem}.{split}.bin.tmp").replace(Path(f"{stem}.{split}.bin"))
        if mix_fh is not None:
            mix_fh.close()
            Path(f"{stem}.{split}.mix.bin.tmp").replace(Path(f"{stem}.{split}.mix.bin"))
        return n

    n_train = write("train", budget)
    n_val = write("val", val_budget)
    meta = {"key": key, "part": part, "n_parts": n_parts, "train_tokens": n_train, "val_tokens": n_val,
            "kinds": counts, "seconds": round(time.time() - t0, 1)}
    meta_path.write_text(json.dumps(meta, indent=1))
    print(f"[{key}] p{part}: {n_train:,} train / {n_val:,} val tokens, {sum(counts.values()):,} examples "
          f"in {time.time() - t0:.0f}s", flush=True)
    return meta


def shard_sizes(shard_dir: Path) -> Dict[str, int]:
    sizes: Dict[str, int] = {}
    for p in sorted(shard_dir.glob("*.meta.json")):
        m = json.loads(p.read_text())
        sizes[m["key"]] = sizes.get(m["key"], 0) + int(m["train_tokens"])
    return sizes


_SENT_SPLIT = re.compile(r"(?<=[.!?…])\s+|\n+")


def build_eval_set(shard_dir: Path, out_path: Path, n_sentences: int = 2000, seed: int = 0) -> Path:
    """Held-out conversational sentences (one per line) for `lmtest --eval`."""
    rng = random.Random(seed)
    per_source: Dict[str, List[str]] = {}
    for p in sorted(shard_dir.glob("*.val.txt")):
        key = p.name.split(".")[0]
        bucket = per_source.setdefault(key, [])
        for line in p.read_text(encoding="utf-8").splitlines():
            for s in _SENT_SPLIT.split(json.loads(line)):
                s = s.strip().strip('"„“”»«')
                words = s.split()
                if not (4 <= len(words) <= 25):
                    continue
                # complete sentences only: capitalized start, terminal punctuation
                if not (s[0].isupper() and s[-1] in ".!?…"):
                    continue
                if sum(ch.isdigit() for ch in s) > 2 or any(ch in s for ch in "|{}[]<>#@=_/\\"):
                    continue
                alpha = sum(1 for w in words if any(c.isalpha() for c in w))
                if alpha / len(words) < 0.9:
                    continue
                bucket.append(s)
    seen = set()
    for k in per_source:
        rng.shuffle(per_source[k])
    out: List[str] = []
    keys = sorted(per_source)
    while len(out) < n_sentences and any(per_source[k] for k in keys):
        for k in keys:  # round-robin keeps the set balanced across conversational sources
            while per_source[k]:
                s = per_source[k].pop()
                if s.lower() not in seen:
                    seen.add(s.lower())
                    out.append(s)
                    break
    out_path.write_text("\n".join(out[:n_sentences]) + "\n", encoding="utf-8")
    print(f"[evalset] Wrote {min(len(out), n_sentences)} sentences from {keys} -> {out_path}")
    return out_path

# ---------------------------------------------------------------------------
# Llama-Architecture Language Model (interleaved RoPE == llama.cpp LLAMA_ROPE_TYPE_NORM)
# ---------------------------------------------------------------------------

class RMSNorm(nn.Module):
    def __init__(self, dim: int, eps: float = 1e-5):
        super().__init__()
        self.eps = eps
        self.weight = nn.Parameter(torch.ones(dim))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        xf = x.float()
        norm = xf * torch.rsqrt(xf.pow(2).mean(dim=-1, keepdim=True) + self.eps)
        return (norm * self.weight.float()).to(x.dtype)


def precompute_rope(ctx_len: int, head_dim: int, theta: float) -> Tuple[torch.Tensor, torch.Tensor]:
    freqs = 1.0 / (theta ** (torch.arange(0, head_dim, 2, dtype=torch.float32) / head_dim))
    t = torch.arange(ctx_len, dtype=torch.float32)
    angles = torch.outer(t, freqs)  # [ctx_len, head_dim / 2]
    return torch.cos(angles), torch.sin(angles)


def apply_interleaved_rope(x: torch.Tensor, cos: torch.Tensor, sin: torch.Tensor) -> torch.Tensor:
    """
    Interleaved rotary embedding: pairs (x[..., 0::2], x[..., 1::2]).
    Matches llama.cpp's default LLAMA_ROPE_TYPE_NORM directly with zero weight permutation on export.
    x: [B, n_heads, T, head_dim], cos/sin: [T, head_dim // 2]
    """
    T = x.size(2)
    c = cos[:T].unsqueeze(0).unsqueeze(0)  # [1, 1, T, head_dim // 2]
    s = sin[:T].unsqueeze(0).unsqueeze(0)
    xf = x.float()
    x0 = xf[..., 0::2]
    x1 = xf[..., 1::2]
    out0 = x0 * c - x1 * s
    out1 = x0 * s + x1 * c
    return torch.stack((out0, out1), dim=-1).flatten(-2).to(x.dtype)


class Attention(nn.Module):
    def __init__(self, cfg: ModelConfig):
        super().__init__()
        self.n_heads = cfg.n_heads
        self.n_kv_heads = cfg.n_kv_heads
        self.head_dim = cfg.head_dim
        self.n_rep = cfg.n_heads // cfg.n_kv_heads
        assert cfg.n_heads % cfg.n_kv_heads == 0

        self.wq = nn.Linear(cfg.d_model, cfg.n_heads * self.head_dim, bias=False)
        self.wk = nn.Linear(cfg.d_model, cfg.n_kv_heads * self.head_dim, bias=False)
        self.wv = nn.Linear(cfg.d_model, cfg.n_kv_heads * self.head_dim, bias=False)
        self.wo = nn.Linear(cfg.n_heads * self.head_dim, cfg.d_model, bias=False)

    def forward(self, x: torch.Tensor, cos: torch.Tensor, sin: torch.Tensor) -> torch.Tensor:
        B, T, _ = x.shape
        q = self.wq(x).view(B, T, self.n_heads, self.head_dim).transpose(1, 2)
        k = self.wk(x).view(B, T, self.n_kv_heads, self.head_dim).transpose(1, 2)
        v = self.wv(x).view(B, T, self.n_kv_heads, self.head_dim).transpose(1, 2)

        q = apply_interleaved_rope(q, cos, sin)
        k = apply_interleaved_rope(k, cos, sin)

        if self.n_rep > 1:
            k = k.repeat_interleave(self.n_rep, dim=1)
            v = v.repeat_interleave(self.n_rep, dim=1)

        y = F.scaled_dot_product_attention(q, k, v, is_causal=True)
        y = y.transpose(1, 2).contiguous().view(B, T, self.n_heads * self.head_dim)
        return self.wo(y)


class SwiGLU(nn.Module):
    def __init__(self, cfg: ModelConfig):
        super().__init__()
        self.w_gate = nn.Linear(cfg.d_model, cfg.ffn_dim, bias=False)
        self.w_up = nn.Linear(cfg.d_model, cfg.ffn_dim, bias=False)
        self.w_down = nn.Linear(cfg.ffn_dim, cfg.d_model, bias=False)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return self.w_down(F.silu(self.w_gate(x)) * self.w_up(x))


class TransformerBlock(nn.Module):
    def __init__(self, cfg: ModelConfig):
        super().__init__()
        self.attn_norm = RMSNorm(cfg.d_model, cfg.rms_eps)
        self.attn = Attention(cfg)
        self.ffn_norm = RMSNorm(cfg.d_model, cfg.rms_eps)
        self.ffn = SwiGLU(cfg)

    def forward(self, x: torch.Tensor, cos: torch.Tensor, sin: torch.Tensor) -> torch.Tensor:
        x = x + self.attn(self.attn_norm(x), cos, sin)
        x = x + self.ffn(self.ffn_norm(x))
        return x


class TippwerkLM(nn.Module):
    def __init__(self, cfg: ModelConfig):
        super().__init__()
        self.cfg = cfg
        self.tok_emb = nn.Embedding(cfg.vocab_size, cfg.d_model)
        self.blocks = nn.ModuleList([TransformerBlock(cfg) for _ in range(cfg.n_layers)])
        self.norm = RMSNorm(cfg.d_model, cfg.rms_eps)

        cos, sin = precompute_rope(cfg.ctx_len, cfg.head_dim, cfg.rope_theta)
        self.register_buffer("rope_cos", cos, persistent=False)
        self.register_buffer("rope_sin", sin, persistent=False)

        self._init_weights()

    def _init_weights(self) -> None:
        std = 0.02
        res_std = std / math.sqrt(2.0 * self.cfg.n_layers)
        nn.init.normal_(self.tok_emb.weight, mean=0.0, std=std)
        for blk in self.blocks:
            nn.init.normal_(blk.attn.wq.weight, mean=0.0, std=std)
            nn.init.normal_(blk.attn.wk.weight, mean=0.0, std=std)
            nn.init.normal_(blk.attn.wv.weight, mean=0.0, std=std)
            nn.init.normal_(blk.attn.wo.weight, mean=0.0, std=res_std)
            nn.init.normal_(blk.ffn.w_gate.weight, mean=0.0, std=std)
            nn.init.normal_(blk.ffn.w_up.weight, mean=0.0, std=std)
            nn.init.normal_(blk.ffn.w_down.weight, mean=0.0, std=res_std)

    def set_mix_tokens(self, token_ids: Sequence[int]) -> None:
        """<CHAR_*> token ids in typo_noise.MIX_ALPHABET order (for key-mix inputs)."""
        self.register_buffer("mix_tokens", torch.tensor(list(token_ids), dtype=torch.long,
                                                        device=self.tok_emb.weight.device), persistent=False)

    def forward(self, idx: torch.Tensor, targets: Optional[torch.Tensor] = None,
                mix: Optional[torch.Tensor] = None) -> Tuple[torch.Tensor, Optional[torch.Tensor]]:
        x = self.tok_emb(idx)
        if mix is not None:
            # Typed letters as a weighted mix of nearby keys' <CHAR_*> embeddings (as on the keyboard).
            keys = mix[..., :MIX_SLOTS].long()
            valid = keys < 255
            w = mix[..., MIX_SLOTS:].to(x.dtype) / 255.0 * valid.to(x.dtype)
            emb = self.tok_emb(self.mix_tokens[keys.clamp(max=len(self.mix_tokens) - 1)])  # B,T,S,D
            mixed = (emb * w.unsqueeze(-1)).sum(-2) / w.sum(-1, keepdim=True).clamp(min=1e-6)
            x = torch.where(valid.any(-1, keepdim=True), mixed.to(x.dtype), x)
        for blk in self.blocks:
            x = blk(x, self.rope_cos, self.rope_sin)
        x = self.norm(x)
        # Tied LM head (reuses tok_emb.weight, saving ~16M params and matching GGUF weight tying).
        logits = F.linear(x, self.tok_emb.weight)
        loss = None
        if targets is not None:
            loss = F.cross_entropy(logits.reshape(-1, logits.size(-1)), targets.reshape(-1))
        return logits, loss

    def param_count(self) -> int:
        return sum(p.numel() for p in self.parameters())


# ---------------------------------------------------------------------------
# Memmap mixture loader (background prefetch) & validation batches
# ---------------------------------------------------------------------------

def _open_shards(shard_dir: Path, key: str, split: str) -> List[np.memmap]:
    out = []
    for p in sorted(shard_dir.glob(f"{key}.p*.{split}.bin")):
        if p.stat().st_size > 0 and not p.name.endswith(".mix.bin"):
            out.append(np.memmap(p, dtype=np.uint16, mode="r"))
    return out


def _open_mix(shard_dir: Path, key: str, split: str, shards: List[np.memmap]) -> Optional[List[np.memmap]]:
    """Key-mix side files aligned with `shards` (None if the source has none)."""
    paths = [Path(str(m.filename)[:-4] + ".mix.bin") for m in shards]
    if not paths or not all(p.exists() for p in paths):
        return None
    out = [np.memmap(p, dtype=np.uint8, mode="r").reshape(-1, 2 * MIX_SLOTS) for p in paths]
    assert all(len(a) == len(b) for a, b in zip(out, shards)), f"{key}: mix/token length mismatch"
    return out


class MixtureLoader:
    """Samples [B, ctx+1] windows: source ~ phase weights, shard ~ size, offset ~ uniform."""

    def __init__(self, shard_dir: Path, keys: Sequence[str], batch_size: int, ctx_len: int, seed: int,
                 pin: bool = False, queue_size: int = 16):
        self.batch_size = batch_size
        self.ctx_len = ctx_len
        self.pin = pin
        self.rng = np.random.default_rng(seed)
        self.keys: List[str] = []
        self.shards: List[List[np.memmap]] = []
        self.shard_p: List[np.ndarray] = []
        self.mixes: List[Optional[List[np.memmap]]] = []
        for k in keys:
            mm = [m for m in _open_shards(shard_dir, k, "train") if len(m) > ctx_len + 2]
            if not mm:
                continue
            sz = np.array([len(m) - ctx_len - 1 for m in mm], dtype=np.float64)
            self.keys.append(k)
            self.shards.append(mm)
            self.shard_p.append(sz / sz.sum())
            self.mixes.append(_open_mix(shard_dir, k, "train", mm))
        self.has_mix = any(m is not None for m in self.mixes)
        assert self.keys, f"No train shards found in {shard_dir}"
        self.probs = np.full(len(self.keys), 1.0 / len(self.keys))
        self.q: "queue.Queue[Tuple[torch.Tensor, torch.Tensor, Optional[torch.Tensor]]]" = queue.Queue(maxsize=queue_size)
        self.stop_event = threading.Event()
        self.thread = threading.Thread(target=self._worker, daemon=True)
        self.thread.start()

    def set_weights(self, weights: Dict[str, float]) -> None:
        p = np.array([max(0.0, weights.get(k, 0.0)) for k in self.keys], dtype=np.float64)
        self.probs = p / p.sum()

    def _sample(self) -> Tuple[torch.Tensor, torch.Tensor]:
        T = self.ctx_len
        src_idx = self.rng.choice(len(self.keys), size=self.batch_size, p=self.probs)
        rows = np.empty((self.batch_size, T + 1), dtype=np.int64)
        mix = None
        if self.has_mix:
            mix = np.zeros((self.batch_size, T, 2 * MIX_SLOTS), dtype=np.uint8)
            mix[..., :MIX_SLOTS] = 255
        for r, si in enumerate(src_idx):
            mm_list = self.shards[si]
            mi = int(self.rng.choice(len(mm_list), p=self.shard_p[si])) if len(mm_list) > 1 else 0
            m = mm_list[mi]
            start = int(self.rng.integers(0, len(m) - T - 1))
            rows[r] = m[start:start + T + 1]
            if mix is not None and self.mixes[si] is not None:
                mix[r] = self.mixes[si][mi][start:start + T]
        x = torch.from_numpy(rows[:, :-1].copy())
        y = torch.from_numpy(rows[:, 1:].copy())
        mt = torch.from_numpy(mix) if mix is not None else None
        if self.pin:
            x, y = x.pin_memory(), y.pin_memory()
            mt = mt.pin_memory() if mt is not None else None
        return x, y, mt

    def _worker(self) -> None:
        while not self.stop_event.is_set():
            item = self._sample()
            while not self.stop_event.is_set():
                try:
                    self.q.put(item, timeout=0.5)
                    break
                except queue.Full:
                    continue

    def next_batch(self) -> Tuple[torch.Tensor, torch.Tensor, Optional[torch.Tensor]]:
        return self.q.get()

    def close(self) -> None:
        self.stop_event.set()


def load_val_batches(shard_dir: Path, keys: Sequence[str], ctx_len: int, rows: int) -> Dict[str, torch.Tensor]:
    """Fixed, non-overlapping held-out windows per source (deterministic across runs)."""
    out: Dict[str, torch.Tensor] = {}
    for k in keys:
        chunks: List[np.ndarray] = []
        need = rows * (ctx_len + 1)
        for m in _open_shards(shard_dir, k, "val"):
            take = min(len(m), need - sum(len(c) for c in chunks))
            chunks.append(np.asarray(m[:take], dtype=np.int64))
            if sum(len(c) for c in chunks) >= need:
                break
        flat = np.concatenate(chunks) if chunks else np.zeros(0, dtype=np.int64)
        n = len(flat) // (ctx_len + 1)
        if n >= 1:
            out[k] = torch.from_numpy(flat[: n * (ctx_len + 1)].reshape(n, ctx_len + 1))
    return out


@torch.no_grad()
def eval_val(model: nn.Module, val: Dict[str, torch.Tensor], device: torch.device, amp_dtype: torch.dtype,
             micro: int) -> Dict[str, float]:
    model.eval()
    res: Dict[str, float] = {}
    for k, data in val.items():
        tot, cnt = 0.0, 0
        for i in range(0, len(data), micro):
            b = data[i:i + micro].to(device)
            with torch.autocast(device_type=device.type, dtype=amp_dtype, enabled=device.type in ("cuda", "mps")):
                _, loss = model(b[:, :-1], b[:, 1:])
            tot += float(loss) * len(b)
            cnt += len(b)
        res[k] = tot / max(1, cnt)
    model.train()
    return res

# ---------------------------------------------------------------------------
# Pure-Python GGUF v3 Exporter (F16 / Q8_0 / Q4_0 / Q4_0_EMB8)
# ---------------------------------------------------------------------------

GGUF_MAGIC = 0x46554747  # "GGUF" little-endian
GGUF_VERSION = 3
GGUF_ALIGNMENT = 32

GGUF_TYPE_UINT32 = 4
GGUF_TYPE_INT32 = 5
GGUF_TYPE_FLOAT32 = 6
GGUF_TYPE_BOOL = 7
GGUF_TYPE_STRING = 8
GGUF_TYPE_ARRAY = 9

GGML_TYPE_F32 = 0
GGML_TYPE_F16 = 1
GGML_TYPE_Q4_0 = 2
GGML_TYPE_Q8_0 = 8


def quantize_q4_0(arr: np.ndarray) -> bytes:
    """
    Exact ggml GGML_TYPE_Q4_0 block quantization (32 floats -> 2B fp16 scale + 16B packed nibbles).
    Matches ggml/src/ggml-quants.c `quantize_row_q4_0_ref` bit-for-bit.
    """
    x = np.ascontiguousarray(arr, dtype=np.float32)
    assert x.shape[-1] % 32 == 0, f"Q4_0 requires inner dim % 32 == 0, got {x.shape}"
    blocks = x.reshape(-1, 32)
    # Signed max-abs element per block, d = max_signed / -8.0
    idx = np.argmax(np.abs(blocks), axis=1)
    signed_max = blocks[np.arange(blocks.shape[0]), idx]
    d = (signed_max / -8.0).astype(np.float32)
    inv_d = np.where(d != 0.0, 1.0 / d, 0.0).astype(np.float32)

    # q = clamp(trunc(x * inv_d + 8.5), 0, 15)
    q = np.clip(np.trunc(blocks * inv_d[:, None] + 8.5), 0, 15).astype(np.uint8)
    packed = (q[:, :16] & 0x0F) | ((q[:, 16:] & 0x0F) << 4)  # [n_blocks, 16] uint8
    d_f16 = d.astype(np.float16).view(np.uint8).reshape(-1, 2)  # [n_blocks, 2] uint8
    out = np.concatenate([d_f16, packed], axis=1)  # [n_blocks, 18] uint8
    return out.tobytes()


def quantize_q8_0(arr: np.ndarray) -> bytes:
    """
    Exact ggml GGML_TYPE_Q8_0 block quantization (32 floats -> 2B fp16 scale + 32B int8).
    Matches ggml/src/ggml-quants.c `quantize_row_q8_0_ref`.
    """
    x = np.ascontiguousarray(arr, dtype=np.float32)
    assert x.shape[-1] % 32 == 0, f"Q8_0 requires inner dim % 32 == 0, got {x.shape}"
    blocks = x.reshape(-1, 32)
    amax = np.max(np.abs(blocks), axis=1)
    d = (amax / 127.0).astype(np.float32)
    inv_d = np.where(d != 0.0, 1.0 / d, 0.0).astype(np.float32)
    q = np.clip(np.rint(blocks * inv_d[:, None]), -127, 127).astype(np.int8)
    d_f16 = d.astype(np.float16).view(np.uint8).reshape(-1, 2)
    out = np.concatenate([d_f16, q.view(np.uint8)], axis=1)  # [n_blocks, 34] uint8
    return out.tobytes()


class GGUFWriter:
    def __init__(self) -> None:
        self.kv: List[Tuple[str, int, object]] = []
        self.tensors: List[Tuple[str, Tuple[int, ...], int, bytes]] = []

    def add_uint32(self, k: str, v: int) -> None:
        self.kv.append((k, GGUF_TYPE_UINT32, int(v)))

    def add_float32(self, k: str, v: float) -> None:
        self.kv.append((k, GGUF_TYPE_FLOAT32, float(v)))

    def add_bool(self, k: str, v: bool) -> None:
        self.kv.append((k, GGUF_TYPE_BOOL, bool(v)))

    def add_string(self, k: str, v: str) -> None:
        self.kv.append((k, GGUF_TYPE_STRING, str(v)))

    def add_array(self, k: str, elem_type: int, values: Sequence[object]) -> None:
        self.kv.append((k, GGUF_TYPE_ARRAY, (elem_type, list(values))))

    def add_tensor(self, name: str, arr: np.ndarray, ggml_type: int) -> None:
        # ggml stores dims in reverse (ne[0] = innermost / fastest-varying dimension).
        ne = tuple(reversed(arr.shape))
        if ggml_type == GGML_TYPE_F32:
            raw = np.ascontiguousarray(arr, dtype=np.float32).tobytes()
        elif ggml_type == GGML_TYPE_F16:
            raw = np.ascontiguousarray(arr, dtype=np.float16).tobytes()
        elif ggml_type == GGML_TYPE_Q4_0:
            raw = quantize_q4_0(arr)
        elif ggml_type == GGML_TYPE_Q8_0:
            raw = quantize_q8_0(arr)
        else:
            raise ValueError(f"Unsupported ggml_type {ggml_type}")
        self.tensors.append((name, ne, ggml_type, raw))

    @staticmethod
    def _pack_str(s: str) -> bytes:
        b = s.encode("utf-8")
        return struct.pack("<Q", len(b)) + b

    def _pack_val(self, vtype: int, val: object) -> bytes:
        if vtype == GGUF_TYPE_UINT32:
            return struct.pack("<I", int(val))
        if vtype == GGUF_TYPE_INT32:
            return struct.pack("<i", int(val))
        if vtype == GGUF_TYPE_FLOAT32:
            return struct.pack("<f", float(val))
        if vtype == GGUF_TYPE_BOOL:
            return struct.pack("<B", 1 if val else 0)
        if vtype == GGUF_TYPE_STRING:
            return self._pack_str(str(val))
        if vtype == GGUF_TYPE_ARRAY:
            elem_type, items = val  # type: ignore[misc]
            parts = [struct.pack("<IQ", elem_type, len(items))]
            for item in items:
                parts.append(self._pack_val(elem_type, item))
            return b"".join(parts)
        raise ValueError(f"Unsupported GGUF type {vtype}")

    def write(self, path: Path) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        buf = bytearray()
        buf += struct.pack("<IIQQ", GGUF_MAGIC, GGUF_VERSION, len(self.tensors), len(self.kv))
        for k, vtype, val in self.kv:
            buf += self._pack_str(k)
            buf += struct.pack("<I", vtype)
            buf += self._pack_val(vtype, val)

        # Compute aligned offsets for each tensor in the data section.
        offsets: List[int] = []
        cur = 0
        for _, _, _, raw in self.tensors:
            offsets.append(cur)
            cur += len(raw)
            rem = cur % GGUF_ALIGNMENT
            if rem:
                cur += GGUF_ALIGNMENT - rem

        for (name, ne, ggml_type, _), off in zip(self.tensors, offsets):
            buf += self._pack_str(name)
            buf += struct.pack("<I", len(ne))
            for d in ne:
                buf += struct.pack("<Q", d)
            buf += struct.pack("<IQ", ggml_type, off)

        # Pad header to GGUF_ALIGNMENT before writing tensor data.
        rem = len(buf) % GGUF_ALIGNMENT
        if rem:
            buf += b"\x00" * (GGUF_ALIGNMENT - rem)

        with path.open("wb") as f:
            f.write(buf)
            for _, _, _, raw in self.tensors:
                f.write(raw)
                rem = len(raw) % GGUF_ALIGNMENT
                if rem:
                    f.write(b"\x00" * (GGUF_ALIGNMENT - rem))


def export_gguf(
    model: TippwerkLM,
    tokenizer_path: Path,
    out_path: Path,
    lang: str,
    quant: str,
    correction: bool = False,
    key_mix: bool = False,
    completion: bool = False,
) -> Path:
    cfg = model.cfg
    tok_json = json.loads(tokenizer_path.read_text(encoding="utf-8"))
    vocab_map: Dict[str, int] = tok_json["model"]["vocab"]
    merges_raw = tok_json["model"]["merges"]
    # tokenizers >= 0.20 may store merges as ["a", "b"] pairs or "a b" strings.
    merges = [" ".join(m) if isinstance(m, list) else str(m) for m in merges_raw]

    tokens = [""] * len(vocab_map)
    for piece, tid in vocab_map.items():
        tokens[tid] = piece
    assert len(tokens) == cfg.vocab_size, f"Tokenizer vocab {len(tokens)} != model vocab {cfg.vocab_size}"

    # 3 = LLAMA_TOKEN_TYPE_CONTROL for BOS/EOS/PAD, 1 = LLAMA_TOKEN_TYPE_NORMAL for all others.
    token_types = [3 if i < len(SPECIAL_TOKENS) else 1 for i in range(len(tokens))]

    quant_map = {
        "f16": (GGML_TYPE_F16, GGML_TYPE_F16, 1),
        "q8_0": (GGML_TYPE_Q8_0, GGML_TYPE_Q8_0, 7),
        "q4_0": (GGML_TYPE_Q4_0, GGML_TYPE_Q4_0, 2),
        "q4_0_emb8": (GGML_TYPE_Q8_0, GGML_TYPE_Q4_0, 2),
    }
    if quant not in quant_map:
        raise ValueError(f"Unsupported quant '{quant}'. Choose from: {sorted(quant_map)}")
    emb_type, mat_type, file_type = quant_map[quant]

    w = GGUFWriter()
    w.add_string("general.architecture", "llama")
    w.add_string("general.name", f"Tippwerk-{lang.upper()}-{cfg.name}")
    w.add_uint32("general.file_type", file_type)
    w.add_uint32("general.quantization_version", 2)
    if correction:  # trained on <XBU>…<XBC>…<XEC> examples: the keyboard may use lm_correct
        w.add_uint32("tippwerk.correction", 1)
    if completion:  # trained on words cut while typing (typo_noise.PARTIAL_MARKER)
        w.add_uint32("tippwerk.completion", 1)
    if key_mix:  # trained on key mixes (typo_noise.key_mix): the keyboard may feed them
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import typo_noise
        w.add_float32("tippwerk.key_mix_sigma", typo_noise.MIX_SIGMA)
        w.add_uint32("tippwerk.key_mix_keys", typo_noise.MIX_KEYS)

    w.add_uint32("llama.context_length", cfg.ctx_len)
    w.add_uint32("llama.embedding_length", cfg.d_model)
    w.add_uint32("llama.block_count", cfg.n_layers)
    w.add_uint32("llama.feed_forward_length", cfg.ffn_dim)
    w.add_uint32("llama.attention.head_count", cfg.n_heads)
    w.add_uint32("llama.attention.head_count_kv", cfg.n_kv_heads)
    w.add_float32("llama.attention.layer_norm_rms_epsilon", cfg.rms_eps)
    w.add_uint32("llama.rope.dimension_count", cfg.head_dim)
    w.add_float32("llama.rope.freq_base", cfg.rope_theta)
    w.add_uint32("llama.vocab_size", cfg.vocab_size)

    w.add_string("tokenizer.ggml.model", "gpt2")
    w.add_string("tokenizer.ggml.pre", "gpt-2")
    w.add_array("tokenizer.ggml.tokens", GGUF_TYPE_STRING, tokens)
    w.add_array("tokenizer.ggml.token_type", GGUF_TYPE_INT32, token_types)
    w.add_array("tokenizer.ggml.merges", GGUF_TYPE_STRING, merges)
    w.add_uint32("tokenizer.ggml.bos_token_id", BOS_ID)
    w.add_uint32("tokenizer.ggml.eos_token_id", EOS_ID)
    w.add_uint32("tokenizer.ggml.padding_token_id", PAD_ID)
    w.add_bool("tokenizer.ggml.add_bos_token", True)
    w.add_bool("tokenizer.ggml.add_eos_token", False)

    sd = {k: v.detach().cpu().float().numpy() for k, v in model.state_dict().items()}
    # Omit `output.weight`: llama.cpp automatically ties LM head to `token_embd.weight`.
    w.add_tensor("token_embd.weight", sd["tok_emb.weight"], emb_type)
    w.add_tensor("output_norm.weight", sd["norm.weight"], GGML_TYPE_F32)

    for i in range(cfg.n_layers):
        p = f"blocks.{i}"
        w.add_tensor(f"blk.{i}.attn_norm.weight", sd[f"{p}.attn_norm.weight"], GGML_TYPE_F32)
        w.add_tensor(f"blk.{i}.attn_q.weight", sd[f"{p}.attn.wq.weight"], mat_type)
        w.add_tensor(f"blk.{i}.attn_k.weight", sd[f"{p}.attn.wk.weight"], mat_type)
        w.add_tensor(f"blk.{i}.attn_v.weight", sd[f"{p}.attn.wv.weight"], mat_type)
        w.add_tensor(f"blk.{i}.attn_output.weight", sd[f"{p}.attn.wo.weight"], mat_type)
        w.add_tensor(f"blk.{i}.ffn_norm.weight", sd[f"{p}.ffn_norm.weight"], GGML_TYPE_F32)
        w.add_tensor(f"blk.{i}.ffn_gate.weight", sd[f"{p}.ffn.w_gate.weight"], mat_type)
        w.add_tensor(f"blk.{i}.ffn_up.weight", sd[f"{p}.ffn.w_up.weight"], mat_type)
        w.add_tensor(f"blk.{i}.ffn_down.weight", sd[f"{p}.ffn.w_down.weight"], mat_type)

    w.write(out_path)
    mb = out_path.stat().st_size / (1024 * 1024)
    print(f"[export] Wrote {out_path} ({mb:.2f} MB, quant={quant})")
    return out_path


# ---------------------------------------------------------------------------
# Live next-word sanity preview
# ---------------------------------------------------------------------------

@torch.no_grad()
def preview_predictions(model: TippwerkLM, tokenizer: Tokenizer, lang: str, device: torch.device) -> None:
    model.eval()
    lines = []
    for prompt in SAMPLE_PROMPTS.get(lang, SAMPLE_PROMPTS["de"]):
        ids = [BOS_ID] + tokenizer.encode(prompt.rstrip()).ids
        logits, _ = model(torch.tensor([ids], dtype=torch.long, device=device))
        probs = F.softmax(logits[0, -1].float(), dim=-1)
        vals, idxs = torch.topk(probs, k=20)
        words: List[str] = []
        for p, tid in zip(vals.tolist(), idxs.tolist()):
            piece = tokenizer.decode([tid])
            if piece.startswith(" ") and piece.strip().isalpha():
                words.append(f"{piece.strip()}({p:.2f})")
            if len(words) >= 3:
                break
        lines.append(f"    {prompt!r} -> {', '.join(words)}")
    print("[preview]\n" + "\n".join(lines), flush=True)
    model.train()

# ---------------------------------------------------------------------------
# Training
# ---------------------------------------------------------------------------

def pick_device(requested: str) -> Tuple[torch.device, torch.dtype]:
    if requested == "auto":
        if torch.cuda.is_available():
            dev = torch.device("cuda")
        elif torch.backends.mps.is_available():
            dev = torch.device("mps")
        else:
            dev = torch.device("cpu")
    else:
        dev = torch.device(requested)
    if dev.type == "cuda":
        dtype = torch.bfloat16 if torch.cuda.is_bf16_supported() else torch.float16
    elif dev.type == "mps":
        dtype = torch.bfloat16
    else:
        dtype = torch.float32
    return dev, dtype


def lr_at(step: int, total: int, warmup: int, decay_start: int, max_lr: float, min_lr: float, schedule: str) -> float:
    if step < warmup:
        return max_lr * (step + 1) / max(1, warmup)
    if schedule == "cosine":
        progress = min(1.0, (step - warmup) / max(1, total - warmup))
        return min_lr + 0.5 * (max_lr - min_lr) * (1.0 + math.cos(math.pi * progress))
    # WSD: warmup -> stable -> linear decay over the cooldown phase.
    if step < decay_start:
        return max_lr
    progress = min(1.0, (step - decay_start) / max(1, total - decay_start))
    return max_lr + (min_lr - max_lr) * progress


def _notify() -> None:
    if ON_CHECKPOINT is not None:
        try:
            ON_CHECKPOINT()
        except Exception as e:  # never kill a run because a sync hook failed
            print(f"[warn] checkpoint hook failed: {e}", file=sys.stderr)


def train(args: argparse.Namespace, cfg: ModelConfig, tokenizer: Tokenizer, sources: Sequence[DatasetSource],
          shard_dir: Path, out_dir: Path) -> Optional[TippwerkLM]:
    ckpt_path = out_dir / "checkpoint_latest.pt"
    metrics_path = out_dir / "metrics.jsonl"
    device, amp_dtype = pick_device(args.device)
    if device.type == "cuda":
        torch.backends.cuda.matmul.allow_tf32 = True
        torch.backends.cudnn.allow_tf32 = True

    sizes = shard_sizes(shard_dir)
    wm, wc, rows = plan_mixture(sources, {k: float(v) for k, v in sizes.items()}, args.tokens, args.cooldown_ratio)
    print("[mix] Planned data mixture:")
    print_plan(rows)
    for r in rows:
        if r["epochs"] > {s.key: s for s in sources}[r["key"]].max_epochs + 0.05:
            print(f"[warn] source {r['key']} repeats {r['epochs']:.1f}x — prepare more data for it.", file=sys.stderr)

    model = TippwerkLM(cfg).to(device)
    tokens_per_step = args.micro_batch * args.grad_accum * cfg.ctx_len
    total_steps = max(1, math.ceil(args.tokens / tokens_per_step))
    warmup_steps = max(10, int(total_steps * args.warmup_ratio))
    decay_start = int(total_steps * (1.0 - args.cooldown_ratio))

    print("=" * 72)
    print(f"Tippwerk LM | lang={args.lang} | preset={cfg.name} | params={model.param_count() / 1e6:.2f}M")
    print(f"device={device} | dtype={amp_dtype} | ctx={cfg.ctx_len} | vocab={cfg.vocab_size} | schedule={args.schedule}")
    print(f"target={args.tokens:,} tokens | tok/step={tokens_per_step:,} | steps={total_steps:,} "
          f"| cooldown from step {decay_start:,}")
    print("=" * 72, flush=True)

    decay_params = [p for _, p in model.named_parameters() if p.dim() >= 2]
    nodecay_params = [p for _, p in model.named_parameters() if p.dim() < 2]
    optim_kwargs: Dict[str, object] = dict(lr=args.lr, betas=(0.9, 0.95), eps=1e-8)
    if device.type == "cuda":
        optim_kwargs["fused"] = True
    optimizer = torch.optim.AdamW(
        [{"params": decay_params, "weight_decay": args.weight_decay},
         {"params": nodecay_params, "weight_decay": 0.0}],
        **optim_kwargs,
    )

    start_step = 0
    tokens_seen = 0
    if args.init_from and not (args.resume and ckpt_path.exists()):
        init = torch.load(args.init_from, map_location=device, weights_only=False)
        model.load_state_dict(init["model"])
        print(f"[train] Initialized weights from {args.init_from} (step {init.get('step')})")
    if args.resume and ckpt_path.exists():
        state = torch.load(ckpt_path, map_location=device, weights_only=False)
        model.load_state_dict(state["model"])
        optimizer.load_state_dict(state["optimizer"])
        start_step = int(state["step"])
        tokens_seen = int(state["tokens_seen"])
        print(f"[train] Resumed from {ckpt_path} at step {start_step:,} ({tokens_seen:,} tokens)")
        if start_step >= total_steps:
            print("[train] Checkpoint already complete.")
            return model

    loader = MixtureLoader(shard_dir, [r["key"] for r in rows], args.micro_batch, cfg.ctx_len,
                           seed=args.seed + start_step, pin=device.type == "cuda")
    if loader.has_mix:
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import typo_noise
        model.set_mix_tokens([tokenizer.token_to_id(typo_noise.char_token(c)) for c in typo_noise.MIX_ALPHABET])
        print("[mix] key-mix inputs enabled for: "
              + ", ".join(k for k, m in zip(loader.keys, loader.mixes) if m is not None), flush=True)
    train_model: nn.Module = model
    if args.compile and device.type == "cuda":
        print("[train] Compiling model with torch.compile...", flush=True)
        train_model = torch.compile(model)
    in_cooldown = start_step >= decay_start
    loader.set_weights(wc if in_cooldown else wm)
    val = load_val_batches(shard_dir, [r["key"] for r in rows], cfg.ctx_len, args.val_rows)
    print(f"[val] held-out rows per source: { {k: len(v) for k, v in val.items()} }", flush=True)

    use_scaler = device.type == "cuda" and amp_dtype == torch.float16
    scaler = torch.amp.GradScaler("cuda", enabled=use_scaler)
    use_autocast = device.type in ("cuda", "mps") and amp_dtype != torch.float32

    def save_ckpt(step: int, seen: int) -> None:
        tmp = out_dir / "checkpoint_tmp.pt"
        torch.save({"config": dataclasses.asdict(cfg), "lang": args.lang, "step": step, "tokens_seen": seen,
                    "model": model.state_dict(), "optimizer": optimizer.state_dict()}, tmp)
        tmp.replace(ckpt_path)
        _notify()

    def log_metrics(rec: Dict[str, object]) -> None:
        with metrics_path.open("a") as f:
            f.write(json.dumps(rec) + "\n")

    end_step = total_steps if args.max_steps <= 0 else min(total_steps, start_step + args.max_steps)
    deadline = time.time() + args.max_minutes * 60 if args.max_minutes > 0 else math.inf
    train_model.train()
    t_start = t_log = time.time()
    tok_since_log = 0
    loss_ema = 0.0
    step = start_step

    try:
        for step in range(start_step, end_step):
            if not in_cooldown and step >= decay_start:
                in_cooldown = True
                loader.set_weights(wc)
                print(f"[mix] Entering cooldown mix at step {step:,}", flush=True)
            lr = lr_at(step, total_steps, warmup_steps, decay_start, args.lr, args.min_lr, args.schedule)
            for pg in optimizer.param_groups:
                pg["lr"] = lr

            optimizer.zero_grad(set_to_none=True)
            step_loss = 0.0
            for _ in range(args.grad_accum):
                xb, yb, mb = loader.next_batch()
                xb = xb.to(device, non_blocking=True)
                yb = yb.to(device, non_blocking=True)
                mb = mb.to(device, non_blocking=True) if mb is not None else None
                with torch.autocast(device_type=device.type, dtype=amp_dtype, enabled=use_autocast):
                    _, loss = train_model(xb, yb, mb)
                scaled = loss / args.grad_accum
                if use_scaler:
                    scaler.scale(scaled).backward()
                else:
                    scaled.backward()
                step_loss += float(loss.detach()) / args.grad_accum

            if use_scaler:
                scaler.unscale_(optimizer)
            gnorm = float(torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0))
            if use_scaler:
                scaler.step(optimizer)
                scaler.update()
            else:
                optimizer.step()

            tokens_seen += tokens_per_step
            tok_since_log += tokens_per_step
            loss_ema = step_loss if loss_ema == 0.0 else 0.95 * loss_ema + 0.05 * step_loss
            done = step + 1
            is_last = done == end_step or time.time() > deadline

            if done % args.log_every == 0 or is_last:
                now = time.time()
                tps = tok_since_log / max(1e-6, now - t_log)
                eta_h = (total_steps - done) * tokens_per_step / max(1.0, tps) / 3600.0
                print(f"step {done:>7}/{total_steps} | tok {tokens_seen / 1e6:>8.1f}M | loss {step_loss:.3f} "
                      f"(ema {loss_ema:.3f}) | gnorm {gnorm:.2f} | lr {lr:.2e} | {tps / 1e3:>7.1f}k tok/s "
                      f"| ETA {eta_h:5.2f}h", flush=True)
                log_metrics({"step": done, "tokens": tokens_seen, "loss": step_loss, "loss_ema": loss_ema,
                             "lr": lr, "gnorm": gnorm, "tok_per_s": tps, "time": now})
                t_log = now
                tok_since_log = 0

            if done % args.eval_every == 0 or is_last:
                vl = eval_val(model, val, device, amp_dtype, args.micro_batch)
                if vl:
                    avg = sum(vl.values()) / len(vl)
                    print("[val] " + " | ".join(f"{k} {v:.3f}" for k, v in vl.items()) + f" | mean {avg:.3f}",
                          flush=True)
                    log_metrics({"step": done, "tokens": tokens_seen, "val": vl, "val_mean": avg})
                preview_predictions(model, tokenizer, args.lang, device)

            if done % args.save_every == 0 or is_last:
                save_ckpt(done, tokens_seen)
                print(f"[ckpt] Saved step {done:,}", flush=True)
            if is_last:
                break
    finally:
        loader.close()

    print(f"[train] Ran {step + 1 - start_step:,} steps in {(time.time() - t_start) / 60:.1f} min "
          f"({tokens_seen:,} tokens total).", flush=True)
    return model if step + 1 >= total_steps else None


def main(argv: Optional[Sequence[str]] = None) -> None:
    ap = argparse.ArgumentParser(description="Train & export a Tippwerk keyboard language model.")
    ap.add_argument("--lang", default="de", choices=sorted(LANG_RECIPES.keys()))
    ap.add_argument("--preset", default="base", choices=sorted(PRESETS.keys()))
    ap.add_argument("--stage", default="all",
                    choices=["all", "tokenizer", "prepare", "prepare-typo", "evalset", "train", "export", "plan"])
    ap.add_argument("--out-dir", type=Path, required=True)
    ap.add_argument("--shard-dir", type=Path, default=None,
                    help="Token shard dir (default: <out-dir>/shards). Shareable across presets with the same tokenizer.")
    ap.add_argument("--tokenizer", type=Path, default=None, help="Tokenizer path (default: <out-dir>/tokenizer.json).")
    ap.add_argument("--tokens", type=int, default=6_000_000_000, help="Total training tokens.")
    ap.add_argument("--tokenizer-docs", type=int, default=200_000)
    ap.add_argument("--source", default=None, help="prepare: only this source key.")
    ap.add_argument("--part", type=int, default=None, help="prepare: only this part index.")
    ap.add_argument("--n-parts", type=int, default=0, help="prepare: parts per source (0 = recipe default).")
    ap.add_argument("--eval-sentences", type=int, default=2000)
    ap.add_argument("--local-text", type=Path, action="append", default=[],
                    help="Local UTF-8 text file(s) (e.g. curated chat/Denglisch sentences).")
    ap.add_argument("--local-weight", type=float, default=0.05)
    ap.add_argument("--micro-batch", type=int, default=32)
    ap.add_argument("--grad-accum", type=int, default=8, help="tokens/step = micro_batch * grad_accum * ctx_len.")
    ap.add_argument("--lr", type=float, default=1e-3)
    ap.add_argument("--min-lr", type=float, default=3e-5)
    ap.add_argument("--schedule", default="wsd", choices=["wsd", "cosine"])
    ap.add_argument("--warmup-ratio", type=float, default=0.02)
    ap.add_argument("--cooldown-ratio", type=float, default=0.15,
                    help="Final share of steps with LR decay and the conversational cooldown mix.")
    ap.add_argument("--weight-decay", type=float, default=0.1)
    ap.add_argument("--save-every", type=int, default=1000)
    ap.add_argument("--eval-every", type=int, default=1000)
    ap.add_argument("--log-every", type=int, default=50)
    ap.add_argument("--val-rows", type=int, default=256, help="Held-out sequences per source for val loss.")
    ap.add_argument("--max-steps", type=int, default=0, help="Stop after N steps this invocation (throughput tests).")
    ap.add_argument("--max-minutes", type=float, default=0, help="Stop (and checkpoint) after N minutes.")
    ap.add_argument("--device", default="auto", choices=["auto", "cuda", "mps", "cpu"])
    ap.add_argument("--compile", action="store_true", help="torch.compile (CUDA).")
    ap.add_argument("--resume", action="store_true", help="Resume from checkpoint_latest.pt if present.")
    ap.add_argument("--quant", default="q4_0_emb8", choices=["q4_0", "q4_0_emb8", "q8_0", "f16"])
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--mix", default="", help='Override mixture, e.g. "typo=0.35,web_chat=0.3,web=0.25,opus=0.1".')
    ap.add_argument("--typo-key", default="typo", choices=list(TYPO_KEYS),
                    help="prepare-typo: typo (letters only) or typomix (plus key mixes).")
    ap.add_argument("--init-from", type=Path, default=None, help="Start from this checkpoint's weights (fine-tune).")
    args = ap.parse_args(argv)

    torch.manual_seed(args.seed)
    np.random.seed(args.seed)
    random.seed(args.seed)

    cfg = PRESETS[args.preset]
    out_dir: Path = args.out_dir
    out_dir.mkdir(parents=True, exist_ok=True)
    shard_dir: Path = args.shard_dir or (out_dir / "shards")
    tok_path: Path = args.tokenizer or (out_dir / "tokenizer.json")
    ckpt_path = out_dir / "checkpoint_latest.pt"
    gguf_path = out_dir / f"{args.lang}_tippwerk_{cfg.name}_{args.quant}.gguf"
    sources = recipe_for(args.lang, args.local_text, args.local_weight if args.local_text else 0.0)
    if args.mix:
        sources = apply_mix(sources, args.mix, args.lang)

    if args.stage == "plan":
        budgets = prepare_budgets(sources, args.tokens, args.cooldown_ratio)
        plan = [{"key": s.key, "budget": budgets[s.key], "n_parts": args.n_parts or s.parallel} for s in sources]
        print(json.dumps(plan))
        return

    if args.stage == "export":
        assert ckpt_path.exists(), f"Checkpoint not found: {ckpt_path}"
        model = TippwerkLM(cfg)
        model.load_state_dict(torch.load(ckpt_path, map_location="cpu", weights_only=False)["model"])
        export_gguf(model, tok_path, gguf_path, lang=args.lang, quant=args.quant, correction="typo" in args.mix,
                    key_mix=any(k in args.mix for k in MIX_KEYS), completion=any(k in args.mix for k in PARTIAL_KEYS))
        return

    if args.stage in ("all", "tokenizer") and not tok_path.exists():
        tokenizer = train_tokenizer(args.lang, sources, cfg.vocab_size, tok_path, args.tokenizer_docs,
                                    args.seed, args.local_text)
    else:
        tokenizer = Tokenizer.from_file(str(tok_path))
        if args.stage in ("all", "tokenizer"):
            print(f"[tokenizer] Reusing {tok_path}")
    assert tokenizer.get_vocab_size() == cfg.vocab_size, \
        f"Tokenizer vocab {tokenizer.get_vocab_size()} != preset vocab {cfg.vocab_size}"
    if args.stage == "tokenizer":
        return

    if args.stage == "prepare-typo":
        n_parts = args.n_parts or 8
        for p in ([args.part] if args.part is not None else range(n_parts)):
            prepare_typo(args.lang, tokenizer, shard_dir, args.tokens // n_parts + 1, p, n_parts, args.seed,
                         key=args.typo_key)
        return

    if args.stage in ("all", "prepare"):
        budgets = prepare_budgets(sources, args.tokens, args.cooldown_ratio)
        for s in sources:
            if args.source and s.key != args.source:
                continue
            n_parts = args.n_parts or s.parallel
            parts = [args.part] if args.part is not None else list(range(n_parts))
            for p in parts:
                prepare_source(args.lang, s, tokenizer, shard_dir, budgets[s.key] // n_parts + 1, part=p,
                               n_parts=n_parts, seed=args.seed + p, local_texts=args.local_text)
        if args.stage == "prepare":
            return

    eval_path = out_dir / f"eval_{args.lang}_chat.txt"
    if args.stage in ("all", "evalset"):
        build_eval_set(shard_dir, eval_path, args.eval_sentences, seed=args.seed)
        if args.stage == "evalset":
            return

    model = train(args, cfg, tokenizer, sources, shard_dir, out_dir)
    if model is not None and args.stage == "all":
        export_gguf(model, tok_path, gguf_path, lang=args.lang, quant=args.quant, correction="typo" in args.mix,
                    key_mix=any(k in args.mix for k in MIX_KEYS), completion=any(k in args.mix for k in PARTIAL_KEYS))
        _notify()


if __name__ == "__main__":
    main()
