"""Pins the Kev scoring rules. pathway-re-synth's tests/test_kev_protocol.py checks its
copy of these functions against the same cases and numbers."""

import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "relation_extraction"))
import kev_protocol as kp  # noqa: E402

GOLD = ["upregulation", "none", "association", "none", "downregulation", "no_association_stated"]
PRED = ["upregulation", "association", "association", "none", None, "none"]
STRATA = ["same_sentence", "same_sentence", "doc_level", "doc_level", "doc_level", "same_sentence"]


def test_label_metrics():
    m = kp.label_metrics(GOLD, PRED)
    assert m["n"] == 6
    assert m["n_unpredicted"] == 1
    assert m["accuracy"] == pytest.approx(3 / 6)
    assert m["f1"]["none"] == pytest.approx(2 * 1 / (2 * 1 + 1 + 1))
    assert m["f1"]["association"] == pytest.approx(2 / 3)
    assert m["macro_f1_4"] == pytest.approx((1 + 0 + 2 / 3 + 0.5) / 4)
    assert m["macro_f1_present"] == pytest.approx((1 + 0 + 2 / 3 + 0 + 0.5) / 5)


def test_dev_score_weighs_strata_equally():
    # same_sentence 1/3 right, doc_level 2/3 right
    assert kp.dev_score(GOLD, PRED, STRATA) == pytest.approx((1 / 3 + 2 / 3) / 2)


def test_dev_score_single_stratum():
    assert kp.dev_score(["none"], ["none"], ["doc_level"]) == 1.0


def test_stratified_report_slices():
    r = kp.stratified_report(GOLD, PRED, STRATA)
    assert r["all"]["n"] == 6
    assert r["same_sentence"]["n"] == 3
    assert r["doc_level"]["accuracy"] == pytest.approx(2 / 3)


def test_empty_slice():
    assert kp.label_metrics([], []) == {"n": 0}
