"""
Tippwerk LM training on Modal (modal.com).

Data prep runs on cheap parallel CPU containers, training on one GPU; everything (tokenizer,
token shards, checkpoints, metrics, GGUFs) lives in the Modal Volume `tippwerk-lm`, so every
stage is resumable and GPU time is never spent waiting on Hugging Face downloads.

  # 1) Tokenizer + token shards + eval set (CPU only, parallel):
  modal run scripts/modal_train.py --stage data --lang de

  # 2) Throughput test (~300 steps) to measure real tok/s and the ETA before paying for a full run:
  modal run scripts/modal_train.py --stage bench --lang de --preset base --gpu H100

  # 3) Pilot / full run. The training is spawned and the command returns at once; it runs (and
  #    exports GGUFs) on Modal independently of this Mac. Re-run the same command to resume.
  modal run --detach scripts/modal_train.py --stage train --lang de --preset small --tokens 500000000
  modal run --detach scripts/modal_train.py --stage train --lang de --preset base --tokens 6000000000
  modal run scripts/modal_train.py --stage status --lang de --preset base

  # 3b) In-model autocorrect: correction examples from the chat shards, then fine-tune base on them:
  modal run scripts/modal_train.py --stage typo-data --lang de
  modal run --detach scripts/modal_train.py --stage finetune --lang de --preset base --tokens 800000000
  # with key mixes (nearby keys weighted by the touch point), continuing from the -corr run:
  modal run scripts/modal_train.py --stage typo-data --lang de --typo-key typomix
  modal run --detach scripts/modal_train.py --stage finetune --lang de --preset base --run de-base-corrmix \
      --init-from /vol/runs/de-base-corr/checkpoint_latest.pt --tokens 300000000 --lr 3e-4 \
      --mix typomix=0.4,web_chat=0.25,web=0.2,opus=0.1,wiki=0.05

  # 3c) Short dialogue lines (subtitles, Tatoeba) for a chat fine-tune:
  modal run scripts/modal_train.py --stage dialog-data --lang de --typo-tokens 150000000
  modal run --detach scripts/modal_train.py --stage finetune --lang de --preset base --run de-base-chat \
      --init-from /vol/runs/de-base-correal/checkpoint_latest.pt --tokens 600000000 --lr 3e-4 \
      --mix typoreal=0.35,web_chat=0.2,subs=0.15,tatoeba=0.05,opus=0.1,web=0.1,wiki=0.05

  # 4) Fetch GGUFs + metrics into ./runs/<run>/ and compare locally:
  modal run scripts/modal_train.py --stage download --lang de --preset base
  swift run -c release lmtest --eval runs/de-base/eval_de_chat.txt runs/de-base/de_tippwerk_base_q4_0_emb8.gguf

Optional: put a Hugging Face read token into a Modal secret to avoid anonymous rate limits:
  modal secret create huggingface HF_TOKEN=hf_...
  TIPPWERK_HF_SECRET=huggingface modal run scripts/modal_train.py ...
"""

from __future__ import annotations

import os
import sys
from pathlib import Path

import modal

HERE = Path(__file__).resolve().parent
VOL = "/vol"
# Dialogue sources (train_tippwerk_lm.DIALOG_SOURCES) and their prepare parts.
DIALOG_PARTS = {
    "de": [("subs", 4), ("tatoeba", 1)],
    "en": [("subs", 4), ("tatoeba", 1)],
}
VOCAB = {"smoke": 8192, "small": 32768, "base": 32768, "large": 32768}

_vol_name = os.environ.get("TIPPWERK_MODAL_VOLUME", "tippwerk-lm")
app = modal.App("tippwerk-lm")
vol = modal.Volume.from_name(_vol_name, create_if_missing=True)

image = (
    modal.Image.debian_slim(python_version="3.12")
    .pip_install("torch", "numpy", "tokenizers", "datasets", "tqdm")
    .env({"TOKENIZERS_PARALLELISM": "true", "HF_HUB_DOWNLOAD_TIMEOUT": "60"})
    .add_local_file(HERE / "train_tippwerk_lm.py", "/root/train_tippwerk_lm.py")
    .add_local_file(HERE / "typo_noise.py", "/root/typo_noise.py")
)

_hf_secret = os.environ.get("TIPPWERK_HF_SECRET", "huggingface")  # "" disables
SECRETS = [modal.Secret.from_name(_hf_secret)] if _hf_secret else []


def _run(argv: list[str]) -> None:
    sys.path.insert(0, "/root")
    import train_tippwerk_lm as t

    try:
        vol.reload()
    except Exception as e:  # files of a previous stage still open in this container; data is current anyway
        print(f"[modal] volume reload skipped: {e}", flush=True)
    t.ON_CHECKPOINT = vol.commit
    print("$ train_tippwerk_lm.py " + " ".join(argv), flush=True)
    try:
        t.main(argv)
    finally:
        vol.commit()


