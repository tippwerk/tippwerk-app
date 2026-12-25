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

vllm_image = (
    modal.Image.debian_slim(python_version="3.12")
    .pip_install("vllm", "datasets", "huggingface_hub", "hf_transfer")
    .env({"HF_HUB_ENABLE_HF_TRANSFER": "1", "VLLM_WORKER_MULTIPROC_METHOD": "spawn"})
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


@app.function(image=vllm_image, volumes={VOL: vol}, gpu="H100", cpu=8, memory=32768,
              timeout=3 * 3600, secrets=SECRETS)
def synth_chat_job(
    lang: str,
    out_path: str,
    count: int = 35_000,
    model_id: str = "Qwen/Qwen2.5-14B-Instruct",
    seed: int = 42,
) -> dict:
    """Generates grounded, authentic everyday messenger dialogues using an Apache-2.0 LLM + CC-BY-4.0 SODA seeds."""
    import random
    import re
    import time
    from datasets import load_dataset
    from vllm import LLM, SamplingParams

    vol.reload()
    dest = Path(out_path)
    dest.parent.mkdir(parents=True, exist_ok=True)

    existing = 0
    if dest.exists():
        raw_text = dest.read_text(encoding="utf-8", errors="ignore").strip()
        if raw_text:
            existing = len([b for b in raw_text.split("\n\n") if b.strip()])
    print(f"[synth-chat] {dest}: {existing:,}/{count:,} existing dialogues", flush=True)
    if existing >= count:
        return {"dialogues": existing, "path": out_path}

    # Stream diverse everyday social situations from allenai/soda (CC-BY 4.0).
    t0 = time.time()
    need = count - existing
    ds = load_dataset("allenai/soda", split="train", streaming=True).shuffle(seed=seed, buffer_size=10_000)
    seeds: list[str] = []
    seen_nar: set[int] = set()
    skipped = 0
    for row in ds:
        nar = (row.get("narrative") or "").strip()
        if not nar or len(nar) < 15:
            continue
        h = hash(nar.lower())
        if h in seen_nar:
            continue
        seen_nar.add(h)
        if skipped < existing:
            skipped += 1
            continue
        seeds.append(nar)
        if len(seeds) >= need:
            break
    print(f"[synth-chat] Collected {len(seeds):,} SODA seed situations in {time.time() - t0:.1f}s", flush=True)

    if lang == "de":
        sys_prompt = (
            "Du schreibst absolut realistische, moderne deutsche Handy-Chats (wie auf WhatsApp oder Signal). "
            "Regeln:\n"
            "- Schreibe 8 bis 14 sehr natürliche, kurze Chat-Nachrichten (je 2 bis 16 Wörter), passend zur vorgegebenen Alltagssituation.\n"
            "- Übertrage die Situation frei und natürlich in den deutschen Alltag (keine steife Übersetzung, keine amerikanischen Namen oder Floskeln).\n"
            "- Jede Nachricht steht in genau einer eigenen Zeile.\n"
            "- KEINE Namen, KEINE Sprecher-Labels (kein 'A:', 'B:', 'Anna:'), KEINE Zeitstempel, KEINE Anführungszeichen, KEINE Aufzählungszeichen.\n"
            "- Authentisches Alltagsdeutsch mit guter Rechtschreibung und Groß-/Kleinschreibung, aber lockerer Sprache (z.B. 'hab', 'grad', 'echt', 'passt', 'kein Stress', 'bin gleich da', gelegentlich natürliches Denglisch).\n"
            "- Maximal 1 bis 2 passende Emojis im ganzen Chat (oder gar keins), nicht übertreiben.\n"
            "- Gib NUR die Chat-Zeilen aus, ohne Einleitung oder Kommentar."
        )
        styles = [
            "Stil: Enge Freunde, lockeres Du, schnelle kurze Nachrichten.",
            "Stil: Partner oder Familie, vertrautes Du, alltagsnah und direkt.",
            "Stil: Gute Bekannte oder WG/Nachbarn, freundliches Du.",
            "Stil: Kollegen im Job, lockeres Du, kurz und pragmatisch.",
            "Stil: Höfliches Sie (z.B. Termin, Handwerker, Kollege), trotzdem kurz wie im Messenger.",
        ]
    else:
        sys_prompt = (
            "You write completely realistic, modern everyday smartphone text chats (like iMessage or WhatsApp). "
            "Rules:\n"
            "- Write 8 to 14 natural, short chat messages (2 to 16 words each) inspired by the given everyday situation.\n"
            "- Put each message on its own line.\n"
            "- NO names, NO speaker labels (no 'A:', 'B:', 'Alex:'), NO timestamps, NO quotation marks, NO bullet points.\n"
            "- Natural casual texting tone with clean spelling, contractions, and everyday phrasing.\n"
            "- Use at most 1 to 2 fitting emojis in the whole chat (or none).\n"
            "- Output ONLY the chat lines, with no intro or commentary."
        )
        styles = [
            "Style: Close friends, casual and quick texts.",
            "Style: Partner or family, warm and direct everyday messages.",
            "Style: Roommates or acquaintances, friendly casual tone.",
            "Style: Coworkers, brief and pragmatic chat.",
            "Style: Polite everyday coordination, still concise like texting.",
        ]

    llm = LLM(
        model=model_id,
        dtype="bfloat16",
        max_model_len=1024,
        gpu_memory_utilization=0.90,
        enable_prefix_caching=True,
    )
    tok = llm.get_tokenizer()
    params = SamplingParams(temperature=0.88, top_p=0.92, max_tokens=320, repetition_penalty=1.05)

    speaker_re = re.compile(r"^(?:[A-Za-zÄÖÜäöüß0-9_.-]{1,18}\s*:\s*|[-•*]\s+|\d+\.\s+)")
    meta_re = re.compile(r"^(?:hier ist|natürlich|gerne|sicher|chat:|dialog:|here is|sure[,!]|certainly)", re.I)

    def clean_dialogue(text: str) -> str | None:
        lines: list[str] = []
        for raw in text.splitlines():
            s = raw.strip()
            if not s:
                continue
            s = speaker_re.sub("", s).strip()
            s = s.strip('"„“”»«\'')
            if not s or len(s) < 2 or len(s) > 200:
                continue
            if meta_re.search(s) or "```" in s:
                continue
            if not any(c.isalpha() for c in s):
                continue
            lines.append(s)
        if len(lines) < 4:
            return None
        return "\n".join(lines[:18])

    rng = random.Random(seed + existing)
    chunk_size = 4000
    written = existing
    total_lines = 0
    shown_samples = False
    t_gen = time.time()

    for start in range(0, len(seeds), chunk_size):
        batch_seeds = seeds[start:start + chunk_size]
        prompts = []
        for i, nar in enumerate(batch_seeds):
            style = styles[(existing + start + i) % len(styles)]
            user_msg = (
                f"Situation: {nar}\n{style}"
                if lang == "de"
                else f"Situation: {nar}\n{style}"
            )
            msgs = [
                {"role": "system", "content": sys_prompt},
                {"role": "user", "content": user_msg},
            ]
            prompts.append(tok.apply_chat_template(msgs, tokenize=False, add_generation_prompt=True))

        outputs = llm.generate(prompts, params, use_tqdm=False)
        cleaned: list[str] = []
        for out in outputs:
            c = clean_dialogue(out.outputs[0].text)
            if c:
                cleaned.append(c)
                total_lines += c.count("\n") + 1

        if cleaned:
            mode = "a" if dest.exists() and dest.stat().st_size > 0 else "w"
            with dest.open(mode, encoding="utf-8") as f:
                if mode == "a":
                    f.write("\n\n")
                f.write("\n\n".join(cleaned))
            vol.commit()
            written += len(cleaned)

        if not shown_samples and cleaned:
            shown_samples = True
            print("[synth-chat] === SAMPLE GENERATED DIALOGUES ===", flush=True)
            for s in rng.sample(cleaned, min(4, len(cleaned))):
                print("---\n" + s, flush=True)
            print("[synth-chat] === END SAMPLES ===", flush=True)

        elapsed = time.time() - t_gen
        rate = (written - existing) / max(1e-6, elapsed)
        print(f"[synth-chat] {written:,}/{count:,} dialogues ({total_lines:,} new msgs, "
              f"{rate:.1f} dlg/s, {elapsed / 60:.1f} min)", flush=True)

    return {"dialogues": written, "new_messages": total_lines, "path": out_path}


@app.function(image=image, volumes={VOL: vol}, timeout=600)
def reset_dir(path: str) -> None:
    import shutil

    vol.reload()
    if path.startswith(f"{VOL}/runs/") and Path(path).exists():
        shutil.rmtree(path)
        vol.commit()


@app.local_entrypoint()
def main(
    stage: str = "all",            # data | bench | train | typo-data | dialog-data | chat-data | synth-chat | finetune | status | export | download | all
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
    synth_count: int = 35_000,     # synth-chat / chat-data: number of grounded everyday dialogues to generate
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

    if stage in ("synth-chat", "chat-data"):
        synth_txt = f"{data}/synth_chat_{lang}.txt"
        # Kick off wildchat CPU sharding concurrently with GPU synthetic chat generation when running chat-data.
        wc_calls = []
        if stage == "chat-data":
            print(f"[chat-data] spawning wildchat (ODC-BY, 4 CPU parts) + synth_chat ({synth_count:,} dialogues on {gpu})")
            wc_base = common + ["--out-dir", data, "--tokens", str(typo_tokens), "--mix", "wildchat=1",
                                "--source", "wildchat", "--n-parts", "4"]
            wc_calls = [prepare_job.spawn(wc_base + ["--part", str(i)]) for i in range(4)]

        synth_res = synth_chat_job.with_options(gpu=gpu).remote(lang=lang, out_path=synth_txt, count=synth_count)
        print(f"[synth-chat] finished: {synth_res}")

        # Tokenize synth_chat text file into shard(s).
        sc_args = common + ["--out-dir", data, "--tokens", str(typo_tokens), "--mix", "synth_chat=1",
                            "--source", "synth_chat", "--n-parts", "1", "--part", "0",
                            "--local-text", synth_txt]
        prepare_job.remote(sc_args)

        for c in wc_calls:
            c.get()
        print(f"[chat-data] done: {data}/shards/{{wildchat,synth_chat}}.p*.bin")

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
