#!/bin/bash
# Learning-rate sweep for Kev-4B on arm B of the relation_silver_v1_2026-11-17
# snapshot (UHEM Altay, one A100 80GB of a100q). Each job trains one (LR, EPOCHS,
# SEED) cell, then scores dev, gt_100 and the silver test slice.
#
# Grid: arm B, LR {1e-5, 5e-5} x epochs {1, 3} x seeds {0, 1, 2} = 12 jobs.
# LR 2e-5 is the existing relation_silver_v1 sweep (slurm/kev_altay_silver_v1.slurm,
# commit ebd5f47), whose selected cell is B at 3 epochs, dev score 0.873. Every
# other setting is the same as there: train_kev.sh defaults, batch 1 x accum 8,
# OneCycleLR with 10% warm-up, LoRA r16, bf16.
#
# Selection rule, fixed before the first job of this grid:
#   1. Only dev is used. gt_100 and the silver test are never used to choose.
#   2. Score of a cell: (accuracy on the 305 same_sentence dev pairs + accuracy on
#      the 109 doc_level dev pairs) / 2, averaged over seeds 0, 1, 2 (as in the
#      relation_silver_v1 sweep).
#   3. Within one LR: take the epoch count with the highest score; if a smaller
#      epoch count is within 1.0 point of it, take the smaller one.
#   4. A new LR replaces the current model (B, 3 epochs, LR 2e-5) only if its
#      selected cell beats 0.873 by at least 1.0 point. If both new LRs do, the
#      higher score wins.
#   5. Reported for every cell, not used for the choice: dev per stratum, gt_100
#      and silver test accuracy on all / doc_level / same_sentence pairs, and
#      macro-F1.
# The silver test slice was opened on 2026-12-07 (job 584105) and its results for
# LR 2e-5 are known, so it is no longer an untouched hold-out for this grid.
#
# Time: B took 2 h 38 for 1 epoch and 7 h 46 for 3 epochs at LR 2e-5; the LR does
# not change the step time. Pass --time=11:00:00 for 3 epochs.
#
#   cd <repo> && export KEV_WORK=<work dir on Altay> && export KEV_DEVICE_PROBE_TIMEOUT=300
#   for s in 0 1 2; do for lr in 1e-5 5e-5; do
#       sbatch --export=ALL,LR=$lr,EPOCHS=1,SEED=$s slurm/kev_altay_silver_v1_lr.slurm
#       sbatch --time=11:00:00 --export=ALL,LR=$lr,EPOCHS=3,SEED=$s slurm/kev_altay_silver_v1_lr.slurm
#   done; done

#SBATCH --account=mvmatk
#SBATCH --partition=a100q
#SBATCH --job-name=kev-4b-sv1-lr
#SBATCH --output=logs/kev-altay-%j.out
#SBATCH --error=logs/kev-altay-%j.err
#SBATCH --nodes=1
#SBATCH --ntasks=8
#SBATCH --gres=gpu:1
#SBATCH --time=04:00:00

set -euo pipefail

: "${KEV_WORK:?export KEV_WORK, the Altay directory holding kev/, hf/, data-products/ and runs/}"
: "${LR:?set LR}"
: "${EPOCHS:?set EPOCHS}"
: "${SEED:?set SEED}"
ARM=B
MAX_STEPS=${MAX_STEPS:-0}

REPO=${SLURM_SUBMIT_DIR:-$PWD}
KEV_COMMIT=2074cc44256200bb37540103fa4572901faa10f3
SNAPSHOT=${SNAPSHOT:-$KEV_WORK/data-products/relation_silver_v1_2026-11-17}
SPLIT_DIR=data/processed/relation/kev_silver_v1

cd "$REPO"
mkdir -p logs

if [ -n "$(git status --porcelain relation_extraction slurm "$SPLIT_DIR" data/processed/gt_100)" ]; then
    echo "FATAL: experiment files are dirty — commit before recording runs" >&2
    exit 1
fi

(cd "$SNAPSHOT" && sha256sum -c --quiet SHA256SUMS)
sha256sum "$SNAPSHOT/SHA256SUMS" "$SPLIT_DIR/split_pmids.json"

export HF_HOME=$KEV_WORK/hf
export HF_HUB_OFFLINE=1
export KEV_DEVICE_PROBE_TIMEOUT=${KEV_DEVICE_PROBE_TIMEOUT:-300}
export TMPDIR=${TMPDIR:-/tmp}/kev-$SLURM_JOB_ID
mkdir -p "$TMPDIR"

export KEV_DIR=$KEV_WORK/kev/$KEV_COMMIT
export DATA=$TMPDIR/data
export BASE=Qwen/Qwen3.5-4B-Base
export BASE_REVISION=1001bb4d826a52d1f399e183466143f4da7b741b
export INIT=jaredpalmer/kev-4b@6cfce5c2fa4b4bd64026336ab649c5ca78857d52
export WEIGHTS_DTYPE=bf16
export EVAL_DTYPE=bf16
export LR EPOCHS SEED MAX_STEPS
export BASELINE=0
export SKIP_SYNC=1
SUFFIX=""
if [ "$MAX_STEPS" != 0 ]; then SUFFIX="_smoke"; fi
export OUT=$KEV_WORK/runs/kev-4b_sv1${ARM}_lr${LR}_e${EPOCHS}_s${SEED}${SUFFIX}_${SLURM_JOB_ID}

git rev-parse HEAD
nvidia-smi
echo "ARM=$ARM LR=$LR EPOCHS=$EPOCHS SEED=$SEED MAX_STEPS=$MAX_STEPS SNAPSHOT=$SNAPSHOT OUT=$OUT"

# The system python3 of RHEL 8 can be 3.6; the builder needs 3.7+, so Kev's venv runs it.
PY=$KEV_DIR/.venv/bin/python
"$PY" relation_extraction/decision_models/build_kev_data.py --snapshot "$SNAPSHOT" --arm "$ARM" --outdir "$DATA"
"$PY" relation_extraction/decision_models/build_kev_data.py --gt100 --outdir "$DATA"
"$PY" relation_extraction/decision_models/build_kev_data.py --snapshot "$SNAPSHOT" --test --outdir "$DATA"
sha256sum "$DATA/train.jsonl" "$DATA/dev.jsonl" "$DATA/gt_100.jsonl" "$DATA/test.jsonl"

relation_extraction/decision_models/train_kev.sh

cd "$KEV_DIR"
echo "=== EVAL gt_100"
"$PY" "$REPO/relation_extraction/decision_models/eval_kev.py" \
    --run "$OUT" --data "$DATA/gt_100.jsonl" --out "$OUT/gt_100_predictions.json" --dtype "$EVAL_DTYPE"
echo "=== EVAL test"
"$PY" "$REPO/relation_extraction/decision_models/eval_kev.py" \
    --run "$OUT" --data "$DATA/test.jsonl" --out "$OUT/test_predictions.json" --dtype "$EVAL_DTYPE"
