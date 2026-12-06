#!/usr/bin/env python3
"""Write the train and dev pairs of one Kev arm in the format the BERT relation scripts read.

The BERT architectures train on exactly the pairs Kev trains on: the
relation_silver_v1 snapshot, split by data/processed/relation/kev_silver_v1/
split_pmids.json, arm A or B (see decision_models/build_kev_data.py, whose arm
definitions and checksum checks are reused here). Only the format differs: Kev
reads prompts, train_relation.py and train_relation_evidence.py read a relation
file joined by candidate_id to a candidate file holding the abstract and every
mention.

Writes into --outdir:
    train_relations.jsonl  train_candidates.jsonl
    dev_relations.jsonl    dev_candidates.jsonl
    manifest.json          counts, and the sha256 of every file read and written

Relation rows are copied unchanged, so each keeps its `stratum`; dev selection
needs it. The silver test pmids are not read. The test set is gt_100, read by the
training scripts from data/processed/gt_100 as before.

pathway-re-synth (architectures 3 and 4) converts these same files into its own
record format with upstream/import_pairs.py.

Usage:
    python relation_extraction/build_bert_compare_data.py \
        --snapshot /home/enes/artifacts/data-products/relation_silver_v1_2026-11-17 \
        --arm A --outdir data/processed/relation/bert_compare_v1/A
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "decision_models"))
import build_kev_data as kev  # noqa: E402


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write_jsonl(path: Path, rows) -> None:
    with open(path, "w") as fh:
        for row in rows:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")


def arm_pairs(snapshot: Path, arm: str) -> dict:
    """{split: (relation rows, candidates by id)} for train and dev of one arm."""
    split_doc = json.loads(kev.SNAPSHOT_SPLIT.read_text())
    if split_doc["snapshot"] != snapshot.name:
        raise SystemExit(f"{kev.SNAPSHOT_SPLIT} was frozen for {split_doc['snapshot']}, not {snapshot.name}")
    of_pmid = {pmid: name for name, pmids in split_doc["split_pmids"].items() for pmid in pmids}
    out = {"train": ([], {}), "dev": ([], {})}
    for part in kev.ARMS[arm]:
        labels, candidates = kev.snapshot_files(snapshot, part)
        for path in (labels, candidates):
            rel = str(path.relative_to(snapshot))
            if split_doc["snapshot_files_sha256"][rel] != sha256(path):
                raise SystemExit(f"{rel} changed since {kev.SNAPSHOT_SPLIT.name} was frozen")
        cands = {c["candidate_id"]: c for c in kev.read_jsonl(candidates)}
        for rec in kev.read_jsonl(labels):
            name = of_pmid.get(str(rec["pmid"]))
            if name is None:
                raise SystemExit(f"pmid {rec['pmid']} is in no split; refreeze {kev.SNAPSHOT_SPLIT.name}")
            if name not in out:
                continue
            cand = cands.get(rec["candidate_id"])
            if cand is None:
                raise SystemExit(f"{part}: candidate {rec['candidate_id']} not found")
            rows, by_id = out[name]
            if rec["candidate_id"] in by_id:
                raise SystemExit(f"candidate_id {rec['candidate_id']} appears twice")
            rows.append(rec)
            by_id[rec["candidate_id"]] = cand
    return out


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--snapshot", type=Path, required=True)
    ap.add_argument("--arm", choices=sorted(kev.ARMS), required=True)
    ap.add_argument("--outdir", type=Path, required=True)
    args = ap.parse_args()

    snapshot = args.snapshot.resolve()
    args.outdir.mkdir(parents=True, exist_ok=True)
    manifest = {
        "snapshot": snapshot.name,
        "arm": args.arm,
        "parts": kev.ARMS[args.arm],
        "split": str(kev.SNAPSHOT_SPLIT.relative_to(kev.ROOT)),
        "split_sha256": sha256(kev.SNAPSHOT_SPLIT),
        "splits": {},
    }
    for name, (rows, cands) in arm_pairs(snapshot, args.arm).items():
        rel_path = args.outdir / f"{name}_relations.jsonl"
        cand_path = args.outdir / f"{name}_candidates.jsonl"
        write_jsonl(rel_path, rows)
        write_jsonl(cand_path, (cands[r["candidate_id"]] for r in rows))
        counts = {
            stratum: dict(Counter(r["label"] for r in rows if r["stratum"] == stratum))
            for stratum in ("same_sentence", "doc_level")
        }
        manifest["splits"][name] = {
            "pairs": len(rows),
            "abstracts": len({str(r["pmid"]) for r in rows}),
            "labels_by_stratum": counts,
            "files_sha256": {rel_path.name: sha256(rel_path), cand_path.name: sha256(cand_path)},
        }
        print(args.arm, name, len(rows), "pairs",
              {s: sum(c.values()) for s, c in counts.items()})
    (args.outdir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")


if __name__ == "__main__":
    main()
