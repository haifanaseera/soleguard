# ============================================================
# SoleGuard - Tests for personalization.py
# ============================================================
# Run from the repo root:
#     python -m unittest ml_personalization/test_personalization.py -v
# (or just: python ml_personalization/test_personalization.py)
# Uses Python's built-in unittest, nothing to install.
# ============================================================

import json
import copy
import random
import sys
import tempfile
import unittest
from datetime import datetime, timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))

from personalization import (
    PersonalBaseline,
    RiskDetector,
    LiveScorer,
    process_reading,
    safety_check,
    missing_signals,
    aggregate_windows,
    summarize_window,
    score_recording,
    weight_category,
    weight_scale,
    safety_limits_for,
    REFERENCE_WEIGHT_KG,
    MIN_CALIBRATION_READINGS,
    SAFETY_LIMITS,
)


def make_reading(heel=40.0, midfoot=18.5, toe=30.0, temp=33.0,
                 motion="walking", user_id="NURSE-A"):
    return {
        "device_id": "INSOLE-001",
        "user_id": user_id,
        "timestamp": "2026-09-24T14:32:00",
        "pressure": {"heel": heel, "midfoot": midfoot, "toe": toe},
        "temperature_celsius": temp,
        "motion_state": motion,
        "battery_percent": 78,
    }


def normal_calibration(n=60, seed=42, user_id="NURSE-A", heel_shift=0.0):
    """n normal-looking readings with a bit of random variation."""
    rng = random.Random(seed)
    return [
        make_reading(
            heel=rng.uniform(35, 45) + heel_shift,
            midfoot=rng.uniform(15, 22),
            toe=rng.uniform(25, 35),
            temp=rng.uniform(32, 34),
            user_id=user_id,
        )
        for _ in range(n)
    ]


class TestCalibration(unittest.TestCase):
    def test_needs_minimum_readings(self):
        few = normal_calibration(n=MIN_CALIBRATION_READINGS - 1)
        with self.assertRaises(ValueError):
            PersonalBaseline.calibrate("NURSE-A", few)

    def test_learns_sensible_mean(self):
        base = PersonalBaseline.calibrate("NURSE-A", normal_calibration())
        self.assertAlmostEqual(base.stats["heel"]["mean"], 40, delta=2)
        self.assertAlmostEqual(base.stats["temperature"]["mean"], 33, delta=0.5)

    def test_outliers_in_calibration_are_trimmed(self):
        clean = normal_calibration()
        spiky = clean + [make_reading(heel=90, toe=80, temp=38, motion="standing")] * 3
        base = PersonalBaseline.calibrate("NURSE-A", spiky)
        self.assertLess(base.n_used, base.n_total)           # spikes dropped
        self.assertAlmostEqual(base.stats["heel"]["mean"], 40, delta=2)

    def test_save_and_load_roundtrip(self):
        base = PersonalBaseline.calibrate("NURSE-A", normal_calibration())
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "NURSE-A.json"
            base.save(path)
            loaded = PersonalBaseline.load(path)
        self.assertEqual(loaded.user_id, "NURSE-A")
        self.assertEqual(loaded.stats, base.stats)


class TestRiskLevels(unittest.TestCase):
    def setUp(self):
        self.base = PersonalBaseline.calibrate("NURSE-A", normal_calibration())
        self.detector = RiskDetector(self.base)

    def test_output_matches_data_contract(self):
        out = self.detector.evaluate(make_reading())
        self.assertEqual(set(out), {"user_id", "timestamp", "risk_level", "reason"})

    def test_normal_reading(self):
        out = self.detector.evaluate(make_reading())
        self.assertEqual(out["risk_level"], "normal")
        self.assertIsNone(out["reason"])

    def test_single_signal_spike_is_only_caution(self):
        # Only heel is far above baseline -> not corroborated -> caution
        out = self.detector.evaluate(make_reading(heel=60))
        self.assertEqual(out["risk_level"], "caution")
        self.assertIn("heel pressure", out["reason"])

    def test_two_signals_elevated_is_alert(self):
        out = self.detector.evaluate(make_reading(heel=60, temp=36))
        self.assertEqual(out["risk_level"], "alert")
        self.assertIn("foot temperature", out["reason"])

    def test_moderate_elevation_is_caution(self):
        # Just above 2 SD on heel only
        mean = self.base.stats["heel"]["mean"]
        std = self.base.stats["heel"]["std"]
        out = self.detector.evaluate(make_reading(heel=mean + 2.5 * std))
        self.assertEqual(out["risk_level"], "caution")

    def test_low_values_are_not_flagged(self):
        out = self.detector.evaluate(make_reading(heel=5, temp=30))
        self.assertEqual(out["risk_level"], "normal")


