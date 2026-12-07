#!/bin/bash
# The four BERT relation architectures, trained on the pairs Kev-4B trains on
# (relation_silver_v1_2026-11-17, Kev arms A and B, slurm/kev_altay_silver_v1.slurm)
# and scored on gt_100 the way Kev is, on UHEM Altay (one A100 80GB of a100q).
#
# One job is one cell (ARCH, VARIANT, MODEL, ARM, SEED).
#   ARCH     label_only    relation_extraction/train_relation.py ([CLS], plain-text markers)
#            joint_token   relation_extraction/train_relation_evidence.py ([CLS] label head
#                          + per-token evidence head, one loss)
#            first_marker  pathway-re-synth train/train.py --head first_marker
#            context_pool  pathway-re-synth train/train.py --head context_pool
#                          (3 and 4: sentence evidence head trained after the classifier,
#                          on frozen features)
#   VARIANT  joint_token only: joint (lambda 1), lam0 (label loss alone, --lam 0),
#            c2 (evidence loss alone, --label-weight 0; scored on evidence only)
#   MODEL    biomedbert-base | bioelectra-base | biolinkbert-base | bio-modernbert-base
#            (encoders.py keys; pathway-re-synth gets the same HF id)
#   ARM      A | B, as in build_kev_data.py --snapshot
#   SEED     0 | 1 | 2
#
# Same for every cell: max 20 epochs, early stopping after 3 epochs without a better
# dev score, 512 tokens, effective batch 16, bf16, the learning rate each encoder
# scored best with on the NER grid (LR below). Dev is the Kev dev file (305
# same_sentence + 109 doc_level pairs); the silver test pmids stay closed.
#
# Selection rule, fixed before the first job of this grid:
#   1. Only dev is used; gt_100 is never used to choose.
#   2. The epoch of a run is the one with the best Kev dev score: (accuracy on the
#      same_sentence dev pairs + accuracy on the doc_level dev pairs) / 2. For c2,
#      which trains no label, the best dev evidence token F1.
#   3. Arm, per architecture, from biomedbert-base (joint for joint_token): the
#      dev score averaged over seeds 0, 1, 2. B is chosen only if it beats A by at
#      least 1.0 point; otherwise A.
#   4. The other three encoders, and the lam0 and c2 variants with all four
#      encoders, run on the chosen arm of their architecture only.
#   5. Reported for every run, not used for the choice: gt_100 accuracy,
#      macro_f1_4 and macro_f1_present on all / same_sentence / doc_level pairs;
#      sentence-level evidence P/R/F1 (joint_token, first_marker, context_pool;
#      c2 ungated), and token-level evidence F1 for joint_token.
#   Grid: 24 cells for step 3, 36 for the other encoders, 24 for the variants: 84.
#   relation_extraction/aggregate_bert_compare.py derives every table from the
#   run folders.
#
# Label-loss weighting experiment (WEIGHTING, fixed before its first job):
#   The label loss weighs every training pair the same; the dev score weighs the
#   two strata the same and macro_f1_4 every label the same. In arm B 23% of the
#   training pairs are doc_level. WEIGHTING scales each pair's label loss
#   (kev_protocol.label_weights, weights from the training set, mean 1):
#     none     S0, the grid's loss
#     stratum  S1, N / (2 N_stratum)
#     class    S2, sqrt(N / (5 N_label))
#     both     S3, the product
#   Only the label loss changes; evidence losses are untouched. Cells:
#   biomedbert-base, arm B, VARIANT joint, the four architectures, seeds 0 1 2,
#   the four modes: 48 runs, written to RUNS=$KEV_WORK/runs/loss_weighting from
#   its own clones, so the grid above is not mixed with it.
#   Rule: a mode beats S0 for an architecture only if its dev score, averaged over
#   the seeds, is at least 1.0 point higher; gt_100 is reported, never used to
#   choose. Whether a winning mode goes to the other encoders is a later decision.
#
# Before the first job, on the Altay login node (it has network):
#   - this repository cloned at the commit to run, with a clean tree;
#   - pathway-re-synth at $PRS_COMMIT in $PRS_DIR, with a clean tree (it has no
#     remote: copy it as a git bundle);
#   - $BERT_VENV: Python 3.10+ with torch, transformers>=5.10, spacy, pydantic,
#     rich, scikit-learn and numpy; both repositories run in it;
#   - $KEV_WORK/hf holding the four encoders (HF ids in encoders.py);
#   - the snapshot in $KEV_WORK/data-products/, as for the Kev grid.
#
#   cd <repo> && export KEV_WORK=<work dir on Altay>
#   sbatch --time=00:30:00 --export=ALL,ARCH=context_pool,MODEL=bio-modernbert-base,ARM=B,SEED=0,SMOKE=1 slurm/bert_compare_altay.slurm
#   for s in 0 1 2; do for a in A B; do for arch in label_only joint_token first_marker context_pool; do
#       sbatch --export=ALL,ARCH=$arch,MODEL=biomedbert-base,ARM=$a,SEED=$s slurm/bert_compare_altay.slurm
#   done; done; done

