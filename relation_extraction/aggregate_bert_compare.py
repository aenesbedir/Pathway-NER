#!/usr/bin/env python3
"""Tables of the BERT relation comparison, derived from its run folders.

Every run of slurm/bert_compare_altay.slurm leaves run_info.json (the cell) and a
test_results.json: in the run folder for label_only and joint_token, in
silver_only_prs/ for first_marker and context_pool. Smoke runs are skipped.

Prints, per the selection rule in the slurm header:
  1. the arm choice per architecture: biomedbert-base (joint for joint_token), Kev
     dev score averaged over seeds, B only if it beats A by at least 1.0 point;
  2. every (architecture, encoder, arm) cell averaged over its seeds: dev score,
     gt_100 accuracy and macro_f1_4 on all / same_sentence / doc_level pairs, and
     sentence-level evidence F1 where the architecture has evidence.
A run whose best epoch is its last epoch is flagged: the epoch budget may have
been too small for it. When the folder holds label-weighting runs (WEIGHTING in
the slurm script), a third table compares the weightings per architecture by the
rule in the slurm header; weighted cells carry a `_w<mode>` suffix.

Usage:
    python relation_extraction/aggregate_bert_compare.py --runs <KEV_WORK>/runs/bert_compare
"""

from __future__ import annotations

import argparse
import json
import statistics
from collections import defaultdict
from pathlib import Path

ARM_MARGIN = 0.01  # 1.0 point of the dev score


def load_run(folder: Path) -> dict | None:
    info = json.loads((folder / "run_info.json").read_text())
    if info.get("smoke"):
        return None
    prs = info["arch"] in ("first_marker", "context_pool")
    path = folder / "silver_only_prs" / "test_results.json" if prs else folder / "test_results.json"
    if not path.exists():
        return {**info, "status": "unfinished", "folder": str(folder)}
    res = json.loads(path.read_text())
    test = res["test"]
    if prs:
        stage = res["silver"]
        dev = stage["kev_dev_score"]
        best, last = stage["best_epoch"], stage["epochs_run"]
    else:
        key = "eval_evidence_token_f1" if info["variant"] == "c2" else "eval_kev_dev_score"
        dev = res["val"][key]
        best, last = res["best_epoch"], res["epochs_run"]
    evidence_key = "evidence_sentence_ungated" if info["variant"] == "c2" else "evidence_sentence"
    return {
        **info,
        "status": "done",
        "folder": str(folder),
        "dev": dev,
        "best_epoch": best,
        "epochs_run": last,
        "at_ceiling": best is not None and last is not None and best >= info["epochs"],
        "test": test,
        "evidence_f1": test.get(evidence_key, {}).get("f1"),
    }


def name(run: dict) -> str:
    base = f"{run['arch']}_{run['variant']}" if run["arch"] == "joint_token" else run["arch"]
    weighting = run.get("weighting", "none")
    return base if weighting == "none" else f"{base}_w{weighting}"


def weighting_choice(runs: list[dict]) -> list[tuple]:
    """Per architecture: mean dev score of each label weighting (biomedbert-base, arm B,
    joint) and whether it beats none by the margin. Empty when no weighted run exists."""
    if not any(r.get("weighting", "none") != "none" for r in runs):
        return []
    rows = []
    for arch in ("label_only", "joint_token", "first_marker", "context_pool"):
        dev = {}
        for mode in ("none", "stratum", "class", "both"):
            v = [r["dev"] for r in runs if r["arch"] == arch and r["variant"] == "joint"
                 and r["model"] == "biomedbert-base" and r["arm"] == "B" and r.get("weighting", "none") == mode]
            dev[mode] = (statistics.mean(v), len(v)) if v else (None, 0)
        base = dev["none"][0]
        rows.append((arch, dev, {m: None if base is None or d is None else d - base >= ARM_MARGIN
                                 for m, (d, _) in dev.items() if m != "none"}))
    return rows


def mean_sd(values: list[float]) -> str:
    values = [v for v in values if v is not None]
    if not values:
        return "-"
    if len(values) == 1:
        return f"{values[0]:.3f}"
    return f"{statistics.mean(values):.3f}±{statistics.stdev(values):.3f}"


