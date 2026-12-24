#!/usr/bin/env python3
"""
Synthetic typing errors for German (QWERTZ) / English (QWERTY) — two uses:

1) Typo test set for the autocorrect (`lmtest --typo-eval`), from held-out sentences:
     python3 scripts/typo_noise.py testset runs/typo/eval_de_chat.txt -o runs/typo/typos_de.tsv
   TSV columns: kind, context (clean text before the word), typed, taps, truth.
   `taps` = per typed character the touch offset from the hit key's centre in key units
   ("dx,dy;dx,dy;…"), so the evaluation reproduces near-miss geometry, not just key centres.

2) Correction training lines in the reserved-token format of train_tippwerk_lm.py
   (context, typed letters as <CHAR_*> tokens, then the intended word):
     python3 scripts/typo_noise.py train corpus.txt -o corrections.txt
   e.g. "Ich habe<XBU><CHAR_H><CHAR_S><CHAR_B><CHAR_E><XBC> habe<XEC>"
   (the truth keeps its leading space so it uses the model's normal word tokens).
   Usable as `--local-text corrections.txt` (the tokenizer maps the reserved tokens 1:1).

Error model (per word, weights in KINDS): Gaussian touch noise on the real Tippwerk key grid,
transposition, dropped letter, extra neighbour letter, umlaut/ß typed without (a/o/u/ss),
noun typed lowercase, missing space (two words glued), space bar missed into the letter row
above it (c v b n m), plus clean words to measure false corrections. `--kinds real` (training
key typoreal) adds `realword`: one slip that yields another common word ("ein" -> "win"), with the
tap near the border towards the meant key, and weights the weak kinds (drop, case, nospace) up.
"""

from __future__ import annotations

import argparse
import math
import random
import re
import sys
from pathlib import Path

# Key grid in key units, matching Layouts.german/qwerty: rows 0 and 1 have 11 (DE) keys and no
# stagger, row 2 is shift(1.5) + 7 letters + delete(1.5), centred.
LAYOUTS = {
    "de": (["qwertzuiopü", "asdfghjklöä", "yxcvbnm"], [0.0, 0.0, 2.0]),
    "en": (["qwertyuiop", "asdfghjkl", "zxcvbnm"], [0.0, 0.5, 1.5]),
}
LONG_PRESS = {"ß": "s"}  # typed via long press on s
UMLAUT_PLAIN = {"ä": "a", "ö": "o", "ü": "u", "ß": "ss", "Ä": "A", "Ö": "O", "Ü": "U"}
SPACE_ROW = {"de": "cvbnm", "en": "cvbnm"}

KINDS = {  # relative frequency among sampled words
    "clean": 0.30,
    "touch": 0.22,
    "swap": 0.07,
    "drop": 0.08,
    "extra": 0.06,
    "umlaut": 0.08,
    "case": 0.05,
    "nospace": 0.08,
    "spacehit": 0.06,
}
# typoreal: real-word slips plus more of the kinds the keyboard still misses most.
KINDS_REAL = {
    "clean": 0.30,
    "touch": 0.18,
    "swap": 0.06,
    "drop": 0.10,
    "extra": 0.05,
    "umlaut": 0.07,
    "case": 0.07,
    "nospace": 0.09,
    "spacehit": 0.05,
    "realword": 0.10,
}
KIND_SETS = {"default": KINDS, "real": KINDS_REAL}
REALWORD_MIN_COUNT = 30  # a slip only counts as a real word if it was seen this often


class Vocab:
    """Running word counts (lowercase) of the text seen so far, to tell real-word slips from typos."""

    def __init__(self):
        self.counts: dict[str, int] = {}

    def add(self, text: str):
        for m in WORD_RE.finditer(text):
            w = m.group().lower()
            self.counts[w] = self.counts.get(w, 0) + 1

    def common(self, w: str) -> bool:
        return self.counts.get(w.lower(), 0) >= REALWORD_MIN_COUNT


WORD_RE = re.compile(r"[A-Za-zÄÖÜäöüß]+")