class TestProlongedStanding(unittest.TestCase):
    def setUp(self):
        self.base = PersonalBaseline.calibrate("NURSE-A", normal_calibration())

    def test_high_pressure_after_long_standing_is_alert(self):
        detector = RiskDetector(self.base)
        for _ in range(9):
            detector.evaluate(make_reading(motion="standing"))
        out = detector.evaluate(make_reading(heel=60, motion="standing"))  # 10th
        self.assertEqual(out["risk_level"], "alert")
        self.assertIn("standing", out["reason"])

    def test_same_pressure_without_long_standing_is_caution(self):
        detector = RiskDetector(self.base)
        out = detector.evaluate(make_reading(heel=60, motion="standing"))
        self.assertEqual(out["risk_level"], "caution")

    def test_standing_streak_resets_when_user_moves(self):
        detector = RiskDetector(self.base)
        for _ in range(9):
            detector.evaluate(make_reading(motion="standing"))
        detector.evaluate(make_reading(motion="walking"))   # resets streak
        out = detector.evaluate(make_reading(heel=60, motion="standing"))
        self.assertEqual(out["risk_level"], "caution")


class TestPersonalization(unittest.TestCase):
    def test_same_reading_different_verdict_per_user(self):
        base_a = PersonalBaseline.calibrate("NURSE-A", normal_calibration())
        base_b = PersonalBaseline.calibrate(
            "NURSE-B", normal_calibration(user_id="NURSE-B", heel_shift=25)
        )
        reading = make_reading(heel=65, temp=35.5)

        out_a = RiskDetector(base_a).evaluate(dict(reading, user_id="NURSE-A"))
        out_b = RiskDetector(base_b).evaluate(dict(reading, user_id="NURSE-B"))

        self.assertEqual(out_a["risk_level"], "alert")
        self.assertNotEqual(out_b["risk_level"], "alert")


class TestSafetyLimits(unittest.TestCase):
    def test_extreme_single_reading_is_always_an_alert(self):
        base = PersonalBaseline.calibrate("NURSE-A", normal_calibration())
        out = RiskDetector(base).evaluate(make_reading(heel=SAFETY_LIMITS["heel"] + 5))
        self.assertEqual(out["risk_level"], "alert")
        self.assertIn("safe limit", out["reason"])

    def test_baseline_learned_while_at_risk_still_alerts(self):
        # A nurse whose "normal" was learned at dangerously high values:
        # the personal baseline alone would call heel 90 normal.
        risky = normal_calibration(heel_shift=60)   # heel mean about 85
        base = PersonalBaseline.calibrate("NURSE-A", risky)
        out = RiskDetector(base).evaluate(make_reading(heel=98))
        self.assertEqual(out["risk_level"], "alert")

    def test_just_under_the_limit_is_not_a_safety_alert(self):
        base = PersonalBaseline.calibrate("NURSE-A", normal_calibration(heel_shift=25))
        out = RiskDetector(base).evaluate(make_reading(heel=SAFETY_LIMITS["heel"] - 1))
        self.assertNotIn("safe limit", out["reason"] or "")

    def test_safety_check_alone(self):
        self.assertEqual(safety_check(make_reading())["risk_level"], "normal")
        self.assertIsNone(safety_check(make_reading())["reason"])
        hot = safety_check(make_reading(temp=SAFETY_LIMITS["temperature"] + 0.5))
        self.assertEqual(hot["risk_level"], "alert")


class TestPlainWording(unittest.TestCase):
    def setUp(self):
        self.base = PersonalBaseline.calibrate("NURSE-A", normal_calibration())

    def detector(self):
        return RiskDetector(self.base, style="plain")

    def test_single_heel_wording(self):
        out = self.detector().evaluate(make_reading(heel=60))
        self.assertEqual(out["risk_level"], "caution")
        self.assertEqual(out["reason"], "Heel pressure is well above your usual.")

    def test_two_signals_wording_and_advice(self):
        out = self.detector().evaluate(make_reading(heel=60, temp=36))
        self.assertEqual(out["risk_level"], "alert")
        self.assertIn("Heel pressure and foot temperature are well above your usual.", out["reason"])
        self.assertIn("check your feet", out["reason"])

    def test_no_technical_jargon(self):
        out = self.detector().evaluate(make_reading(heel=60, temp=36))
        self.assertNotIn("SD", out["reason"])
        self.assertNotIn("baseline", out["reason"])

    def test_reason_only_names_the_zones_involved(self):
        # The app highlights a zone when its word appears in the reason.
        toe = self.detector().evaluate(make_reading(toe=48))["reason"].lower()
        self.assertIn("toe", toe)
        for other in ("heel", "midfoot", "temperature"):
            self.assertNotIn(other, toe)
        heel = self.detector().evaluate(make_reading(heel=60))["reason"].lower()
        for other in ("toe", "midfoot", "temperature"):
            self.assertNotIn(other, heel)

    def test_standing_note(self):
        d = self.detector()
        for _ in range(9):
            d.evaluate(make_reading(motion="standing"))
        out = d.evaluate(make_reading(heel=60, motion="standing"))
        self.assertIn("standing for about", out["reason"])

    def test_technical_style_unchanged(self):
        out = RiskDetector(self.base).evaluate(make_reading(heel=60))
        self.assertIn("SD above personal baseline", out["reason"])

    def test_levels_do_not_depend_on_style(self):
        for reading in (make_reading(), make_reading(heel=60), make_reading(heel=60, temp=36)):
            a = RiskDetector(self.base, style="technical").evaluate(reading)["risk_level"]
            b = RiskDetector(self.base, style="plain").evaluate(reading)["risk_level"]
            self.assertEqual(a, b)


