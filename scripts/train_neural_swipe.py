#!/usr/bin/env python3
"""
Train TippwerkNeuralSwipe v2: a compact (~4.3 MB FP32 CoreML, < 1 ms CPU), 100% layout- and
language-agnostic neural swipe encoder trained with CTC loss on the MIT-licensed
`futo-org/swipe.futo.org` human mobile swipe corpora (swipe-1 + swipe-2 informal + swipe-3 rare
+ swipe-4 hard confusables + swipe-5 multilingual) plus synthetic multilingual augmentation.

v2 Upgrades over v1:
  - 10 trajectory channels [B, 10, 64]:
      0: x           normalized [-1, 1]
      1: y           normalized [-1, 1]
      2: dx          local tangent x (* 8)
      3: dy          local tangent y (* 8)
      4: ddx         local curvature x (* 20)
      5: ddy         local curvature y (* 20)
      6: progress    arc-length progress [-1, 1]
      7: log_len     log(1 + arc_len) - 1
      8: t_norm      elapsed time progress [-1, 1]
      9: dt_rel      local dwell / slowness (positive on key pauses/turns, negative on fast bridges)
  - 5-layer Conformer-Lite (d=144, 6 heads, ~1.1M params) + Multi-Scale Proximity + Spatial-RBF CTC
  - Full geometric co-augmentation: rotation, shear, horizontal flip, split-keyboard gap,
    time-reversal, random key-order permutation, and timestamp dropout.

Usage:
  /tmp/swipe-ml-venv/bin/python scripts/train_neural_swipe.py \
      --data-dir /tmp/swipe-v2 \
      --out-model models/open/TippwerkSwipe.mlpackage \
      --epochs 10
"""

import argparse
import json
import math
import random
import time
import unicodedata
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

T_STEPS = 64
MAX_KEYS = 48
MAX_TARGET = 22
IN_CHANNELS = 10


# ---------------------------------------------------------------------------
# Geometry & Timing Feature Extraction (MUST match Swift NeuralSwipeDecoder.swift 1:1)
# ---------------------------------------------------------------------------

def resample_polyline_with_time(
    xs: np.ndarray, ys: np.ndarray, ts: Optional[np.ndarray] = None, count: int = T_STEPS
) -> Tuple[np.ndarray, np.ndarray, np.ndarray, float]:
    """Resamples (x, y, t_norm) into `count` equidistant arc-length points."""
    m = len(xs)
    lin_t = np.linspace(0.0, 1.0, count, dtype=np.float32)
    if m < 2:
        return (
            np.full(count, xs[0], dtype=np.float32),
            np.full(count, ys[0], dtype=np.float32),
            lin_t,
            0.0,
        )
    dx = np.diff(xs)
    dy = np.diff(ys)
    seg = np.hypot(dx, dy)
    cum = np.empty(m, dtype=np.float64)
    cum[0] = 0.0
    np.cumsum(seg, out=cum[1:])
    total = float(cum[-1])
    if total < 1e-6:
        return (
            np.full(count, xs[0], dtype=np.float32),
            np.full(count, ys[0], dtype=np.float32),
            lin_t,
            0.0,
        )
    targets = np.linspace(0.0, total, count, dtype=np.float64)
    out_x = np.interp(targets, cum, xs).astype(np.float32)
    out_y = np.interp(targets, cum, ys).astype(np.float32)
    if ts is not None and len(ts) == m:
        t0 = float(ts[0])
        span = float(ts[-1] - t0)
        if span > 1.0:
            t_rel = np.clip((ts - t0) / span, 0.0, 1.0)
            out_t = np.interp(targets, cum, t_rel).astype(np.float32)
        else:
            out_t = lin_t
    else:
        out_t = lin_t
    return out_x, out_y, out_t, total


# ---------------------------------------------------------------------------
# Layout loading & word-to-key mapping
# ---------------------------------------------------------------------------

def load_layouts(layouts_dir: Path) -> Dict[str, Tuple[List[str], np.ndarray]]:
    out = {}
    for p in sorted(layouts_dir.glob("*.json")):
        with open(p, "r", encoding="utf-8") as f:
            obj = json.load(f)
        name = obj["name"]
        letters = []
        coords = []
        for k in obj["keys"]:
            ch = k["letter"].lower()
            if len(ch) != 1:
                continue
            kx = 2.0 * float(k["cx"]) - 1.0
            ky = 2.0 * float(k["cy"]) - 1.0
            letters.append(ch)
            coords.append((kx, ky))
        if 10 <= len(letters) <= MAX_KEYS:
            out[name] = (letters, np.array(coords, dtype=np.float32))
    return out


def strip_diacritic(ch: str) -> str:
    if ch == "ß":
        return "s"
    nfd = unicodedata.normalize("NFD", ch)
    for c in nfd:
        if unicodedata.category(c) != "Mn":
            return c
    return ch


def word_to_dedup_keys(word: str, char_to_idx: Dict[str, int]) -> Optional[List[int]]:
    seq: List[int] = []
    last = -1
    for ch in word.lower():
        if ch in ("'", "-", "’"):
            continue
        if ch == "ß":
            ki = char_to_idx.get("ß", char_to_idx.get("s", -1))
        else:
            ki = char_to_idx.get(ch, -1)
            if ki < 0:
                ki = char_to_idx.get(strip_diacritic(ch), -1)
        if ki < 0:
            return None
        if ki != last:
            seq.append(ki)
            last = ki
    if len(seq) < 2 or len(seq) > MAX_TARGET:
        return None
    return seq


# ---------------------------------------------------------------------------
# Data preparation (stores [N, 3, 64] float16: x, y, t_norm)
# ---------------------------------------------------------------------------