class Keyboard:
    def __init__(self, lang: str):
        rows, offsets = LAYOUTS[lang]
        self.lang = lang
        self.pos: dict[str, tuple[float, float]] = {}
        for r, (row, off) in enumerate(zip(rows, offsets)):
            for i, ch in enumerate(row):
                self.pos[ch] = (off + i + 0.5, r + 0.5)

    def has(self, ch: str) -> bool:
        c = ch.lower()
        return c in self.pos or c in LONG_PRESS

    def centre(self, ch: str) -> tuple[float, float]:
        c = ch.lower()
        return self.pos[LONG_PRESS.get(c, c)]

    def nearest(self, x: float, y: float) -> str:
        return min(self.pos, key=lambda k: (self.pos[k][0] - x) ** 2 + (self.pos[k][1] - y) ** 2)

    def neighbour(self, ch: str, rng: random.Random) -> str:
        cx, cy = self.centre(ch)
        near = [k for k, (x, y) in self.pos.items() if k != ch.lower() and math.hypot(x - cx, y - cy) < 1.2]
        return rng.choice(near) if near else ch

    def tap(self, ch: str, rng: random.Random, sx: float, sy: float) -> tuple[str, float, float]:
        """Intended `ch` -> (hit character, dx, dy relative to the hit key's centre)."""
        if ch.lower() in LONG_PRESS:  # long press: no slip to a neighbour
            return ch, rng.gauss(0, 0.15), rng.gauss(0, 0.15)
        cx, cy = self.centre(ch)
        x, y = cx + rng.gauss(0, sx), cy + rng.gauss(0, sy)
        hit = self.nearest(x, y)
        hx, hy = self.pos[hit]
        out = hit.upper() if ch.isupper() else hit
        return out, round(x - hx, 2), round(y - hy, 2)


def type_word(kb: Keyboard, intended: str, rng: random.Random, sx=0.2, sy=0.22) -> tuple[str, list]:
    """Taps every letter with mild noise (careful typist) -> typed string + offsets."""
    typed, taps = [], []
    for ch in intended:
        hit, dx, dy = kb.tap(ch, rng, sx, sy)
        typed.append(hit)
        taps.append((dx, dy))
    return "".join(typed), taps