def arm_choice(runs: list[dict]) -> dict:
    """{architecture: (mean dev A, mean dev B, chosen arm)} from biomedbert-base, joint."""
    out = {}
    for arch in ("label_only", "joint_token", "first_marker", "context_pool"):
        scores = {}
        for arm in ("A", "B"):
            dev = [r["dev"] for r in runs if r["arch"] == arch and r["variant"] == "joint"
                   and r["model"] == "biomedbert-base" and r["arm"] == arm
                   and r.get("weighting", "none") == "none"]
            scores[arm] = (statistics.mean(dev), len(dev)) if dev else (None, 0)
        a, b = scores["A"][0], scores["B"][0]
        chosen = None if a is None or b is None else ("B" if b - a >= ARM_MARGIN else "A")
        out[arch] = (scores["A"], scores["B"], chosen)
    return out


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--runs", type=Path, required=True)
    args = ap.parse_args()

    loaded = [load_run(f) for f in sorted(args.runs.iterdir()) if (f / "run_info.json").exists()]
    runs = [r for r in loaded if r and r["status"] == "done"]
    unfinished = [r for r in loaded if r and r["status"] == "unfinished"]

    print("## Arm choice (biomedbert-base, Kev dev score, mean over seeds)\n")
    print("| architecture | A | n | B | n | chosen |")
    print("|---|---|---|---|---|---|")
    for arch, ((a, na), (b, nb), chosen) in arm_choice(runs).items():
        fmt = lambda v: "-" if v is None else f"{v:.4f}"  # noqa: E731
        print(f"| {arch} | {fmt(a)} | {na} | {fmt(b)} | {nb} | {chosen or 'pending'} |")

    table = weighting_choice(runs)
    if table:
        print("\n## Label weighting (biomedbert-base, arm B, Kev dev score, mean over seeds)\n")
        print("| architecture | none | stratum | class | both | beats none by 1.0 point |")
        print("|---|---|---|---|---|---|")
        for arch, dev, beats in table:
            cell = lambda m: "-" if dev[m][0] is None else f"{dev[m][0]:.4f} ({dev[m][1]})"  # noqa: E731
            winners = ", ".join(m for m, b in beats.items() if b) or (
                "pending" if any(b is None for b in beats.values()) else "none")
            print(f"| {arch} | {cell('none')} | {cell('stratum')} | {cell('class')} | {cell('both')} | {winners} |")

    cells = defaultdict(list)
    for r in runs:
        cells[(name(r), r["model"], r["arm"])].append(r)
    print("\n## Cells (mean±sd over seeds; gt_100 accuracy / macro_f1_4)\n")
    print("| architecture | encoder | arm | seeds | dev | acc all | acc same_sentence | acc doc_level "
          "| macroF1_4 all | evidence F1 | best epochs |")
    print("|---|---|---|---|---|---|---|---|---|---|---|")
    for (arch, model, arm), rs in sorted(cells.items()):
        acc = lambda part: mean_sd([r["test"][part].get("accuracy") for r in rs])  # noqa: E731
        epochs = ",".join(f"{r['best_epoch']:g}{'!' if r['at_ceiling'] else ''}" for r in rs
                          if r["best_epoch"] is not None)
        print(f"| {arch} | {model} | {arm} | {len(rs)} | {mean_sd([r['dev'] for r in rs])} "
              f"| {acc('all')} | {acc('same_sentence')} | {acc('doc_level')} "
              f"| {mean_sd([r['test']['all'].get('macro_f1_4') for r in rs])} "
              f"| {mean_sd([r['evidence_f1'] for r in rs])} | {epochs} |")
    print("\n`!` marks a run whose best epoch is its last allowed epoch. "
          "c2 rows: dev is evidence token F1, labels are untrained, evidence is ungated.")
    if unfinished:
        print(f"\n{len(unfinished)} unfinished runs:")
        for r in unfinished:
            print("  ", r["folder"])


if __name__ == "__main__":
    main()