#SBATCH --account=mvmatk
#SBATCH --partition=a100q
#SBATCH --job-name=bert-re-cmp
#SBATCH --output=logs/bert-compare-%j.out
#SBATCH --error=logs/bert-compare-%j.err
#SBATCH --nodes=1
#SBATCH --ntasks=8
#SBATCH --gres=gpu:1
#SBATCH --time=04:00:00

set -euo pipefail

: "${KEV_WORK:?export KEV_WORK, the Altay directory holding hf/, data-products/ and runs/}"
: "${ARCH:?set ARCH}"
: "${MODEL:?set MODEL}"
: "${ARM:?set ARM to A or B}"
: "${SEED:?set SEED}"
VARIANT=${VARIANT:-joint}
WEIGHTING=${WEIGHTING:-none}
SMOKE=${SMOKE:-0}
RUNS=${RUNS:-$KEV_WORK/runs/bert_compare}

REPO=${SLURM_SUBMIT_DIR:-$PWD}
PRS_DIR=${PRS_DIR:-$KEV_WORK/pathway-re-synth}
PRS_COMMIT=${PRS_COMMIT:?set PRS_COMMIT, the pathway-re-synth commit to run}
BERT_VENV=${BERT_VENV:-$KEV_WORK/bert-venv}
SNAPSHOT=${SNAPSHOT:-$KEV_WORK/data-products/relation_silver_v1_2026-11-17}
SPLIT=data/processed/relation/kev_silver_v1/split_pmids.json
GT100_REL=data/processed/gt_100/gt_100_disease_pathway_bent-pubmedbert-ner-disease_relation_fable_v4d_single.jsonl
GT100_CAND=data/processed/gt_100/candidates_v4.jsonl
EPOCHS=20
PATIENCE=3

case "$MODEL" in
    biomedbert-base|bioelectra-base|biolinkbert-base) LR=3e-5 ;;
    bio-modernbert-base) LR=8e-5 ;;
    *) echo "FATAL: unknown MODEL $MODEL" >&2; exit 1 ;;
esac
case "$ARCH/$VARIANT" in
    label_only/joint|joint_token/joint|joint_token/lam0|joint_token/c2|first_marker/joint|context_pool/joint) ;;
    *) echo "FATAL: unknown ARCH/VARIANT $ARCH/$VARIANT" >&2; exit 1 ;;
esac
case "$WEIGHTING" in
    none|stratum|class|both) ;;
    *) echo "FATAL: unknown WEIGHTING $WEIGHTING" >&2; exit 1 ;;
esac

cd "$REPO"
mkdir -p logs

if [ -n "$(git status --porcelain relation_extraction slurm encoders.py "$SPLIT" data/processed/gt_100)" ]; then
    echo "FATAL: experiment files are dirty — commit before recording runs" >&2
    exit 1
fi
if [ -n "$(git -C "$PRS_DIR" status --porcelain --untracked-files=no)" ] \
        || [ "$(git -C "$PRS_DIR" rev-parse HEAD)" != "$PRS_COMMIT" ]; then
    echo "FATAL: $PRS_DIR is not a clean checkout of $PRS_COMMIT" >&2
    exit 1
fi

(cd "$SNAPSHOT" && sha256sum -c --quiet SHA256SUMS)

export HF_HOME=$KEV_WORK/hf
export HF_HUB_OFFLINE=1
export TMPDIR=${TMPDIR:-/tmp}/bert-compare-$SLURM_JOB_ID
mkdir -p "$TMPDIR"
PY=$BERT_VENV/bin/python
DATA=$TMPDIR/data