def parse_jsonl_samples(
    path: Path,
    layouts: Dict[str, Tuple[List[str], np.ndarray]],
    layout_names: List[str],
    default_layout: str = "qwerty",
    max_samples: Optional[int] = None,
    allowed_layouts: Optional[set] = None,
    holdout_de_sessions: Optional[set] = None,
    only_holdout_de: bool = False,
    export_raw_list: Optional[list] = None,
    export_limit: int = 0,
):
    layout_to_id = {n: i for i, n in enumerate(layout_names)}
    char_maps = {n: {c: i for i, c in enumerate(layouts[n][0])} for n in layout_names}

    pts_list = []
    lens_list = []
    lay_list = []
    tgt_list = []
    tlen_list = []

    kept = 0
    if not path.exists():
        return (
            np.zeros((0, 3, T_STEPS), dtype=np.float16),
            np.zeros((0,), dtype=np.float32),
            np.zeros((0,), dtype=np.uint8),
            np.zeros((0, MAX_TARGET), dtype=np.uint8),
            np.zeros((0,), dtype=np.uint8),
        )

    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            if max_samples is not None and kept >= max_samples:
                break
            try:
                r = json.loads(line)
            except Exception:
                continue
            data = r.get("data")
            if not isinstance(data, list) or len(data) < 3:
                continue
            lay = r.get("layout", default_layout)
            if lay not in layout_to_id:
                continue
            if allowed_layouts is not None and lay not in allowed_layouts:
                continue

            lang = r.get("language", "en")
            sess = r.get("session", "")
            if holdout_de_sessions is not None and lang == "de" and lay == "german":
                in_holdout = sess in holdout_de_sessions
                if only_holdout_de and not in_holdout:
                    continue
                if not only_holdout_de and in_holdout:
                    continue
            elif only_holdout_de:
                continue

            word = r.get("word", "").strip()
            if len(word) < 2 or len(word) > 24:
                continue
            dist_val = r.get("distance")
            if dist_val is not None and dist_val > 110.0:
                continue

            seq = word_to_dedup_keys(word, char_maps[lay])
            if seq is None:
                continue

            xs = np.array([2.0 * float(p["x"]) - 1.0 for p in data], dtype=np.float32)
            ys = np.array([2.0 * float(p["y"]) - 1.0 for p in data], dtype=np.float32)
            ts = np.array([float(p.get("t", i * 16.0)) for i, p in enumerate(data)], dtype=np.float64)
            np.clip(xs, -1.6, 1.6, out=xs)
            np.clip(ys, -1.6, 1.6, out=ys)

            coords = layouts[lay][1]
            sx_err = math.hypot(float(xs[0] - coords[seq[0], 0]), float(ys[0] - coords[seq[0], 1]))
            ex_err = math.hypot(float(xs[-1] - coords[seq[-1], 0]), float(ys[-1] - coords[seq[-1], 1]))
            if sx_err > 0.90 or ex_err > 0.95:
                continue

            px, py, pt, total_len = resample_polyline_with_time(xs, ys, ts, T_STEPS)
            pts_list.append(np.stack([px, py, pt], axis=0))  # [3, 64]
            lens_list.append(total_len)
            lay_list.append(layout_to_id[lay])
            padded_tgt = np.zeros(MAX_TARGET, dtype=np.uint8)
            padded_tgt[:len(seq)] = np.array(seq, dtype=np.uint8) + 1
            tgt_list.append(padded_tgt)
            tlen_list.append(len(seq))
            kept += 1

            if export_raw_list is not None and len(export_raw_list) < export_limit:
                t0 = float(data[0].get("t", 0.0))
                export_raw_list.append({
                    "word": word,
                    "language": lang,
                    "layout": lay,
                    "sentence": r.get("sentence", ""),
                    "word_idx": r.get("word_idx", -1),
                    "xs": [round(float(p["x"]), 5) for p in data],
                    "ys": [round(float(p["y"]), 5) for p in data],
                    "ts": [int(round(float(p.get("t", t0 + i * 16.0)) - t0)) for i, p in enumerate(data)],
                })

    if not pts_list:
        return (
            np.zeros((0, 3, T_STEPS), dtype=np.float16),
            np.zeros((0,), dtype=np.float32),
            np.zeros((0,), dtype=np.uint8),
            np.zeros((0, MAX_TARGET), dtype=np.uint8),
            np.zeros((0,), dtype=np.uint8),
        )
    return (
        np.stack(pts_list, axis=0).astype(np.float16),
        np.array(lens_list, dtype=np.float32),
        np.array(lay_list, dtype=np.uint8),
        np.stack(tgt_list, axis=0),
        np.array(tlen_list, dtype=np.uint8),
    )