@app.function(image=image, volumes={VOL: vol}, cpu=8, memory=16384, timeout=4 * 3600, secrets=SECRETS)
def tokenizer_job(argv: list[str]) -> None:
    _run(argv + ["--stage", "tokenizer"])


@app.function(image=image, volumes={VOL: vol}, timeout=600)
def plan_job(argv: list[str]) -> list[dict]:
    sys.path.insert(0, "/root")
    import train_tippwerk_lm as t
    import argparse

    ap = argparse.ArgumentParser()
    ap.add_argument("--lang")
    ap.add_argument("--tokens", type=int)
    ap.add_argument("--cooldown-ratio", type=float, default=0.15)
    a, _ = ap.parse_known_args(argv)
    srcs = t.recipe_for(a.lang)
    budgets = t.prepare_budgets(srcs, a.tokens, a.cooldown_ratio)
    return [{"key": s.key, "budget": budgets[s.key], "n_parts": s.parallel} for s in srcs]


@app.function(image=image, volumes={VOL: vol}, cpu=2, memory=8192, timeout=12 * 3600,
              secrets=SECRETS, retries=2)
def prepare_job(argv: list[str]) -> None:
    _run(argv + ["--stage", "prepare"])


@app.function(image=image, volumes={VOL: vol}, cpu=2, memory=8192, timeout=4 * 3600, retries=2)
def typo_job(argv: list[str]) -> None:
    _run(argv + ["--stage", "prepare-typo"])


@app.function(image=image, volumes={VOL: vol}, timeout=600)
def status_job(run_dir: str) -> str:
    import json

    vol.reload()
    p = Path(run_dir) / "metrics.jsonl"
    if not p.exists():
        return f"no metrics in {run_dir}"
    lines = p.read_text().splitlines()
    steps = [json.loads(l) for l in lines if '"loss"' in l]
    vals = [json.loads(l) for l in lines if '"val_mean"' in l]
    ggufs = sorted(x.name for x in Path(run_dir).glob("*.gguf"))
    out = []
    if steps:
        s = steps[-1]
        out.append(f"step {s['step']:,} | {s['tokens'] / 1e6:,.0f}M tokens | loss {s['loss_ema']:.3f} | "
                   f"lr {s['lr']:.2e} | {s['tok_per_s'] / 1e3:.0f}k tok/s")
    if vals:
        out.append(f"val mean {vals[-1]['val_mean']:.3f} " + str({k: round(v, 3) for k, v in vals[-1]['val'].items()}))
    out.append("ggufs: " + (", ".join(ggufs) or "none yet"))
    return "\n".join(out)


@app.function(image=image, volumes={VOL: vol}, cpu=2, memory=4096, timeout=1800)
def evalset_job(argv: list[str]) -> None:
    _run(argv + ["--stage", "evalset"])


@app.function(image=image, volumes={VOL: vol}, gpu="H100", cpu=8, memory=32768, timeout=24 * 3600,
              retries=modal.Retries(max_retries=3, initial_delay=10.0))
def train_job(argv: list[str], export: bool = True) -> None:
    _run(argv + ["--stage", "train", "--resume", "--compile"])
    if export:
        for q in ("q4_0_emb8", "q4_0", "f16"):
            _run(argv + ["--stage", "export", "--quant", q])


@app.function(image=image, volumes={VOL: vol}, cpu=4, memory=8192, timeout=1800)
def export_job(argv: list[str]) -> None:
    for q in ("q4_0_emb8", "q4_0", "f16"):
        _run(argv + ["--stage", "export", "--quant", q])


@app.function(image=image, volumes={VOL: vol}, timeout=600)
def reset_dir(path: str) -> None:
    import shutil

    vol.reload()
    if path.startswith(f"{VOL}/runs/") and Path(path).exists():
        shutil.rmtree(path)
        vol.commit()


