#!/bin/bash
# Score the 18 Kev-4B runs of the relation_silver_v1 sweep on its silver test slice
# (UHEM Altay, one A100 of a100q). No training: one job loads each checkpoint in
# turn and writes test_predictions.json into its run directory.
#
# The test slice is opened once, after the selection was final (B at 3 epochs, by
# the dev rule in slurm/kev_altay_silver_v1.slurm). It is reported for every cell
# and is not used to choose. Test = the silver_2k test pmids of
# data/processed/relation/kev_silver_v1/split_pmids.json, both strata: 868 pairs,
# 629 same_sentence (Opus 4.8 labels) + 239 doc_level (Opus 5.5 labels), 211
# abstracts. Built by build_kev_data.py --snapshot ... --test.
#
# RUN_JOBS lists the slurm job ids of the 18 successful training jobs; their run
# directories are $KEV_WORK/runs/kev-4b_sv1*_<job>. Failed attempts are not in it.
#
#   cd <repo> && export KEV_WORK=<work dir on Altay>
#   sbatch slurm/kev_altay_silver_v1_test.slurm

#SBATCH --account=mvmatk
#SBATCH --partition=a100q
#SBATCH --job-name=kev-4b-sv1-test
#SBATCH --output=logs/kev-altay-%j.out
#SBATCH --error=logs/kev-altay-%j.err
#SBATCH --nodes=1
#SBATCH --ntasks=8
#SBATCH --gres=gpu:1
#SBATCH --time=04:00:00

set -euo pipefail

: "${KEV_WORK:?export KEV_WORK, the Altay directory holding kev/, hf/, data-products/ and runs/}"
RUN_JOBS=${RUN_JOBS:-"564763 564764 564765 564766 564767 564768 564769 564770 564771 564772 564773 564774 578507 578935 578936 582921 582922 582923"}

REPO=${SLURM_SUBMIT_DIR:-$PWD}
KEV_COMMIT=2074cc44256200bb37540103fa4572901faa10f3
SNAPSHOT=${SNAPSHOT:-$KEV_WORK/data-products/relation_silver_v1_2026-11-17}
SPLIT_DIR=data/processed/relation/kev_silver_v1

cd "$REPO"
mkdir -p logs

if [ -n "$(git status --porcelain relation_extraction slurm "$SPLIT_DIR")" ]; then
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
KEV_DIR=$KEV_WORK/kev/$KEV_COMMIT
DATA=$TMPDIR/data
PY=$KEV_DIR/.venv/bin/python

git rev-parse HEAD
nvidia-smi

"$PY" relation_extraction/decision_models/build_kev_data.py --snapshot "$SNAPSHOT" --test --outdir "$DATA"
sha256sum "$DATA/test.jsonl"

runs=()
for job in $RUN_JOBS; do
    matches=("$KEV_WORK"/runs/kev-4b_sv1*_"$job")
    if [ "${#matches[@]}" != 1 ] || [ ! -s "${matches[0]}/adapter_model.safetensors" ]; then
        echo "FATAL: no single finished run directory for job $job: ${matches[*]}" >&2
        exit 1
    fi
    runs+=("${matches[0]}")
done

cd "$KEV_DIR"
for run in "${runs[@]}"; do
    if [ -e "$run/test_predictions.json" ]; then
        echo "FATAL: $run/test_predictions.json exists; the test slice is scored once" >&2
        exit 1
    fi
done
for run in "${runs[@]}"; do
    echo "=== RUN $(basename "$run")"
    "$PY" "$REPO/relation_extraction/decision_models/eval_kev.py" \
        --run "$run" --data "$DATA/test.jsonl" --out "$run/test_predictions.json" --dtype bf16
done
echo "=== DONE ${#runs[@]} runs"