class TestLiveScorer(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def scorer(self):
        return LiveScorer(baseline_dir=self.tmp.name, calibration_readings=60)

    def feed_calibration(self, scorer, user_id="NURSE-A", n=60):
        out = None
        for r in normal_calibration(n=n, user_id=user_id):
            out = scorer.process_reading(r)
        return out

    def test_learning_then_ready(self):
        sc = self.scorer()
        self.assertEqual(sc.status("NURSE-A")["state"], "learning")
        self.feed_calibration(sc, n=59)
        self.assertEqual(sc.status("NURSE-A"), {"state": "learning", "readings": 59, "needed": 60})
        self.feed_calibration(sc, n=1)
        self.assertEqual(sc.status("NURSE-A")["state"], "ready")
        self.assertTrue((Path(self.tmp.name) / "NURSE-A.json").exists())

    def test_learning_phase_reports_normal(self):
        out = self.feed_calibration(self.scorer(), n=30)
        self.assertEqual(out["risk_level"], "normal")
        self.assertIsNone(out["reason"])

    def test_dangerous_reading_alerts_even_while_learning(self):
        out = self.scorer().process_reading(make_reading(heel=100, user_id="NURSE-NEW"))
        self.assertEqual(out["risk_level"], "alert")

    def test_scores_after_calibration(self):
        sc = self.scorer()
        self.feed_calibration(sc)
        out = sc.process_reading(make_reading(heel=60, temp=36))
        self.assertEqual(out["risk_level"], "alert")
        self.assertEqual(set(out), {"user_id", "timestamp", "risk_level", "reason"})

    def test_baseline_survives_a_restart(self):
        first = self.scorer()
        self.feed_calibration(first)
        second = self.scorer()          # new object, same folder
        self.assertEqual(second.status("NURSE-A")["state"], "ready")
        out = second.process_reading(make_reading(heel=60, temp=36))
        self.assertEqual(out["risk_level"], "alert")

    def test_each_nurse_has_her_own_baseline(self):
        sc = self.scorer()
        self.feed_calibration(sc, user_id="NURSE-A")
        for r in normal_calibration(user_id="NURSE-B", heel_shift=25):
            sc.process_reading(r)
        reading = make_reading(heel=65, temp=35.5)
        a = sc.process_reading(dict(reading, user_id="NURSE-A"))
        b = sc.process_reading(dict(reading, user_id="NURSE-B"))
        self.assertEqual(a["risk_level"], "alert")
        self.assertNotEqual(b["risk_level"], "alert")

    def test_matches_batch_detector(self):
        readings = normal_calibration(n=60) + [make_reading(heel=60), make_reading(heel=60, temp=36),
                                               make_reading()]
        sc = self.scorer()
        live = [sc.process_reading(r) for r in readings][60:]
        base = PersonalBaseline.calibrate("NURSE-A", readings[:60])
        det = RiskDetector(base, style="plain")
        batch = [det.evaluate(r) for r in readings[60:]]
        self.assertEqual(live, batch)

    def test_reset_forgets_the_baseline(self):
        sc = self.scorer()
        self.feed_calibration(sc)
        sc.reset("NURSE-A")
        self.assertEqual(sc.status("NURSE-A")["state"], "learning")
        self.assertFalse((Path(self.tmp.name) / "NURSE-A.json").exists())

    def test_process_reading_function_with_own_scorer(self):
        sc = self.scorer()
        self.feed_calibration(sc)
        out = process_reading(make_reading(heel=60, temp=36), scorer=sc)
        self.assertEqual(out["risk_level"], "alert")



class TestMissingSensorValues(unittest.TestCase):
    """The firmware sends null for a signal when its sensor is unplugged."""

    def setUp(self):
        self.base = PersonalBaseline.calibrate("NURSE-A", normal_calibration())

    def test_missing_signals_helper(self):
        self.assertEqual(missing_signals(make_reading()), [])
        self.assertEqual(missing_signals(make_reading(temp=None)), ["temperature"])

    def test_normal_reading_with_null_temperature_is_normal(self):
        out = RiskDetector(self.base).evaluate(make_reading(temp=None))
        self.assertEqual(out["risk_level"], "normal")
        self.assertIsNone(out["reason"])

    def test_pressure_is_still_scored_without_temperature(self):
        out = RiskDetector(self.base, style="plain").evaluate(make_reading(heel=60, temp=None))
        self.assertEqual(out["risk_level"], "caution")      # one signal only
        self.assertEqual(out["reason"], "Heel pressure is well above your usual.")

    def test_two_pressure_zones_can_still_alert_without_temperature(self):
        out = RiskDetector(self.base).evaluate(make_reading(heel=60, toe=48, temp=None))
        self.assertEqual(out["risk_level"], "alert")

    def test_safety_limit_still_works_without_temperature(self):
        out = RiskDetector(self.base).evaluate(make_reading(heel=SAFETY_LIMITS["heel"] + 5, temp=None))
        self.assertEqual(out["risk_level"], "alert")

    def test_some_null_temperatures_during_calibration(self):
        readings = normal_calibration()
        for i in range(0, 60, 6):
            readings[i]["temperature_celsius"] = None
        base = PersonalBaseline.calibrate("NURSE-A", readings)
        self.assertIsNotNone(base.stats["temperature"])
        self.assertAlmostEqual(base.stats["temperature"]["mean"], 33, delta=0.5)

    def test_all_temperatures_null_during_calibration(self):
        readings = normal_calibration()
        for r in readings:
            r["temperature_celsius"] = None
        base = PersonalBaseline.calibrate("NURSE-A", readings)
        self.assertIsNone(base.stats["temperature"])
        self.assertIsNotNone(base.stats["heel"])
        # a later reading WITH a (below-limit) temperature is not scored on temperature
        out = RiskDetector(base).evaluate(make_reading(temp=36.0))
        self.assertEqual(out["risk_level"], "normal")
        # ...but the fixed safety limit still applies to it
        hot = RiskDetector(base).evaluate(make_reading(temp=SAFETY_LIMITS["temperature"] + 2))
        self.assertEqual(hot["risk_level"], "alert")

    def test_baseline_without_temperature_saves_and_loads(self):
        readings = normal_calibration()
        for r in readings:
            r["temperature_celsius"] = None
        base = PersonalBaseline.calibrate("NURSE-A", readings)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "NURSE-A.json"
            base.save(path)
            loaded = PersonalBaseline.load(path)
        self.assertIsNone(loaded.stats["temperature"])
        self.assertEqual(loaded.stats["heel"], base.stats["heel"])

    def test_live_scorer_handles_null_temperature(self):
        with tempfile.TemporaryDirectory() as tmp:
            sc = LiveScorer(baseline_dir=tmp, calibration_readings=60)
            for r in normal_calibration():
                sc.process_reading(dict(r, temperature_celsius=None))
            out = sc.process_reading(make_reading(heel=60, temp=None))
            self.assertEqual(out["risk_level"], "caution")


class TestMidfoot(unittest.TestCase):
    """Midfoot pressure is scored like heel and toe."""

    def setUp(self):
        self.base = PersonalBaseline.calibrate("NURSE-A", normal_calibration())

    def test_midfoot_alone_is_flagged_by_name(self):
        out = RiskDetector(self.base, style="plain").evaluate(make_reading(midfoot=28))
        self.assertEqual(out["risk_level"], "caution")
        self.assertEqual(out["reason"], "Midfoot pressure is well above your usual.")

    def test_midfoot_with_temperature_is_an_alert(self):
        out = RiskDetector(self.base, style="plain").evaluate(make_reading(midfoot=28, temp=36))
        self.assertEqual(out["risk_level"], "alert")
        self.assertIn("midfoot pressure", out["reason"].lower())

    def test_midfoot_reason_names_only_midfoot(self):
        reason = RiskDetector(self.base, style="plain").evaluate(make_reading(midfoot=28))["reason"].lower()
        for other in ("heel", "toe", "temperature"):
            self.assertNotIn(other, reason)



def stamped(readings, seconds_apart, start=datetime(2026, 10, 8, 7, 0, 0)):
    """Give readings real timestamps, seconds_apart seconds from each other."""
    out = []
    for i, r in enumerate(readings):
        out.append(dict(r, timestamp=(start + timedelta(seconds=i * seconds_apart)).isoformat()))
    return out


def one_hz_shift(normal_seconds=1800, raised_seconds=300, seed=3):
    """A 1-reading-per-second shift: normal, then heel/toe/temperature raised."""
    rng = random.Random(seed)
    readings = []
    for i in range(normal_seconds + raised_seconds):
        raised = i >= normal_seconds
        readings.append(make_reading(
            heel=rng.uniform(35, 45) + (14 if raised else 0),
            midfoot=rng.uniform(15, 22),
            toe=rng.uniform(25, 35) + (10 if raised else 0),
            temp=rng.uniform(32, 34) + (3 if raised else 0),
            motion="walking",
        ))
    return stamped(readings, 1)


class TestWindowing(unittest.TestCase):
    def test_one_summary_per_30_second_window(self):
        readings = stamped([make_reading() for _ in range(90)], 1)   # 90 s at 1 per second
        windows = aggregate_windows(readings, 30)
        self.assertEqual(len(windows), 3)
        self.assertTrue(all(w["readings_in_window"] == 30 for w in windows))

    def test_window_holds_the_mean(self):
        heels = list(range(30))                                   # 0..29, mean 14.5
        readings = stamped([make_reading(heel=h) for h in heels], 1)
        (window,) = aggregate_windows(readings, 30)
        self.assertAlmostEqual(window["pressure"]["heel"], 14.5)

    def test_window_timestamp_is_the_last_reading(self):
        readings = stamped([make_reading() for _ in range(30)], 1)
        (window,) = aggregate_windows(readings, 30)
        self.assertEqual(window["timestamp"], readings[-1]["timestamp"])

    def test_most_common_motion_state_wins_and_ties_go_to_the_latest(self):
        states = ["standing"] * 20 + ["walking"] * 10
        readings = stamped([make_reading(motion=m) for m in states], 1)
        self.assertEqual(summarize_window(readings)["motion_state"], "standing")
        tie = stamped([make_reading(motion=m) for m in ["standing"] * 5 + ["walking"] * 5], 1)
        self.assertEqual(summarize_window(tie)["motion_state"], "walking")

    def test_null_values_are_skipped_in_the_mean(self):
        temps = [None] * 10 + [34.0] * 20
        readings = stamped([make_reading(temp=t) for t in temps], 1)
        (window,) = aggregate_windows(readings, 30)
        self.assertAlmostEqual(window["temperature_celsius"], 34.0)

    def test_window_with_only_null_temperature_has_none(self):
        readings = stamped([make_reading(temp=None) for _ in range(30)], 1)
        (window,) = aggregate_windows(readings, 30)
        self.assertIsNone(window["temperature_celsius"])

    def test_readings_already_30_seconds_apart_are_unchanged(self):
        readings = stamped(normal_calibration(n=20), 30)
        windows = aggregate_windows(readings, 30)
        self.assertEqual(len(windows), 20)
        for r, w in zip(readings, windows):
            self.assertEqual(r["pressure"], w["pressure"])
            self.assertEqual(r["temperature_celsius"], w["temperature_celsius"])

    def test_missing_timestamp_is_a_clear_error(self):
        with self.assertRaises(ValueError):
            aggregate_windows([make_reading() | {"timestamp": None}], 30)


class TestWindowedScoring(unittest.TestCase):
    def test_one_hz_shift_raises_an_alert_soon_after_the_change(self):
        shift = one_hz_shift()
        with tempfile.TemporaryDirectory() as tmp:
            sc = LiveScorer(baseline_dir=tmp, window_seconds=30)
            alerts = [sc.process_reading(r) for r in shift]
            self.assertEqual(sc.status("NURSE-A")["state"], "ready")
        step = 1800
        before = alerts[1800 // 2:step]            # second half of the normal stretch
        self.assertTrue(all(a["risk_level"] != "alert" for a in before))
        first_alert = next(i for i, a in enumerate(alerts) if i >= step and a["risk_level"] == "alert")
        self.assertLess(first_alert - step, 70)    # within about one or two windows

    def test_alert_only_changes_when_a_window_completes(self):
        shift = one_hz_shift()
        with tempfile.TemporaryDirectory() as tmp:
            sc = LiveScorer(baseline_dir=tmp, window_seconds=30)
            levels = [sc.process_reading(r)["risk_level"] for r in shift]
        changes = sum(1 for a, b in zip(levels, levels[1:]) if a != b)
        windows = len(shift) // 30
        self.assertLessEqual(changes, windows)      # at most one change per window

    def test_alerts_carry_the_current_reading_timestamp(self):
        shift = one_hz_shift(normal_seconds=300, raised_seconds=0)
        with tempfile.TemporaryDirectory() as tmp:
            sc = LiveScorer(baseline_dir=tmp, window_seconds=30)
            for r in shift:
                self.assertEqual(sc.process_reading(r)["timestamp"], r["timestamp"])

    def test_flush_scores_the_last_window(self):
        shift = one_hz_shift(normal_seconds=1800, raised_seconds=20)
        with tempfile.TemporaryDirectory() as tmp:
            sc = LiveScorer(baseline_dir=tmp, window_seconds=30)
            for r in shift:
                sc.process_reading(r)
            last = sc.flush("NURSE-A")
        self.assertIsNotNone(last)
        self.assertIn(last["risk_level"], ("normal", "caution", "alert"))

    def test_score_recording_returns_one_alert_per_window(self):
        shift = one_hz_shift(normal_seconds=1800, raised_seconds=300)
        alerts = score_recording(shift, window_seconds=30)
        self.assertEqual(len(alerts), len(aggregate_windows(shift, 30)))
        self.assertTrue(any(a["risk_level"] == "alert" for a in alerts[60:]))
        self.assertTrue(all(a["risk_level"] == "normal" for a in alerts[:59]))

    def test_short_recording_can_use_fewer_learning_windows(self):
        shift = one_hz_shift(normal_seconds=600, raised_seconds=120)
        alerts = score_recording(shift, window_seconds=30, calibration_windows=10)
        self.assertTrue(any(a["risk_level"] == "alert" for a in alerts[10:]))

    def test_windowed_scoring_of_30_second_data_lags_one_reading(self):
        # A window is scored when the next one starts, so the alert for
        # reading k+1 is the alert unwindowed scoring gives reading k.
        data = stamped(normal_calibration(n=60) + [make_reading(heel=60, temp=36), make_reading(),
                                                   make_reading(heel=60, temp=36), make_reading()], 30)
        with tempfile.TemporaryDirectory() as t1, tempfile.TemporaryDirectory() as t2:
            plain = LiveScorer(baseline_dir=t1)
            windowed = LiveScorer(baseline_dir=t2, window_seconds=30)
            a = [plain.process_reading(r) for r in data]
            b = [windowed.process_reading(r) for r in data]
        key = lambda x: (x["risk_level"], x["reason"])
        self.assertEqual([key(x) for x in b[1:]], [key(x) for x in a[:-1]])

    def test_standing_rule_uses_the_sample_interval(self):
        base = PersonalBaseline.calibrate("NURSE-A", normal_calibration())
        det = RiskDetector(base, sample_seconds=10)       # 30 samples = 5 minutes
        for _ in range(29):
            det.evaluate(make_reading(motion="standing"))
        self.assertEqual(det.evaluate(make_reading(heel=60, motion="standing"))["risk_level"], "alert")
        det = RiskDetector(base, sample_seconds=10)
        for _ in range(28):
            det.evaluate(make_reading(motion="standing"))
        self.assertEqual(det.evaluate(make_reading(heel=60, motion="standing"))["risk_level"], "caution")



class TestBodyWeight(unittest.TestCase):
    def test_weight_categories(self):
        self.assertEqual(weight_category(55), "Light")
        self.assertEqual(weight_category(62), "Light")
        self.assertEqual(weight_category(63), "Medium")
        self.assertEqual(weight_category(71), "Medium")
        self.assertEqual(weight_category(72), "Heavy")
        self.assertEqual(weight_category(80), "Heavy")

    def test_pressure_limits_scale_with_weight_but_temperature_does_not(self):
        base = safety_limits_for(None)
        self.assertEqual(safety_limits_for(REFERENCE_WEIGHT_KG), base)
        heavy = safety_limits_for(80)
        self.assertAlmostEqual(heavy["heel"], base["heel"] * 80 / REFERENCE_WEIGHT_KG)
        self.assertAlmostEqual(heavy["toe"], base["toe"] * 80 / REFERENCE_WEIGHT_KG)
        self.assertEqual(heavy["temperature"], base["temperature"])
        self.assertAlmostEqual(weight_scale(None), 1.0)

    def test_same_pressure_is_an_alert_for_a_light_nurse_but_not_a_heavy_one(self):
        reading = make_reading(heel=75)
        light = safety_check(reading, weight_kg=55)        # heel limit about 62.9
        medium = safety_check(reading, weight_kg=70)       # heel limit 80
        heavy = safety_check(reading, weight_kg=80)        # heel limit about 91.4
        self.assertEqual(light["risk_level"], "alert")
        self.assertEqual(medium["risk_level"], "normal")
        self.assertEqual(heavy["risk_level"], "normal")

    def test_technical_reason_shows_the_scaled_limit(self):
        base = PersonalBaseline.calibrate("NURSE-A", normal_calibration(), weight_kg=55)
        out = RiskDetector(base).evaluate(make_reading(heel=75))
        self.assertEqual(out["risk_level"], "alert")
        self.assertIn("above safe limit 74.6", out["reason"])

    def test_weight_is_saved_with_the_baseline(self):
        base = PersonalBaseline.calibrate("NURSE-A", normal_calibration(), weight_kg=72)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "NURSE-A.json"
            base.save(path)
            self.assertEqual(PersonalBaseline.load(path).weight_kg, 72)

    def test_old_baseline_files_without_weight_still_load(self):
        base = PersonalBaseline.calibrate("NURSE-A", normal_calibration())
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "NURSE-A.json"
            base.save(path)
            data = json.loads(path.read_text())
            del data["weight_kg"]
            path.write_text(json.dumps(data))
            self.assertIsNone(PersonalBaseline.load(path).weight_kg)

    def test_weight_does_not_change_the_personal_scoring(self):
        a = PersonalBaseline.calibrate("NURSE-A", normal_calibration())
        b = PersonalBaseline.calibrate("NURSE-A", normal_calibration(), weight_kg=80)
        reading = make_reading(heel=60, temp=36)
        self.assertEqual(RiskDetector(a).evaluate(reading), RiskDetector(b).evaluate(reading))

    def test_live_scorer_uses_the_weight_even_while_learning(self):
        with tempfile.TemporaryDirectory() as tmp:
            sc = LiveScorer(baseline_dir=tmp, weights={"LIGHT": 55, "HEAVY": 80})
            light = sc.process_reading(make_reading(heel=75, user_id="LIGHT"))
            heavy = sc.process_reading(make_reading(heel=75, user_id="HEAVY"))
        self.assertEqual(light["risk_level"], "alert")
        self.assertEqual(heavy["risk_level"], "normal")

    def test_live_scorer_keeps_the_weight_after_learning_and_restart(self):
        with tempfile.TemporaryDirectory() as tmp:
            first = LiveScorer(baseline_dir=tmp, weights={"NURSE-A": 55})
            for r in normal_calibration():
                first.process_reading(r)
            second = LiveScorer(baseline_dir=tmp)                     # restart: weight comes from the file
            self.assertEqual(second.process_reading(make_reading(heel=75))["risk_level"], "alert")
            third = LiveScorer(baseline_dir=tmp, weights={"NURSE-A": 80})   # a newer weight wins
            self.assertNotEqual(third.process_reading(make_reading(heel=75))["risk_level"], "alert")

    def test_set_weight_changes_the_limits_of_a_ready_nurse(self):
        with tempfile.TemporaryDirectory() as tmp:
            sc = LiveScorer(baseline_dir=tmp, weights={"NURSE-A": 80})
            for r in normal_calibration(heel_shift=30):               # a nurse who normally reads high
                sc.process_reading(r)
            reading = make_reading(heel=85)
            self.assertNotEqual(sc.process_reading(reading)["risk_level"], "alert")
            sc.set_weight("NURSE-A", 55)
            self.assertEqual(sc.process_reading(reading)["risk_level"], "alert")

    def test_score_recording_accepts_a_weight(self):
        shift = one_hz_shift(normal_seconds=900, raised_seconds=0)
        for r in shift[600:660]:                       # two full windows of high heel pressure
            r["pressure"]["heel"] = 75
        has_limit_alert = lambda alerts: any("safe limit" in (a["reason"] or "") for a in alerts)
        self.assertTrue(has_limit_alert(score_recording(shift, calibration_windows=10, weight_kg=55)))
        self.assertFalse(has_limit_alert(score_recording(shift, calibration_windows=10, weight_kg=80)))



def scaled_pressure(readings, factor):
    """A copy of the readings with heel, midfoot and toe pressure multiplied by factor."""
    out = copy.deepcopy(readings)
    for r in out:
        for zone in ("heel", "midfoot", "toe"):
            r["pressure"][zone] *= factor
    return out


PATTERN = [make_reading(heel=60, temp=36), make_reading(heel=60), make_reading(toe=48),
           make_reading(midfoot=28), make_reading(heel=60, toe=48, midfoot=28), make_reading()]


def score_pattern(weight_kg, calibration_seed=5, factor=None):
    """Learn a baseline and score PATTERN for a nurse whose pressures scale with her weight."""
    k = factor if factor is not None else weight_kg / REFERENCE_WEIGHT_KG
    calibration = scaled_pressure(normal_calibration(seed=calibration_seed), k)
    base = PersonalBaseline.calibrate("NURSE-A", calibration, weight_kg=weight_kg)
    det = RiskDetector(base)
    return base, [det.evaluate(r) for r in scaled_pressure(PATTERN, k)]


class TestWeightNormalisation(unittest.TestCase):
    def test_same_pattern_scaled_by_weight_gives_the_same_alerts(self):
        # a light and a heavy nurse with the same pattern, each scaled by her weight
        light_base, light = score_pattern(55)
        heavy_base, heavy = score_pattern(80)
        self.assertEqual([a["risk_level"] for a in light], [a["risk_level"] for a in heavy])
        self.assertEqual([a["reason"] for a in light], [a["reason"] for a in heavy])
        self.assertTrue(any(a["risk_level"] == "alert" for a in light))     # the test is not trivial

    def test_baselines_live_in_weight_normalised_units(self):
        light_base, _ = score_pattern(55)
        heavy_base, _ = score_pattern(80)
        for zone in ("heel", "midfoot", "toe"):
            for stat in ("mean", "std"):
                self.assertAlmostEqual(light_base.stats[zone][stat], heavy_base.stats[zone][stat], places=6)

    def test_multiplying_all_pressures_and_the_weight_by_the_same_factor_changes_nothing(self):
        _, reference = score_pattern(60, factor=1.0)
        for factor in (0.5, 1.7, 3.0):
            with self.subTest(factor=factor):
                _, scaled = score_pattern(60 * factor, factor=factor)
                self.assertEqual(reference, scaled)

    def test_a_heavy_nurses_normal_readings_are_not_flagged(self):
        heavy_calibration = scaled_pressure(normal_calibration(seed=5), 80 / REFERENCE_WEIGHT_KG)
        base = PersonalBaseline.calibrate("NURSE-A", heavy_calibration, weight_kg=80)
        det = RiskDetector(base)
        later = scaled_pressure(normal_calibration(n=40, seed=6), 80 / REFERENCE_WEIGHT_KG)
        self.assertTrue(all(det.evaluate(r)["risk_level"] == "normal" for r in later))

    def test_without_a_weight_nothing_is_scaled(self):
        a = PersonalBaseline.calibrate("NURSE-A", normal_calibration())
        b = PersonalBaseline.calibrate("NURSE-A", normal_calibration(), weight_kg=REFERENCE_WEIGHT_KG)
        self.assertEqual(a.stats, b.stats)

    def test_set_weight_keeps_the_scores_and_changes_only_the_limits(self):
        base = PersonalBaseline.calibrate("NURSE-A", normal_calibration(), weight_kg=55)
        det_before = RiskDetector(base)
        reading = make_reading(heel=60, temp=36)
        before = det_before.evaluate(reading)
        base.set_weight(80)
        after = RiskDetector(base).evaluate(reading)
        self.assertEqual(base.weight_kg, 80)
        self.assertEqual(before["risk_level"], after["risk_level"])
        self.assertEqual(before["reason"], after["reason"])

    def test_the_reason_wording_for_the_app_is_unchanged(self):
        _, alerts = score_pattern(80)
        reason = next(a["reason"] for a in alerts if a["risk_level"] != "normal")
        self.assertRegex(reason, r"(heel|midfoot|toe) pressure \d+\.\d SD above personal baseline")


class TestPlantedPatternsStillMatch(unittest.TestCase):
    """The 10 simulated nurses (with weights from 55 to 80 kg) each show the pattern planted in them."""

    @classmethod
    def setUpClass(cls):
        data_dir = Path(__file__).parent.parent / "data"
        if not (data_dir / "generate_cohort_data.py").exists():
            raise unittest.SkipTest("data/generate_cohort_data.py not found")
        sys.path.insert(0, str(data_dir))
        import generate_cohort_data as g
        cls.nurses = g.NURSES
        cls.cohort = g.generate_cohort()

    def live_reasons(self, nurse):
        readings = self.cohort[nurse["id"]]
        base = PersonalBaseline.calibrate(nurse["id"], readings[:60], weight_kg=nurse["weight_kg"])
        det = RiskDetector(base)
        return [a["reason"] for a in (det.evaluate(r) for r in readings[60:]) if a["risk_level"] != "normal"]

    def test_every_weight_is_between_55_and_80_kg(self):
        self.assertEqual(len(self.nurses), 10)
        self.assertTrue(all(55 <= n["weight_kg"] <= 80 for n in self.nurses))
        self.assertGreater(len({n["weight_kg"] for n in self.nurses}), 5)

    def test_each_nurse_shows_her_planted_pattern(self):
        for nurse in self.nurses:
            with self.subTest(nurse=nurse["id"], pattern=nurse["category"]):
                reasons = self.live_reasons(nurse)
                text = " ".join(reasons)
                if nurse["category"] == "No signs":
                    self.assertEqual(reasons, [])
                elif nurse["category"] == "Pressure only":
                    self.assertTrue(reasons)
                    self.assertIn("pressure", text)
                    self.assertNotIn("temperature", text)
                elif nurse["category"] == "Temperature only":
                    self.assertTrue(reasons)
                    self.assertIn("temperature", text)
                    self.assertNotIn("pressure", text)
                else:  # Both
                    self.assertTrue(any("pressure" in r and "temperature" in r for r in reasons))

    def test_the_heaviest_nurse_with_high_readings_is_not_flagged(self):
        heaviest = max(self.nurses, key=lambda n: n["weight_kg"])
        self.assertEqual(self.live_reasons(heaviest), [])



if __name__ == "__main__":
    unittest.main(verbosity=2)