@app.local_entrypoint()
def main(
    stage: str = "all",            # data | bench | train | typo-data | finetune | status | export | download | all
    lang: str = "de",
    preset: str = "base",
    tokens: int = 6_000_000_000,   # training tokens for this run
    data_tokens: int = 6_000_000_000,  # token budget the shards are prepared for (largest planned run)
    gpu: str = "H100",
    micro_batch: int = 64,
    grad_accum: int = 4,
    tokenizer_docs: int = 300_000,
    run: str = "",
    extra: str = "",               # extra args passed through to train_tippwerk_lm.py
    wait: bool = False,            # train/finetune: block until done and download (default: spawn and return)
    typo_tokens: int = 150_000_000,
    mix: str = "typo=0.4,web_chat=0.25,web=0.2,opus=0.1,wiki=0.05",
    init_from: str = "",           # finetune: checkpoint to start from (default: the <lang>-<preset> run)
    typo_key: str = "typo",        # typo-data: typo (letters), typomix (+ key mixes) typopart (+ words cut while typing) or typoreal (+ real-word slips)
    lr: str = "5e-4",              # finetune learning rate
):
    vocab = VOCAB[preset]
    data = f"{VOL}/data/{lang}-{vocab}"
    run = run or (f"{lang}-{preset}-corr" if stage == "finetune" else f"{lang}-{preset}")
    out = f"{VOL}/runs/{run}"
    common = ["--lang", lang, "--preset", preset, "--shard-dir", f"{data}/shards",
              "--tokenizer", f"{data}/tokenizer.json", "--tokenizer-docs", str(tokenizer_docs)] + extra.split()
    train_args = common + ["--out-dir", out, "--tokens", str(tokens),
                           "--micro-batch", str(micro_batch), "--grad-accum", str(grad_accum)]

    if stage in ("data", "all"):
        data_args = common + ["--out-dir", data, "--tokens", str(data_tokens)]
        print(f"[data] tokenizer -> {data}/tokenizer.json")
        tokenizer_job.remote(data_args)
        plan = plan_job.remote(data_args)
        jobs = []
        for p in plan:
            print(f"[data] {p['key']}: {p['budget']:,} tokens in {p['n_parts']} parts")
            for i in range(p["n_parts"]):
                jobs.append(data_args + ["--source", p["key"], "--part", str(i), "--n-parts", str(p["n_parts"])])
        for _ in prepare_job.map(jobs, order_outputs=False):
            pass
        evalset_job.remote(data_args)
        print(f"[data] done: shards in {data}/shards, eval set {data}/eval_{lang}_chat.txt")

    if stage == "bench":
        bench_out = out + "-bench"
        reset_dir.remote(bench_out)
        args = common + ["--out-dir", bench_out, "--tokens", str(tokens), "--micro-batch", str(micro_batch),
                         "--grad-accum", str(grad_accum), "--max-steps", "300", "--log-every", "25",
                         "--eval-every", "150", "--save-every", "100000"]
        train_job.with_options(gpu=gpu).remote(args, export=False)

    if stage == "typo-data":
        args = common + ["--out-dir", data, "--tokens", str(typo_tokens), "--n-parts", "16", "--typo-key", typo_key]
        list(typo_job.map([args + ["--part", str(i)] for i in range(16)], order_outputs=False))
        print(f"[typo] done: {data}/shards/{typo_key}.p*.bin")

    if stage == "dialog-data":  # short dialogue lines (train_tippwerk_lm.DIALOG_SOURCES) for fine-tunes
        jobs = []
        for key, parts in DIALOG_PARTS.get(lang, []):
            args = common + ["--out-dir", data, "--tokens", str(typo_tokens), "--mix", f"{key}=1",
                             "--source", key, "--n-parts", str(parts)]
            jobs += [args + ["--part", str(i)] for i in range(parts)]
            print(f"[dialog] {key}: up to {typo_tokens:,} tokens in {parts} parts")
        for _ in prepare_job.map(jobs, order_outputs=False):
            pass
        print(f"[dialog] done: {data}/shards/{{subs,tatoeba}}.p*.bin")

    if stage == "finetune":
        base_ckpt = init_from or f"{VOL}/runs/{lang}-{preset}/checkpoint_latest.pt"
        train_args += ["--init-from", base_ckpt, "--mix", mix, "--lr", lr, "--cooldown-ratio", "0.3",
                       "--warmup-ratio", "0.03", "--eval-every", "500"]

    if stage in ("train", "finetune", "all"):
        if not wait and stage != "all":
            call = train_job.with_options(gpu=gpu).spawn(train_args)
            print(f"[train] spawned {call.object_id} -> {out}\n"
                  f"  (needs `modal run --detach`, else the run stops with this command)\n"
                  f"  progress: modal run scripts/modal_train.py --stage status --lang {lang} --preset {preset} --run {run}\n"
                  f"  fetch:    modal run scripts/modal_train.py --stage download --lang {lang} --preset {preset} --run {run}")
            return
        train_job.with_options(gpu=gpu).remote(train_args)

    if stage == "export":  # re-export GGUFs from the run's checkpoint (CPU)
        export_job.remote(train_args + (["--mix", mix] if "-corr" in out else []))
        return

    if stage == "status":
        print(status_job.remote(out))
        return

    if stage in ("download", "train", "finetune", "all"):
        local = Path("runs") / run
        local.mkdir(parents=True, exist_ok=True)
        names = [e.path for e in vol.listdir(f"runs/{run}")]
        names += [f"data/{lang}-{vocab}/eval_{lang}_chat.txt"]
        for name in names:
            base = name.rsplit("/", 1)[-1]
            if not (base.endswith(".gguf") or base.endswith(".jsonl") or base.endswith(".txt")):
                continue
            with (local / base).open("wb") as f:
                for chunk in vol.read_file(name):
                    f.write(chunk)
            print(f"[download] {name} -> {local / base}")