def generate_synthetic_swipes(
    words: List[str],
    layout_name: str,
    layouts: Dict[str, Tuple[List[str], np.ndarray]],
    layout_id: int,
    n_samples: int,
    seed: int = 42,
):
    """Generates curved, noisy human-like trajectories WITH realistic dwell slowdowns at corners."""
    rng = np.random.default_rng(seed)
    letters, coords = layouts[layout_name]
    char_map = {c: i for i, c in enumerate(letters)}
    valid_seqs = [s for w in words if (s := word_to_dedup_keys(w, char_map)) is not None]
    if not valid_seqs:
        raise RuntimeError(f"No valid words for layout {layout_name}")

    pts_arr = np.empty((n_samples, 3, T_STEPS), dtype=np.float16)
    lens_arr = np.empty(n_samples, dtype=np.float32)
    lay_arr = np.full(n_samples, layout_id, dtype=np.uint8)
    tgt_arr = np.zeros((n_samples, MAX_TARGET), dtype=np.uint8)
    tlen_arr = np.empty(n_samples, dtype=np.uint8)

    for i in range(n_samples):
        seq = valid_seqs[int(rng.integers(0, len(valid_seqs)))]
        wp = coords[seq].copy()
        m = len(seq)
        jitter = float(rng.uniform(0.03, 0.11))
        drift = rng.normal(0.0, jitter * 0.35, size=(1, 2))
        mult = np.ones((m, 1), dtype=np.float32)
        mult[0, 0] = 0.55
        mult[-1, 0] = 0.75
        wp = wp + rng.normal(0.0, jitter, size=(m, 2)) * mult + drift

        xs_l = [wp[0, 0]]
        ys_l = [wp[0, 1]]
        ts_l = [0.0]
        cur_t = 0.0
        for j in range(m - 1):
            d = math.hypot(float(wp[j + 1, 0] - wp[j, 0]), float(wp[j + 1, 1] - wp[j, 1]))
            steps = max(3, int(d / 0.045))
            # Dwell slightly longer near waypoints (start/end of each segment) like a real thumb!
            for s in range(1, steps + 1):
                f = s / steps
                xs_l.append(wp[j, 0] + (wp[j + 1, 0] - wp[j, 0]) * f)
                ys_l.append(wp[j, 1] + (wp[j + 1, 1] - wp[j, 1]) * f)
                dwell = 1.6 if (s == 1 or s == steps) else 0.85
                cur_t += 12.0 * dwell * float(rng.uniform(0.85, 1.15))
                ts_l.append(cur_t)

        xs = np.array(xs_l, dtype=np.float32)
        ys = np.array(ys_l, dtype=np.float32)
        ts = np.array(ts_l, dtype=np.float64)
        passes = int(rng.integers(2, 12))
        for _ in range(passes):
            if len(xs) < 3:
                break
            xs[1:-1] = 0.25 * xs[:-2] + 0.5 * xs[1:-1] + 0.25 * xs[2:]
            ys[1:-1] = 0.25 * ys[:-2] + 0.5 * ys[1:-1] + 0.25 * ys[2:]

        np.clip(xs, -1.5, 1.5, out=xs)
        np.clip(ys, -1.5, 1.5, out=ys)
        px, py, pt, total_len = resample_polyline_with_time(xs, ys, ts, T_STEPS)
        pts_arr[i, 0] = px.astype(np.float16)
        pts_arr[i, 1] = py.astype(np.float16)
        pts_arr[i, 2] = pt.astype(np.float16)
        lens_arr[i] = total_len
        tgt_arr[i, :m] = np.array(seq, dtype=np.uint8) + 1
        tlen_arr[i] = m

    return pts_arr, lens_arr, lay_arr, tgt_arr, tlen_arr


def collect_german_sessions_for_holdout(swipe5_path: Path, frac: float = 0.22) -> set:
    sessions = []
    seen = set()
    with open(swipe5_path, "r", encoding="utf-8") as f:
        for line in f:
            r = json.loads(line)
            if r.get("language") == "de" and r.get("layout") == "german" and isinstance(r.get("data"), list):
                s = r.get("session", "")
                if s and s not in seen:
                    seen.add(s)
                    sessions.append(s)
    rng = random.Random(2026)  # identical seed to v1 for strict apples-to-apples eval!
    rng.shuffle(sessions)
    n_hold = max(1, int(len(sessions) * frac))
    return set(sessions[:n_hold])


def extract_vocab_from_swipe5(swipe5_path: Path, lang: str) -> List[str]:
    words = []
    with open(swipe5_path, "r", encoding="utf-8") as f:
        for line in f:
            r = json.loads(line)
            if r.get("language") == lang:
                w = r.get("word", "").strip()
                if len(w) >= 2:
                    words.append(w)
    return words