NAME=${ARCH}
if [ "$ARCH" = joint_token ]; then NAME=${ARCH}_${VARIANT}; fi
if [ "$WEIGHTING" != none ]; then NAME=${NAME}_w${WEIGHTING}; fi
SUFFIX=""
LIMIT=()
if [ "$SMOKE" != 0 ]; then SUFFIX="_smoke"; EPOCHS=1; LIMIT=(--limit 32); fi
OUT=$RUNS/${NAME}_${MODEL}_arm${ARM}_s${SEED}${SUFFIX}_${SLURM_JOB_ID}
mkdir -p "$OUT"

NER_SHA=$(git rev-parse HEAD)
nvidia-smi
echo "ARCH=$ARCH VARIANT=$VARIANT WEIGHTING=$WEIGHTING MODEL=$MODEL ARM=$ARM SEED=$SEED LR=$LR SMOKE=$SMOKE OUT=$OUT"
echo "NER-pipeline $NER_SHA  pathway-re-synth $PRS_COMMIT"

"$PY" relation_extraction/build_bert_compare_data.py --snapshot "$SNAPSHOT" --arm "$ARM" --outdir "$DATA"
sha256sum "$SPLIT" "$DATA"/*.jsonl "$GT100_REL" "$GT100_CAND"

"$PY" - "$OUT/run_info.json" <<EOF
import json, sys
json.dump({"arch": "$ARCH", "variant": "$VARIANT", "weighting": "$WEIGHTING", "model": "$MODEL", "arm": "$ARM",
           "seed": $SEED, "lr": $LR, "epochs": $EPOCHS, "patience": $PATIENCE,
           "smoke": $SMOKE != 0, "ner_pipeline_sha": "$NER_SHA",
           "pathway_re_synth_sha": "$PRS_COMMIT", "snapshot": "$(basename "$SNAPSHOT")",
           "slurm_job_id": "$SLURM_JOB_ID"}, open(sys.argv[1], "w"), indent=2)
EOF

COMMON=(--model "$MODEL" --seed "$SEED" --lr "$LR" --epochs "$EPOCHS" --patience "$PATIENCE"
        --batch-size 16 --label-weighting "$WEIGHTING"
        --train "$DATA/train_relations.jsonl" --train-candidates "$DATA/train_candidates.jsonl"
        --dev "$DATA/dev_relations.jsonl" --dev-candidates "$DATA/dev_candidates.jsonl"
        --test "$GT100_REL" --test-candidates "$GT100_CAND"
        --outdir "$(dirname "$OUT")" --run-name "$(basename "$OUT")" --save-model "${LIMIT[@]}")

case "$ARCH" in
    label_only)
        "$PY" relation_extraction/train_relation.py "${COMMON[@]}" --grad-accum 1 \
            --select-metric kev_dev_score
        ;;
    joint_token)
        case "$VARIANT" in
            joint) V=(--lam 1 --label-weight 1 --select-metric kev_dev_score) ;;
            lam0)  V=(--lam 0 --label-weight 1 --select-metric kev_dev_score) ;;
            c2)    V=(--lam 1 --label-weight 0 --select-metric evidence_token_f1) ;;
        esac
        "$PY" relation_extraction/train_relation_evidence.py "${COMMON[@]}" "${V[@]}"
        ;;
    first_marker|context_pool)
        HF_ID=$("$PY" -c "import encoders; print(encoders.resolve('$MODEL').hf_id)")
        for s in train dev; do
            (cd "$PRS_DIR" && "$PY" -m upstream.import_pairs \
                --relations "$DATA/${s}_relations.jsonl" --candidates "$DATA/${s}_candidates.jsonl" \
                --out "$DATA/${s}_records.jsonl")
        done
        (cd "$PRS_DIR" && "$PY" -m upstream.import_pairs \
            --relations "$REPO/$GT100_REL" --candidates "$REPO/$GT100_CAND" --out "$DATA/gt_100_records.jsonl")
        (cd "$PRS_DIR" && "$PY" -m train.train --mode silver_only --head "$ARCH" --model "$HF_ID" \
            --seed "$SEED" --lr "$LR" --epochs "$EPOCHS" --patience "$PATIENCE" --precision bf16 \
            --label-weighting "$WEIGHTING" \
            --select-metric kev --train-file "$DATA/train_records.jsonl" --dev-file "$DATA/dev_records.jsonl" \
            --test-file "$DATA/gt_100_records.jsonl" --split-manifest "$REPO/$SPLIT" \
            --out-dir "$OUT" --tag prs "${LIMIT[@]}")
        ;;
esac

# Trainer checkpoints hold the optimizer state too; the saved model is enough.
rm -rf "$OUT/checkpoints"
du -sh "$OUT"