def corrupt(kb: Keyboard, word: str, nxt: str | None, kind: str, rng: random.Random, sentence_start=False,
            vocab: Vocab | None = None):
    """Returns (typed, taps, truth) or None if `kind` doesn't apply to this word."""
    lw = len(word)
    if kind == "realword":
        return realword_slip(kb, word, rng, vocab) if vocab is not None and lw >= 2 else None
    if kind == "clean":
        typed, taps = type_word(kb, word, rng, 0.12, 0.12)
        return (typed, taps, word) if typed == word else None
    if kind == "touch":
        if lw < 3:
            return None
        for _ in range(8):  # sloppy typist; keep only results that actually differ
            typed, taps = type_word(kb, word, rng, 0.42, 0.38)
            if typed != word and sum(a != b for a, b in zip(typed, word)) <= max(1, lw // 4):
                return typed, taps, word
        return None
    base, taps = type_word(kb, word, rng, 0.12, 0.12)
    if base != word:
        return None
    if kind == "swap" and lw >= 4:
        i = rng.randrange(1, lw - 1)
        if word[i] == word[i + 1]:
            return None
        s = word[:i] + word[i + 1] + word[i] + word[i + 2:]
        return s, _retap(kb, s, rng), word
    if kind == "drop" and lw >= 4:
        i = rng.randrange(1, lw)
        s = word[:i] + word[i + 1:]
        return s, _retap(kb, s, rng), word
    if kind == "extra" and lw >= 3:
        i = rng.randrange(1, lw)
        extra = kb.neighbour(word[i - 1], rng) if rng.random() < 0.7 else word[i - 1]
        s = word[:i] + extra + word[i:]
        return s, _retap(kb, s, rng), word
    if kind == "umlaut" and any(c in UMLAUT_PLAIN for c in word):
        s = "".join(UMLAUT_PLAIN.get(c, c) for c in word)
        return s, _retap(kb, s, rng), word
    if kind == "case" and not sentence_start and word[0].isupper() and lw >= 3 and word[1:].islower():
        s = word.lower()
        return s, _retap(kb, s, rng), word
    if kind in ("nospace", "spacehit") and nxt and lw >= 2 and len(nxt) >= 2:
        glue = rng.choice(SPACE_ROW[kb.lang]) if kind == "spacehit" else ""
        s = word + glue + nxt
        return s, _retap(kb, s, rng), word + " " + nxt
    return None


def realword_slip(kb: Keyboard, word: str, rng: random.Random, vocab: Vocab):
    """One slip that gives another common word: a neighbouring key (tapped near the border towards
    the meant key), a dropped, doubled or swapped letter."""
    lw = len(word)
    for _ in range(12):
        op = rng.choices(["sub", "drop", "extra", "swap"], [0.6, 0.15, 0.1, 0.15])[0]
        i = rng.randrange(lw)
        ch = word[i]
        if op == "sub":
            if ch.lower() in LONG_PRESS or not kb.has(ch):
                continue
            n = kb.neighbour(ch, rng)
            n = n.upper() if ch.isupper() else n
            s = word[:i] + n + word[i + 1:]
        elif op == "drop" and lw >= 3:
            s = word[:i] + word[i + 1:]
        elif op == "extra":
            s = word[:i + 1] + ch + word[i + 1:]
        elif op == "swap" and i + 1 < lw and word[i] != word[i + 1]:
            s = word[:i] + word[i + 1] + word[i] + word[i + 2:]
        else:
            continue
        if s.lower() == word.lower() or not vocab.common(s) or not all(kb.has(c) for c in s):
            continue
        taps = _retap(kb, s, rng)
        if op == "sub":  # near miss: 30-48% of the way from the hit key towards the meant one
            (hx, hy), (mx, my) = kb.centre(s[i]), kb.centre(ch)
            f = rng.uniform(0.3, 0.48)
            taps[i] = (round((mx - hx) * f + rng.gauss(0, 0.05), 2), round((my - hy) * f + rng.gauss(0, 0.05), 2))
        return s, taps, word
    return None


def _retap(kb: Keyboard, s: str, rng: random.Random) -> list:
    return [(round(rng.gauss(0, 0.12), 2), round(rng.gauss(0, 0.12), 2)) for _ in s]


def sentence_samples(kb: Keyboard, sentence: str, rng: random.Random, per_sentence: int,
                     kinds_w: dict[str, float] | None = None, vocab: Vocab | None = None):
    words = [(m.start(), m.end()) for m in WORD_RE.finditer(sentence)]
    if not words:
        return
    picks = rng.sample(range(len(words)), min(per_sentence, len(words)))
    kinds_w = kinds_w or KINDS
    kinds, weights = list(kinds_w), list(kinds_w.values())
    for wi in sorted(picks):
        s, e = words[wi]
        word = sentence[s:e]
        if not all(kb.has(c) for c in word):
            continue
        nxt = None
        if wi + 1 < len(words) and sentence[e:words[wi + 1][0]] == " ":
            nxt = sentence[words[wi + 1][0]:words[wi + 1][1]]
        start = not sentence[:s].strip() or sentence[:s].rstrip()[-1] in ".!?"
        w = [x * (6 if k == "umlaut" and any(c in UMLAUT_PLAIN for c in word) else 1) for k, x in zip(kinds, weights)]
        for _ in range(4):
            kind = rng.choices(kinds, w)[0]
            r = corrupt(kb, word, nxt, kind, rng, start, vocab)
            if r:
                typed, taps, truth = r
                yield kind, sentence[:s], typed, taps, truth
                break


# Key mixes: instead of one <CHAR_*> per tap the keyboard can feed the model a weighted mix of the
# <CHAR_*> embeddings of the keys near the touch point (Gaussian in key units). Shared by training
# (train_tippwerk_lm.py prepare-typo with --typo-key typomix) and the keyboard (Suggester.keyMix).
MIX_ALPHABET = "abcdefghijklmnopqrstuvwxyzäöüß"
MIX_SIGMA = 0.4
MIX_KEYS = 4
MIX_FLOOR = 0.03


def key_mix(kb: Keyboard, hit: str, dx: float, dy: float) -> list[tuple[int, float]]:
    """Tap on `hit` at offset (dx, dy) from its centre -> [(MIX_ALPHABET index, weight)], weights sum to 1."""
    c = hit.lower()
    if c in LONG_PRESS or c not in kb.pos:
        return [(MIX_ALPHABET.index(c), 1.0)] if c in MIX_ALPHABET else []
    hx, hy = kb.pos[c]
    x, y = hx + dx, hy + dy
    near = sorted(((math.exp(-((px - x) ** 2 + (py - y) ** 2) / (2 * MIX_SIGMA ** 2)), k)
                   for k, (px, py) in kb.pos.items()), reverse=True)[:MIX_KEYS]
    tot = sum(w for w, _ in near)
    kept = [(MIX_ALPHABET.index(k), w / tot) for w, k in near if w / tot >= MIX_FLOOR and k in MIX_ALPHABET]
    tot = sum(w for _, w in kept)
    return [(i, w / tot) for i, w in kept]


def char_token(c: str) -> str:
    u = c.upper()
    return {"Ä": "<CHAR_AE>", "Ö": "<CHAR_OE>", "Ü": "<CHAR_UE>", "ß": "<CHAR_SS>"}.get(u, f"<CHAR_{u}>")


# Word still being typed: the letters end with this marker instead of <XBC> and the model names the
# whole intended word (completion + correction for the suggestion strip while typing).
PARTIAL_MARKER = "<|reserved_0|>"


def correction_line(context: str, typed: str, truth: str, partial: bool = False) -> str:
    """Training/inference format; the keyboard builds the same prompt up to `<XBC>` (or the partial marker)."""
    end = PARTIAL_MARKER if partial else "<XBC>"
    return f"{context.rstrip()}<XBU>{''.join(char_token(c) for c in typed)}{end} {truth}<XEC>"


def partial_sample(kb: Keyboard, word: str, rng: random.Random):
    """An intended word cut while typing (2..len-1 letters, half of them typed sloppily) -> (typed, taps)."""
    if len(word) < 4 or not all(kb.has(c) for c in word):
        return None
    k = rng.randint(max(2, len(word) // 3), len(word) - 1)
    prefix = word[:k]
    if rng.random() < 0.5:  # sloppy, at most a quarter of the letters off (like kind "touch")
        for _ in range(8):
            typed, taps = type_word(kb, prefix, rng, 0.42, 0.38)
            if sum(a != b for a, b in zip(typed, prefix)) <= max(1, k // 4):
                return typed, taps
    return type_word(kb, prefix, rng, 0.12, 0.12)


_SENT_SPLIT = re.compile(r"(?<=[.!?…])\s+|\n+")


def _tail(text: str, max_chars: int) -> str:
    if len(text) <= max_chars:
        return text
    t = text[-max_chars:]
    sp = t.find(" ")
    return t[sp + 1:] if 0 <= sp < len(t) - 1 else t


def doc_samples(kb: Keyboard, doc: str, rng: random.Random, per_sentence: int = 1, max_ctx: int = 240,
                kinds_w: dict[str, float] | None = None, vocab: Vocab | None = None):
    """Samples across a whole document; the context includes preceding sentences (as typed in a chat).
    With `vocab` (needed for `realword`) the document's words are counted first."""
    if vocab is not None:
        vocab.add(doc)
    prev = ""
    for sent in _SENT_SPLIT.split(doc):
        sent = sent.strip()
        if not sent:
            continue
        for kind, ctx, typed, taps, truth in sentence_samples(kb, sent, rng, per_sentence, kinds_w, vocab):
            yield kind, _tail((prev + " " + ctx) if prev else ctx, max_ctx), typed, taps, truth
        prev = _tail((prev + " " + sent) if prev else sent, max_ctx)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("mode", choices=["testset", "train"])
    ap.add_argument("input", help="one sentence per line")
    ap.add_argument("-o", "--output", required=True)
    ap.add_argument("--lang", default="de", choices=sorted(LAYOUTS))
    ap.add_argument("--per-sentence", type=int, default=3)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--partial", action="store_true", help="testset: words cut while typing (kind 'partial')")
    ap.add_argument("--kinds", default="default", choices=sorted(KIND_SETS),
                    help="error mix; 'real' adds real-word slips (vocabulary counted from the input first)")
    ap.add_argument("--only", help="keep only these kinds (comma-separated), e.g. realword,clean")
    a = ap.parse_args(argv)

    rng = random.Random(a.seed)
    kb = Keyboard(a.lang)
    counts: dict[str, int] = {}
    kinds_w = KIND_SETS[a.kinds]
    vocab = None
    if "realword" in kinds_w:
        vocab = Vocab()
        with open(a.input, encoding="utf-8") as fin:
            for line in fin:
                vocab.add(line)
    only = set(a.only.split(",")) if a.only else None
    with open(a.input, encoding="utf-8") as fin, open(a.output, "w", encoding="utf-8") as fout:
        if a.mode == "testset":
            fout.write("kind\tcontext\ttyped\ttaps\ttruth\n")
        for line in fin:
            line = line.strip().replace("\t", " ")
            samples = sentence_samples(kb, line, rng, a.per_sentence, kinds_w, vocab)
            if only:
                samples = [x for x in samples if x[0] in only]
            if a.partial:
                samples = [("partial", ctx, *ps, truth) for _, ctx, _, _, truth in samples
                           if " " not in truth for ps in [partial_sample(kb, truth, rng)] if ps]
            for kind, ctx, typed, taps, truth in samples:
                counts[kind] = counts.get(kind, 0) + 1
                if a.mode == "testset":
                    t = ";".join(f"{dx},{dy}" for dx, dy in taps)
                    fout.write(f"{kind}\t{ctx}\t{typed}\t{t}\t{truth}\n")
                else:
                    fout.write(correction_line(ctx, typed, truth) + "\n")
    total = sum(counts.values())
    print(f"{total} samples -> {a.output}", file=sys.stderr)
    for k in list(kinds_w) + ["partial"]:
        print(f"  {k:9s} {counts.get(k, 0):6d}", file=sys.stderr)


if __name__ == "__main__":
    main()