def prepare_all_data(data_dir: Path):
    cache_path = data_dir / "prepared_v2.npz"
    layouts = load_layouts(data_dir / "layouts")
    layout_names = sorted(layouts.keys())
    print(f"Loaded layouts: {layout_names}")

    if cache_path.exists():
        print(f"Loading cached v2 dataset from {cache_path}...")
        z = np.load(cache_path, allow_pickle=True)
        return layouts, list(z["layout_names"]), z

    t0 = time.time()
    swipe5 = data_dir / "swipe5.jsonl"
    holdout_de_sess = collect_german_sessions_for_holdout(swipe5, frac=0.22)
    print(f"Holding out {len(holdout_de_sess)} German swipe5 sessions for untouched real-human DE eval")

    # 1. Core real EN (train_450k.jsonl)
    tr1 = parse_jsonl_samples(data_dir / "train_450k.jsonl", layouts, layout_names, default_layout="qwerty")
    print(f"  train_450k (real EN wiki): {len(tr1[0])} swipes")

    # 2. swipe-2 (informal Amazon/TV), swipe-3 (rare/slang), swipe-4 (hard confusables!)
    tr_s2 = parse_jsonl_samples(data_dir / "swipe2.jsonl", layouts, layout_names, default_layout="qwerty")
    tr_s3 = parse_jsonl_samples(data_dir / "swipe3.jsonl", layouts, layout_names, default_layout="qwerty")
    tr_s4 = parse_jsonl_samples(data_dir / "swipe4.jsonl", layouts, layout_names, default_layout="qwerty")
    print(f"  swipe2 (informal): {len(tr_s2[0])}, swipe3 (rare): {len(tr_s3[0])}, swipe4 (hard confusables): {len(tr_s4[0])}")

    # 3. swipe-5 (real multilingual: german, qwertz, azerty, spanish, dvorak, clearflow, kasroz, qwerty)
    tr_s5 = parse_jsonl_samples(
        swipe5, layouts, layout_names,
        allowed_layouts=set(layout_names),
        holdout_de_sessions=holdout_de_sess,
        only_holdout_de=False,
    )
    print(f"  swipe5 train (real multi-layout DE/FR/ES/EN): {len(tr_s5[0])} swipes")

    # 4. Untouched held-out real human DE + EN eval sets (WITH real timestamps `ts`!)
    raw_de_eval = []
    val_de = parse_jsonl_samples(
        swipe5, layouts, layout_names,
        allowed_layouts={"german"},
        holdout_de_sessions=holdout_de_sess,
        only_holdout_de=True,
        export_raw_list=raw_de_eval,
        export_limit=600,
    )
    raw_en_eval = []
    val_en = parse_jsonl_samples(
        data_dir / "dev.jsonl", layouts, layout_names,
        default_layout="qwerty",
        max_samples=5000,
        export_raw_list=raw_en_eval,
        export_limit=600,
    )
    print(f"  val_de (UNTOUCHED real DE): {len(val_de[0])}, val_en (UNTOUCHED real EN): {len(val_en[0])}")

    with open(data_dir / "human_eval_de_v2.json", "w", encoding="utf-8") as f:
        json.dump(raw_de_eval, f, ensure_ascii=False)
    with open(data_dir / "human_eval_en_v2.json", "w", encoding="utf-8") as f:
        json.dump(raw_en_eval, f, ensure_ascii=False)

    # 5. Synthetic multilingual augmentation (German + modern everyday DE words + FR + ES)
    de_words = extract_vocab_from_swipe5(swipe5, "de")
    de_core = [
        "ich", "bin", "heute", "morgen", "schön", "können", "müssen", "möchte", "wäre", "für", "über",
        "größer", "später", "früher", "pünktlich", "Schlüssel", "Läden", "schließen", "Gespräch",
        "vielleicht", "wahrscheinlich", "eigentlich", "zusammen", "Nachricht", "Tastatur", "funktioniert",
        "wir", "wer", "war", "mir", "mit", "und", "uns", "das", "dass", "ist", "ein", "eine", "einen",
        "nicht", "noch", "auch", "aber", "oder", "wenn", "dann", "schon", "immer", "wieder", "sehr",
        "hallo", "danke", "bitte", "gerne", "gut", "super", "leider", "etwas", "gerade", "keine", "Zeit",
        "Bahnhof", "treffen", "Nummer", "schicken", "Wetter", "draußen", "Antwort", "gestern", "Abend",
        "gefallen", "einkaufen", "helfen", "könntest", "Essen", "lecker", "Problem", "gelöst", "Urlaub",
        "Fenster", "Stück", "aufmachen", "Stunde", "Wochenende", "vergessen", "mitzunehmen", "deutlich",
        "besser", "vorher", "Handy", "geschickt", "Sache", "Ruhe", "sprechen", "natürlich", "glücklich",
        "öffnen", "ändern", "Übung", "Büro", "Küche", "Tür", "Zürich", "München", "Köln", "Düsseldorf",
        "Straße", "groß", "weiß", "heiß", "Spaß", "Fußball", "außerdem", "schließlich",
        "WhatsApp", "Update", "Laptop", "Meeting", "WLAN", "Akku", "Podcast", "Screenshot", "Passwort",
        "Stream", "Download", "Backup", "Account", "Termin", "Kalender", "Wohnung", "Arbeit", "Freunde",
    ] * 20
    de_words.extend(de_core)

    fr_words = extract_vocab_from_swipe5(swipe5, "fr")
    es_words = extract_vocab_from_swipe5(swipe5, "es")

    syn_parts = []
    if "german" in layouts:
        syn_parts.append(generate_synthetic_swipes(de_words, "german", layouts, layout_names.index("german"), 45000, seed=201))
    if "azerty" in layouts and fr_words:
        syn_parts.append(generate_synthetic_swipes(fr_words, "azerty", layouts, layout_names.index("azerty"), 8000, seed=202))
    if "spanish" in layouts and es_words:
        syn_parts.append(generate_synthetic_swipes(es_words, "spanish", layouts, layout_names.index("spanish"), 8000, seed=203))

    # Split training pool into:
    #   core_pool: swipe-2/3/4/5 + synthetic multilingual (ALWAYS included every epoch!)
    #   en_pool:   train_450k real EN (freshly sampled every epoch so all 360k+ are seen!)
    core_parts = [tr_s2, tr_s3, tr_s4, tr_s5] + syn_parts
    core_pts = np.concatenate([p[0] for p in core_parts], axis=0)
    core_lens = np.concatenate([p[1] for p in core_parts], axis=0)
    core_lays = np.concatenate([p[2] for p in core_parts], axis=0)
    core_tgts = np.concatenate([p[3] for p in core_parts], axis=0)
    core_tlens = np.concatenate([p[4] for p in core_parts], axis=0)

    print(f"Prepared core_pool={len(core_pts)} + en_pool={len(tr1[0])} = {len(core_pts)+len(tr1[0])} total swipes in {time.time() - t0:.1f}s")
    np.savez(
        cache_path,
        layout_names=np.array(layout_names),
        core_pts=core_pts, core_lens=core_lens, core_lays=core_lays,
        core_tgts=core_tgts, core_tlens=core_tlens,
        en_pts=tr1[0], en_lens=tr1[1], en_lays=tr1[2],
        en_tgts=tr1[3], en_tlens=tr1[4],
        val_en_pts=val_en[0], val_en_lens=val_en[1], val_en_lays=val_en[2],
        val_en_tgts=val_en[3], val_en_tlens=val_en[4],
        val_de_pts=val_de[0], val_de_lens=val_de[1], val_de_lays=val_de[2],
        val_de_tgts=val_de[3], val_de_tlens=val_de[4],
    )
    z = np.load(cache_path, allow_pickle=True)
    return layouts, layout_names, z


# ---------------------------------------------------------------------------
# Model: TippwerkNeuralSwipe v2 (d=144, 5 Conformer-Lite blocks, 6 heads, ~1.1M params)
# ---------------------------------------------------------------------------

