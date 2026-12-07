"""Scoring rules shared by the BERT relation architectures and the Kev comparison.

The Kev grid (slurm/kev_altay_silver_v1.slurm) fixed its selection rule before the
first job: a cell's dev score is the mean of its accuracy on the same_sentence and
the doc_level dev pairs, so both strata weigh the same although doc_level has fewer
pairs. The BERT architectures choose their epoch by the same number, and report
gt_100 the way eval_kev.py does: all / same_sentence / doc_level, accuracy and two
macro-F1 variants.

pathway-re-synth (architectures 3 and 4) keeps a copy of these functions in
train/kev_protocol.py; tests in both repositories pin the same numbers.

Evidence is scored at sentence level, micro P/R/F1 over (pair, sentence), the
definition of pathway-re-synth's train/metrics.py:evidence_f1. A pair predicted
`none` has empty evidence.
"""

from __future__ import annotations

import math
import re
from collections import Counter
from collections.abc import Sequence

STRATA = ("same_sentence", "doc_level")
LABELS = ("upregulation", "downregulation", "association", "no_association_stated", "none")


def label_metrics(gold: Sequence[str], pred: Sequence[str | None]) -> dict:
    """Accuracy and macro-F1 of one slice. A pred of None (pair the model never saw) is wrong.

    macro_f1_4 averages the four labels other than no_association_stated, the
    headline number of eval_kev.py; macro_f1_present averages every label the
    reference uses, as train_relation_evidence.py always did.
    """
    n = len(gold)
    if n == 0:
        return {"n": 0}
    f1 = {}
    for label in LABELS:
        tp = sum(g == label and p == label for g, p in zip(gold, pred))
        fp = sum(g != label and p == label for g, p in zip(gold, pred))
        fn = sum(g == label and p != label for g, p in zip(gold, pred))
        f1[label] = 2 * tp / (2 * tp + fp + fn) if tp else 0.0
    present = [f1[label] for label in LABELS if label in set(gold)]
    return {
        "n": n,
        "n_unpredicted": sum(p is None for p in pred),
        "accuracy": sum(g == p for g, p in zip(gold, pred)) / n,
        "macro_f1_4": sum(v for k, v in f1.items() if k != "no_association_stated") / 4,
        "macro_f1_present": sum(present) / len(present),
        "f1": f1,
    }


def stratified_report(gold: Sequence[str], pred: Sequence[str | None], strata: Sequence[str]) -> dict:
    """label_metrics on all pairs and on each stratum."""
    out = {"all": label_metrics(gold, pred)}
    for stratum in STRATA:
        idx = [i for i, s in enumerate(strata) if s == stratum]
        out[stratum] = label_metrics([gold[i] for i in idx], [pred[i] for i in idx])
    return out


def dev_score(gold: Sequence[str], pred: Sequence[str | None], strata: Sequence[str]) -> float:
    """Mean accuracy over the strata present: the Kev selection score."""
    accs = []
    for stratum in STRATA:
        idx = [i for i, s in enumerate(strata) if s == stratum]
        if idx:
            accs.append(sum(gold[i] == pred[i] for i in idx) / len(idx))
    return sum(accs) / len(accs)


WEIGHTINGS = ("none", "stratum", "class", "both")


def label_weights(labels: Sequence[str], strata: Sequence[str | None], mode: str) -> list[float]:
    """Per-example weights of the label loss, from the training set alone.

    The label loss weighs every training pair the same, while the Kev dev score
    weighs the two strata the same and macro-F1 weighs every label the same. The
    modes bring the loss closer to those metrics:

      none     1 for every pair: the plain mean cross-entropy.
      stratum  N / (S * N_stratum): each stratum contributes the same total weight.
      class    sqrt(N / (K * N_label)): square-root inverse label frequency, softer
               than the full inverse so a rare label does not dominate.
      both     the product of the two.

    S and K count the strata and labels present. Every mode but none is
    normalised to mean 1 over the training set, so the loss scale and hence the
    effective learning rate stay comparable to the unweighted run.
    """
    if mode not in WEIGHTINGS:
        raise ValueError(f"unknown label weighting {mode!r}")
    n = len(labels)
    weights = [1.0] * n
    if mode == "none" or n == 0:
        return weights
    if mode in ("stratum", "both"):
        if any(s is None for s in strata):
            raise ValueError("stratum weighting needs a stratum on every training pair")
        counts = Counter(strata)
        weights = [w * n / (len(counts) * counts[s]) for w, s in zip(weights, strata)]
    if mode in ("class", "both"):
        counts = Counter(labels)
        weights = [w * math.sqrt(n / (len(counts) * counts[y])) for w, y in zip(weights, labels)]
    mean = sum(weights) / n
    return [w / mean for w in weights]


def evidence_f1(gold: Sequence[Sequence[int]], pred: Sequence[Sequence[int]]) -> dict:
    """Micro P/R/F1 over (pair, sentence)."""
    tp = fp = fn = 0
    for g, p in zip(gold, pred):
        g, p = set(g), set(p)
        tp += len(g & p)
        fp += len(p - g)
        fn += len(g - p)
    precision = tp / (tp + fp) if tp + fp else 0.0
    recall = tp / (tp + fn) if tp + fn else 0.0
    f1 = 2 * precision * recall / (precision + recall) if precision + recall else 0.0
    return {"precision": precision, "recall": recall, "f1": f1}


def find_quote(text: str, quote: str) -> tuple[int, int] | None:
    """Span of a verbatim quote, with pathway-re-synth's whitespace-insensitive fallback."""
    at = text.find(quote)
    if at >= 0:
        return at, at + len(quote)
    tokens = quote.split()
    if not tokens:
        return None
    match = re.search(r"\s+".join(re.escape(t) for t in tokens), text)
    return (match.start(), match.end()) if match else None


def quote_sentences(text: str, sentence_spans: Sequence[tuple[int, int]], quotes: Sequence[str]) -> list[int]:
    """Indices of every sentence a located quote overlaps; unlocatable quotes add nothing."""
    out: set[int] = set()
    for quote in quotes:
        found = find_quote(text, quote)
        if found is None:
            continue
        a, b = found
        out.update(i for i, (s, e) in enumerate(sentence_spans) if s < b and a < e)
    return sorted(out)


_NLP = None


def sentence_spans(text: str) -> list[tuple[int, int]]:
    """spaCy blank English + sentencizer: the splitter of pathway-re-synth's text.py
    and of the upstream candidates, so sentence indices agree across repositories."""
    global _NLP
    if _NLP is None:
        import spacy

        _NLP = spacy.blank("en")
        _NLP.add_pipe("sentencizer")
    return [(s.start_char, s.end_char) for s in _NLP(text).sents]