class ConformerLiteBlock(nn.Module):
    def __init__(self, d_model: int = 144, n_heads: int = 6, ffn_dim: int = 288, kernel_size: int = 5):
        super().__init__()
        self.norm1 = nn.LayerNorm(d_model)
        self.dwconv = nn.Conv1d(d_model, d_model, kernel_size, padding=kernel_size // 2, groups=d_model)
        self.pwconv = nn.Conv1d(d_model, d_model, 1)

        self.norm2 = nn.LayerNorm(d_model)
        self.n_heads = n_heads
        self.d_head = d_model // n_heads
        self.qkv = nn.Linear(d_model, d_model * 3)
        self.proj = nn.Linear(d_model, d_model)

        self.norm3 = nn.LayerNorm(d_model)
        self.ffn1 = nn.Linear(d_model, ffn_dim)
        self.ffn2 = nn.Linear(ffn_dim, d_model)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        h = self.norm1(x).transpose(1, 2)
        h = self.pwconv(F.gelu(self.dwconv(h))).transpose(1, 2)
        x = x + h

        h = self.norm2(x)
        B, T, D = h.shape
        qkv = self.qkv(h).reshape(B, T, 3, self.n_heads, self.d_head)
        q = qkv[:, :, 0].transpose(1, 2)
        k = qkv[:, :, 1].transpose(1, 2)
        v = qkv[:, :, 2].transpose(1, 2)
        attn = torch.matmul(q, k.transpose(-2, -1)) * (self.d_head ** -0.5)
        attn = F.softmax(attn, dim=-1)
        out = torch.matmul(attn, v).transpose(1, 2).reshape(B, T, D)
        x = x + self.proj(out)

        x = x + self.ffn2(F.gelu(self.ffn1(self.norm3(x))))
        return x


class TippwerkNeuralSwipe(nn.Module):
    def __init__(self, d_model: int = 144, n_layers: int = 5, n_heads: int = 6):
        super().__init__()
        self.d_model = d_model
        self.key_enc = nn.Sequential(
            nn.Linear(10, d_model),
            nn.GELU(),
            nn.Linear(d_model, d_model),
            nn.LayerNorm(d_model),
        )
        self.traj_stem = nn.Sequential(
            nn.Conv1d(IN_CHANNELS, d_model, kernel_size=5, padding=2),
            nn.GELU(),
            nn.Conv1d(d_model, d_model, kernel_size=3, padding=1),
        )
        self.ctx_proj = nn.Linear(d_model * 2, d_model)

        self.blocks = nn.ModuleList([
            ConformerLiteBlock(d_model=d_model, n_heads=n_heads, ffn_dim=d_model * 2, kernel_size=5)
            for _ in range(n_layers)
        ])
        self.final_norm = nn.LayerNorm(d_model)

        self.blank_head = nn.Linear(d_model, 1)
        self.query_head = nn.Linear(d_model, d_model)
        self.delta_xy_head = nn.Linear(d_model, 2)
        self.prec_head = nn.Linear(d_model, 2)

    def encode_keys(self, key_coords: torch.Tensor) -> torch.Tensor:
        kx = key_coords[:, :, 0:1]
        ky = key_coords[:, :, 1:2]
        pi = math.pi
        feats = torch.cat([
            kx, ky,
            torch.sin(pi * kx), torch.cos(pi * kx),
            torch.sin(pi * ky), torch.cos(pi * ky),
            torch.sin(2.0 * pi * kx), torch.cos(2.0 * pi * kx),
            torch.sin(2.0 * pi * ky), torch.cos(2.0 * pi * ky),
        ], dim=-1)
        return self.key_enc(feats)

    def forward(self, trajectory: torch.Tensor, key_coords: torch.Tensor, key_mask: torch.Tensor) -> torch.Tensor:
        """
        trajectory : [B, 10, 64]
        key_coords : [B, 48, 2]
        key_mask   : [B, 48]
        returns    : [B, 64, 49] log_probs (index 0 = blank, indices 1..48 = keys)
        """
        key_emb = self.encode_keys(key_coords)
        mask_bias = (1.0 - key_mask).unsqueeze(1) * (-1e4)

        traj_xy = trajectory[:, 0:2, :].transpose(1, 2)  # [B, T, 2]
        t_sq = (traj_xy * traj_xy).sum(dim=-1, keepdim=True)
        k_sq = (key_coords * key_coords).sum(dim=-1).unsqueeze(1)
        d2 = torch.clamp(t_sq + k_sq - 2.0 * torch.matmul(traj_xy, key_coords.transpose(1, 2)), min=0.0)

        w1 = F.softmax(-d2 * (1.0 / (2.0 * 0.14 * 0.14)) + mask_bias, dim=-1)
        w2 = F.softmax(-d2 * (1.0 / (2.0 * 0.30 * 0.30)) + mask_bias, dim=-1)
        ctx1 = torch.matmul(w1, key_emb)
        ctx2 = torch.matmul(w2, key_emb)

        h = self.traj_stem(trajectory).transpose(1, 2) + self.ctx_proj(torch.cat([ctx1, ctx2], dim=-1))
        for blk in self.blocks:
            h = blk(h)
        h = self.final_norm(h)

        blank_logit = self.blank_head(h)
        q = self.query_head(h)
        dot_logits = torch.matmul(q, key_emb.transpose(1, 2)) * (self.d_model ** -0.5)

        pred_xy = traj_xy + 0.45 * torch.tanh(self.delta_xy_head(h))
        prec = F.softplus(self.prec_head(h)).clamp(max=25.0) + 1.5
        px = pred_xy[:, :, 0:1]
        py = pred_xy[:, :, 1:2]
        ax = prec[:, :, 0:1]
        ay = prec[:, :, 1:2]
        kx = key_coords[:, :, 0].unsqueeze(1)
        ky = key_coords[:, :, 1].unsqueeze(1)
        rbf_logits = -(
            ax * (px * px + kx * kx - 2.0 * px * kx)
            + ay * (py * py + ky * ky - 2.0 * py * ky)
        )

        key_logits = dot_logits + rbf_logits + mask_bias
        logits = torch.cat([blank_logit, key_logits], dim=-1)
        return F.log_softmax(logits.float(), dim=-1)


# ---------------------------------------------------------------------------
# Vectorized Batch Iterator with Full v2 Geometric & Timing Co-Augmentations
# ---------------------------------------------------------------------------

def make_batch_iterator(pts, lens, lays, tgts, tlens, layout_coords_list, batch_size: int, augment: bool, shuffle: bool):
    N = len(pts)
    n_lays = len(layout_coords_list)
    lay_kcoords = np.zeros((n_lays, MAX_KEYS, 2), dtype=np.float32)
    lay_kmask = np.zeros((n_lays, MAX_KEYS), dtype=np.float32)
    lay_kcounts = np.zeros(n_lays, dtype=np.int64)
    for li, kc in enumerate(layout_coords_list):
        k = len(kc)
        lay_kcoords[li, :k] = kc
        lay_kmask[li, :k] = 1.0
        lay_kcounts[li] = k

    prog_row = np.linspace(-1.0, 1.0, T_STEPS, dtype=np.float32)[None, :]
    lin_t_row = np.linspace(0.0, 1.0, T_STEPS, dtype=np.float32)[None, :]
    order = np.random.permutation(N) if shuffle else np.arange(N)

    for start in range(0, N, batch_size):
        idx = order[start:start + batch_size]
        B = len(idx)
        px = pts[idx, 0].astype(np.float32)
        py = pts[idx, 1].astype(np.float32)
        pt = pts[idx, 2].astype(np.float32)  # [B, 64] in [0, 1]
        blays = lays[idx]
        kc = lay_kcoords[blays].copy()
        km = lay_kmask[blays].copy()
        btgts = tgts[idx].astype(np.int64).copy()
        btlens = tlens[idx].astype(np.int64)

        if augment:
            # 1) Time-reversal augmentation (15%): reverse trajectory + target sequence!
            rev = np.random.rand(B) < 0.15
            if np.any(rev):
                px[rev] = px[rev, ::-1]
                py[rev] = py[rev, ::-1]
                pt[rev] = 1.0 - pt[rev, ::-1]
                for i in np.where(rev)[0]:
                    L = int(btlens[i])
                    btgts[i, :L] = btgts[i, :L][::-1]

            # 2) Horizontal flip (30%)
            flip = np.random.rand(B) < 0.30
            if np.any(flip):
                px[flip] = -px[flip]
                kc[flip, :, 0] = -kc[flip, :, 0]

            # 3) Joint affine: scale + rotation + shear + translation (angled thumb invariance!)
            sx = np.random.uniform(0.84, 1.16, size=(B, 1)).astype(np.float32)
            sy = np.random.uniform(0.84, 1.16, size=(B, 1)).astype(np.float32)
            theta = np.random.uniform(-0.14, 0.14, size=(B, 1)).astype(np.float32)  # +-8 deg
            shx = np.random.uniform(-0.08, 0.08, size=(B, 1)).astype(np.float32)
            tx = np.random.uniform(-0.08, 0.08, size=(B, 1)).astype(np.float32)
            ty = np.random.uniform(-0.08, 0.08, size=(B, 1)).astype(np.float32)
            ct = np.cos(theta)
            st = np.sin(theta)
            # Linear 2x2 matrix A = R * Shear * Scale
            a00 = ct * sx
            a01 = (ct * shx - st) * sy
            a10 = st * sx
            a11 = (st * shx + ct) * sy

            npx = a00 * px + a01 * py + tx
            npy = a10 * px + a11 * py + ty
            px, py = npx, npy

            kx0 = kc[:, :, 0]
            ky0 = kc[:, :, 1]
            kc[:, :, 0] = (a00 * kx0 + a01 * ky0 + tx) * km
            kc[:, :, 1] = (a10 * kx0 + a11 * ky0 + ty) * km

            # 4) Simulated split-keyboard gap (12%)
            sp = np.random.rand(B) < 0.12
            if np.any(sp):
                n_sp = int(sp.sum())
                gap = np.random.uniform(0.10, 0.24, size=(n_sp, 1)).astype(np.float32)
                spx = px[sp]
                px[sp] = np.where(spx < 0, spx * (1.0 - gap) - gap, spx * (1.0 - gap) + gap)
                skx = kc[sp, :, 0]
                kc[sp, :, 0] = np.where(skx < 0, skx * (1.0 - gap) - gap, skx * (1.0 - gap) + gap) * km[sp]

            # 5) Mild sensor jitter (25%) + timestamp dropout (15%, teaches robustness when dt is uniform)
            jit = np.random.rand(B) < 0.25
            if np.any(jit):
                n_j = int(jit.sum())
                px[jit] += np.random.normal(0.0, 0.012, size=(n_j, T_STEPS)).astype(np.float32)
                py[jit] += np.random.normal(0.0, 0.012, size=(n_j, T_STEPS)).astype(np.float32)

            tdrop = np.random.rand(B) < 0.15
            if np.any(tdrop):
                pt[tdrop] = lin_t_row

            np.clip(px, -1.6, 1.6, out=px)
            np.clip(py, -1.6, 1.6, out=py)
            total_len = np.sum(np.hypot(np.diff(px, axis=1), np.diff(py, axis=1)), axis=1)

            # 6) Random key-order permutation per layout group -> 100% layout-agnostic!
            for li in range(n_lays):
                sel = np.where(blays == li)[0]
                if len(sel) == 0:
                    continue
                K = int(lay_kcounts[li])
                perm = np.random.permutation(K)
                inv_perm = np.empty(K + 1, dtype=np.int64)
                inv_perm[0] = 0
                inv_perm[perm + 1] = np.arange(1, K + 1, dtype=np.int64)
                kc[sel, :K] = kc[sel][:, perm]
                btgts[sel] = inv_perm[btgts[sel]]
        else:
            total_len = lens[idx].astype(np.float32)

        # 10-channel feature extraction [B, 10, 64] (MUST match Swift NeuralSwipeDecoder.swift!)
        x_prev = np.concatenate([px[:, :1], px[:, :-1]], axis=1)
        x_next = np.concatenate([px[:, 1:], px[:, -1:]], axis=1)
        y_prev = np.concatenate([py[:, :1], py[:, :-1]], axis=1)
        y_next = np.concatenate([py[:, 1:], py[:, -1:]], axis=1)
        t_prev = np.concatenate([pt[:, :1], pt[:, :-1]], axis=1)
        t_next = np.concatenate([pt[:, 1:], pt[:, -1:]], axis=1)

        dx = (x_next - x_prev) * 8.0
        dy = (y_next - y_prev) * 8.0
        ddx = (x_next - 2.0 * px + x_prev) * 20.0
        ddy = (y_next - 2.0 * py + y_prev) * 20.0
        prog = np.broadcast_to(prog_row, (B, T_STEPS)).copy()
        llen = np.broadcast_to((np.log1p(np.maximum(total_len, 0.0)) - 1.0).astype(np.float32)[:, None], (B, T_STEPS)).copy()
        t_norm = pt * 2.0 - 1.0
        dt_rel = np.clip((t_next - t_prev) * 31.5 - 1.0, -2.0, 5.0)

        feats = np.stack([px, py, dx, dy, ddx, ddy, prog, llen, t_norm, dt_rel], axis=1)
        yield (
            torch.from_numpy(feats),
            torch.from_numpy(kc),
            torch.from_numpy(km),
            torch.from_numpy(btgts),
            torch.from_numpy(btlens),
        )


@torch.no_grad()
def evaluate_ctc(model: nn.Module, batch_iter_fn, device: torch.device) -> Tuple[float, float, float]:
    model.eval()
    total_loss = 0.0
    n_batches = 0
    exact = 0
    total = 0
    char_errs = 0
    char_total = 0

    for feats, kcoords, kmask, tgts, tlens in batch_iter_fn():
        feats = feats.to(device)
        kcoords = kcoords.to(device)
        kmask = kmask.to(device)
        with torch.autocast(device.type, dtype=torch.bfloat16, enabled=(device.type == "mps")):
            log_probs = model(feats, kcoords, kmask)

        B = feats.shape[0]
        flat_tgts = torch.cat([tgts[i, :tlens[i]] for i in range(B)])
        in_lens = torch.full((B,), T_STEPS, dtype=torch.long)
        loss = F.ctc_loss(log_probs.transpose(0, 1).cpu(), flat_tgts, in_lens, tlens, blank=0, zero_infinity=True)
        total_loss += float(loss.item())
        n_batches += 1

        preds = log_probs.argmax(dim=-1).cpu().numpy()
        tgts_np = tgts.numpy()
        tlens_np = tlens.numpy()
        for i in range(B):
            seq = []
            prev = 0
            for p in preds[i]:
                if p != 0 and p != prev:
                    seq.append(int(p))
                prev = int(p)
            ref = tgts_np[i, :tlens_np[i]].tolist()
            if seq == ref:
                exact += 1
            m, n = len(ref), len(seq)
            dp = list(range(n + 1))
            for a in range(1, m + 1):
                prev_d = dp[0]
                dp[0] = a
                for b in range(1, n + 1):
                    cur = dp[b]
                    cost = 0 if ref[a - 1] == seq[b - 1] else 1
                    dp[b] = min(dp[b] + 1, dp[b - 1] + 1, prev_d + cost)
                    prev_d = cur
            char_errs += dp[n]
            char_total += m
            total += 1

    return total_loss / max(n_batches, 1), 100.0 * exact / max(total, 1), 100.0 * char_errs / max(char_total, 1)


def export_coreml(model: nn.Module, out_path: Path):
    import coremltools as ct
    import shutil

    model_cpu = model.cpu().eval()
    example_traj = torch.randn(1, IN_CHANNELS, T_STEPS, dtype=torch.float32)
    example_keys = torch.randn(1, MAX_KEYS, 2, dtype=torch.float32)
    example_mask = torch.ones(1, MAX_KEYS, dtype=torch.float32)
    with torch.no_grad():
        traced = torch.jit.trace(model_cpu, (example_traj, example_keys, example_mask))

    mlmodel = ct.convert(
        traced,
        inputs=[
            ct.TensorType(name="trajectory", shape=(1, IN_CHANNELS, T_STEPS), dtype=np.float32),
            ct.TensorType(name="key_coords", shape=(1, MAX_KEYS, 2), dtype=np.float32),
            ct.TensorType(name="key_mask", shape=(1, MAX_KEYS), dtype=np.float32),
        ],
        outputs=[ct.TensorType(name="log_probs", dtype=np.float32)],
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT32,
        minimum_deployment_target=ct.target.iOS17,
    )
    mlmodel.author = "Tippwerk"
    mlmodel.license = "MIT (trained on MIT-licensed swipe.futo.org dataset)"
    mlmodel.short_description = "Tippwerk v2 layout-agnostic CTC neural swipe encoder (64-step geometry + dwell timing + arbitrary key coordinates)."

    out_path.parent.mkdir(parents=True, exist_ok=True)
    if out_path.exists():
        shutil.rmtree(out_path)
    mlmodel.save(str(out_path))

    total_bytes = sum(p.stat().st_size for p in out_path.rglob("*") if p.is_file())
    print(f"Exported CoreML model v2 to {out_path} ({total_bytes / 1_048_576:.2f} MB)")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--data-dir", type=Path, default=Path("/tmp/swipe-v2"))
    parser.add_argument("--out-model", type=Path, default=Path("models/open/TippwerkSwipe.mlpackage"))
    parser.add_argument("--checkpoint", type=Path, default=Path("/tmp/swipe-v2/tippwerk_swipe_v2_best.pt"))
    parser.add_argument("--epochs", type=int, default=10)
    parser.add_argument("--batch-size", type=int, default=512)
    parser.add_argument("--lr", type=float, default=1.4e-3)
    parser.add_argument("--en-per-epoch", type=int, default=140000)
    parser.add_argument("--d-model", type=int, default=144)
    parser.add_argument("--layers", type=int, default=5)
    parser.add_argument("--heads", type=int, default=6)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    print(f"Using device: {device} (BF16 autocast, v2 10-ch timing+geometry)")

    model = TippwerkNeuralSwipe(d_model=args.d_model, n_layers=args.layers, n_heads=args.heads).to(device)
    n_params = sum(p.numel() for p in model.parameters())
    print(f"TippwerkNeuralSwipe v2 params: {n_params:,} (~{n_params * 4 / 1_048_576:.2f} MB FP32)")

    if args.dry_run:
        export_coreml(model, Path("/tmp/test_tippwerk_swipe_v2.mlpackage"))
        return

    layouts, layout_names, z = prepare_all_data(args.data_dir)
    layout_coords_list = [layouts[n][1] for n in layout_names]

    core_pts, core_lens, core_lays, core_tgts, core_tlens = (
        z["core_pts"], z["core_lens"], z["core_lays"], z["core_tgts"], z["core_tlens"]
    )
    en_pts, en_lens, en_lays, en_tgts, en_tlens = (
        z["en_pts"], z["en_lens"], z["en_lays"], z["en_tgts"], z["en_tlens"]
    )
    ve_pts, ve_lens, ve_lays, ve_tgts, ve_tlens = (
        z["val_en_pts"], z["val_en_lens"], z["val_en_lays"], z["val_en_tgts"], z["val_en_tlens"]
    )
    vd_pts, vd_lens, vd_lays, vd_tgts, vd_tlens = (
        z["val_de_pts"], z["val_de_lens"], z["val_de_lays"], z["val_de_tgts"], z["val_de_tlens"]
    )

    en_take = min(args.en_per_epoch, len(en_pts))
    epoch_samples = len(core_pts) + en_take
    steps_per_epoch = math.ceil(epoch_samples / args.batch_size)
    print(f"Per epoch: {len(core_pts)} core (swipe2..5 + syn DE/FR/ES) + {en_take}/{len(en_pts)} rotating real EN = {epoch_samples} swipes ({steps_per_epoch} steps)")

    optimizer = torch.optim.AdamW(model.parameters(), lr=args.lr, weight_decay=1e-4)
    total_steps = args.epochs * steps_per_epoch
    warmup_steps = min(400, total_steps // 10)

    def lr_lambda(step: int) -> float:
        if step < warmup_steps:
            return float(step + 1) / float(max(warmup_steps, 1))
        prog = (step - warmup_steps) / float(max(total_steps - warmup_steps, 1))
        return 0.02 + 0.98 * 0.5 * (1.0 + math.cos(math.pi * prog))

    scheduler = torch.optim.lr_scheduler.LambdaLR(optimizer, lr_lambda)
    rng_ep = np.random.default_rng(12345)

    best_score = -1.0
    for epoch in range(1, args.epochs + 1):
        t0 = time.time()
        model.train()
        running_loss = 0.0
        n_b = 0

        # Rotate across the full 360k+ real EN swipe-1 corpus every epoch!
        en_sel = rng_ep.choice(len(en_pts), size=en_take, replace=False) if en_take < len(en_pts) else np.arange(len(en_pts))
        ep_pts = np.concatenate([core_pts, en_pts[en_sel]], axis=0)
        ep_lens = np.concatenate([core_lens, en_lens[en_sel]], axis=0)
        ep_lays = np.concatenate([core_lays, en_lays[en_sel]], axis=0)
        ep_tgts = np.concatenate([core_tgts, en_tgts[en_sel]], axis=0)
        ep_tlens = np.concatenate([core_tlens, en_tlens[en_sel]], axis=0)

        for feats, kcoords, kmask, tgts, tlens in make_batch_iterator(
            ep_pts, ep_lens, ep_lays, ep_tgts, ep_tlens, layout_coords_list,
            batch_size=args.batch_size, augment=True, shuffle=True,
        ):
            feats = feats.to(device)
            kcoords = kcoords.to(device)
            kmask = kmask.to(device)
            B = feats.shape[0]
            flat_tgts = torch.cat([tgts[i, :tlens[i]] for i in range(B)])
            in_lens = torch.full((B,), T_STEPS, dtype=torch.long)

            optimizer.zero_grad(set_to_none=True)
            with torch.autocast(device.type, dtype=torch.bfloat16, enabled=(device.type == "mps")):
                log_probs = model(feats, kcoords, kmask)
            loss = F.ctc_loss(log_probs.transpose(0, 1).cpu(), flat_tgts, in_lens, tlens, blank=0, zero_infinity=True)
            if not torch.isfinite(loss):
                continue
            loss.backward()
            torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
            optimizer.step()
            scheduler.step()

            running_loss += float(loss.item())
            n_b += 1

        en_loss, en_exact, en_cer = evaluate_ctc(
            model,
            lambda: make_batch_iterator(ve_pts, ve_lens, ve_lays, ve_tgts, ve_tlens, layout_coords_list, 512, False, False),
            device,
        )
        de_loss, de_exact, de_cer = evaluate_ctc(
            model,
            lambda: make_batch_iterator(vd_pts, vd_lens, vd_lays, vd_tgts, vd_tlens, layout_coords_list, 512, False, False),
            device,
        )
        dt = time.time() - t0
        lr_now = scheduler.get_last_lr()[0]
        print(
            f"Epoch {epoch:02d}/{args.epochs} ({dt:4.1f}s, lr={lr_now:.5f}) | "
            f"train_loss={running_loss/n_b:.4f} | "
            f"val_EN: loss={en_loss:.4f} exact={en_exact:5.1f}% CER={en_cer:4.2f}% | "
            f"val_DE: loss={de_loss:.4f} exact={de_exact:5.1f}% CER={de_cer:4.2f}%",
            flush=True,
        )

        score = 0.5 * en_exact + 0.5 * de_exact
        if score > best_score:
            best_score = score
            torch.save(model.state_dict(), args.checkpoint)

    print(f"\nBest v2 combined val exact-match: {best_score:.2f}%. Reloading best checkpoint and exporting CoreML...")
    model.load_state_dict(torch.load(args.checkpoint, map_location="cpu", weights_only=True))
    export_coreml(model, args.out_model)


if __name__ == "__main__":
    main()
