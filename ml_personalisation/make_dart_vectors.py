# ============================================================
# SoleGuard - make test vectors for the Dart port
# ============================================================
# Runs the REAL Python model (personalization.py) on a set of scenarios
# and writes inputs + expected outputs to a JSON file. The Dart test
# (test/soleguard_ml_test.dart, or tool/run_vectors.dart) replays the same
# inputs through the Dart port and checks that it gives the same answers.
#
# Run from the repo root:
#     python ml_personalisation/make_dart_vectors.py
#     python ml_personalisation/make_dart_vectors.py --real data/soofi_recording.json
#
# Output: ml_personalisation/dart_vectors/ml_vectors.json
# Copy it to the Flutter app's test/ folder as test/ml_vectors.json.
# Re-run it whenever personalization.py changes.
# ============================================================

import argparse
import json
import random
import sys
import tempfile
from datetime import datetime, timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))

import personalization as P

VERSION = 1
DATASETS = {}   # long recordings, stored once and referred to by name


# ------------------------------------------------------------ data builders
def make_reading(heel=40.0, midfoot=18.5, toe=30.0, temp=33.0, motion="walking",
                 user_id="NURSE-A", ts="2026-09-24T14:32:00"):
    return {
        "device_id": "INSOLE-001", "user_id": user_id, "timestamp": ts,
        "pressure": {"heel": heel, "midfoot": midfoot, "toe": toe},
        "temperature_celsius": temp, "motion_state": motion, "battery_percent": 78,
    }


def normal_calibration(n=60, seed=42, user_id="NURSE-A", heel_shift=0.0):
    rng = random.Random(seed)
    return [make_reading(heel=round(rng.uniform(35, 45) + heel_shift, 1), midfoot=round(rng.uniform(15, 22), 1),
                         toe=round(rng.uniform(25, 35), 1), temp=round(rng.uniform(32, 34), 1), user_id=user_id)
            for _ in range(n)]


def stamped(readings, seconds_apart, start=datetime(2026, 10, 8, 7, 0, 0)):
    return [dict(r, timestamp=(start + timedelta(seconds=i * seconds_apart)).isoformat())
            for i, r in enumerate(readings)]


def one_hz_shift(normal_seconds=1800, raised_seconds=300, seed=3, user_id="NURSE-A"):
    rng = random.Random(seed)
    out = []
    for i in range(normal_seconds + raised_seconds):
        raised = i >= normal_seconds
        out.append(make_reading(heel=round(rng.uniform(35, 45) + (14 if raised else 0), 1),
                                midfoot=round(rng.uniform(15, 22), 1),
                                toe=round(rng.uniform(25, 35) + (10 if raised else 0), 1),
                                temp=round(rng.uniform(32, 34) + (3 if raised else 0), 1),
                                motion="walking", user_id=user_id))
    return stamped(out, 1)


def scaled(readings, k):
    out = json.loads(json.dumps(readings))
    for r in out:
        for z in ("heel", "midfoot", "toe"):
            r["pressure"][z] *= k
    return out


PATTERN = [make_reading(heel=60, temp=36), make_reading(heel=60), make_reading(toe=48),
           make_reading(midfoot=28), make_reading(heel=60, toe=48, midfoot=28), make_reading()]


# ------------------------------------------------------------ expected values
def stats_to_json(stats):
    return {s: (None if v is None else {"mean": v["mean"], "std": v["std"]}) for s, v in stats.items()}


def case_baseline(name, readings, weight_kg=None):
    b = P.PersonalBaseline.calibrate("NURSE-A", readings, weight_kg=weight_kg)
    return {"name": name, "kind": "baseline",
            "input": {"readings": readings, "weight_kg": weight_kg},
            "expected": {"stats": stats_to_json(b.stats), "n_used": b.n_used, "n_total": b.n_total,
                         "weight_kg": b.weight_kg}}


def case_detector(name, calibration, sequence, style="technical", weight_kg=None, sample_seconds=30):
    b = P.PersonalBaseline.calibrate("NURSE-A", calibration, weight_kg=weight_kg)
    det = P.RiskDetector(b, style=style, sample_seconds=sample_seconds)
    alerts, zs = [], []
    for r in sequence:
        zs.append(det.z_scores(r))
        alerts.append(det.evaluate(r))
    return {"name": name, "kind": "detector",
            "input": {"calibration": calibration, "sequence": sequence, "style": style,
                      "weight_kg": weight_kg, "sample_seconds": sample_seconds},
            "expected": {"alerts": alerts, "z_scores": zs}}


def case_safety(name, reading, style="plain", weight_kg=None):
    return {"name": name, "kind": "safety_check",
            "input": {"reading": reading, "style": style, "weight_kg": weight_kg},
            "expected": {"alert": P.safety_check(reading, style, weight_kg),
                         "findings": P.safety_findings(reading, weight_kg)}}


def case_scorer(name, config, ops):
    """ops: ['reading', r] | ['status', uid] | ['flush', uid] | ['set_weight', uid, kg] | ['reset', uid]"""
    with tempfile.TemporaryDirectory() as tmp:
        sc = P.LiveScorer(baseline_dir=tmp, style=config.get("style", "plain"),
                          calibration_readings=config.get("calibration_readings"),
                          window_seconds=config.get("window_seconds"),
                          sample_seconds=config.get("sample_seconds"),
                          weights=config.get("weights"))
        results = []
        for op in ops:
            if op[0] == "stream":   # ["stream", dataset, start, end]
                for r in DATASETS[op[1]][op[2]:op[3]]:
                    results.append(sc.process_reading(r))
            elif op[0] == "reading":
                results.append(sc.process_reading(op[1]))
            elif op[0] == "status":
                results.append(sc.status(op[1]))
            elif op[0] == "flush":
                results.append(sc.flush(op[1]))
            elif op[0] == "set_weight":
                sc.set_weight(op[1], op[2]); results.append(None)
            elif op[0] == "reset":
                sc.reset(op[1]); results.append(None)
            else:
                raise ValueError(op)
    return {"name": name, "kind": "scorer", "input": {"config": config, "ops": ops},
            "expected": {"results": results}}


def case_score_recording(name, readings, window_seconds, calibration_windows, style="plain", weight_kg=None,
                         dataset=None):
    alerts = P.score_recording(readings, window_seconds=window_seconds,
                               calibration_windows=calibration_windows, style=style, weight_kg=weight_kg)
    inp = {"window_seconds": window_seconds, "calibration_windows": calibration_windows,
           "style": style, "weight_kg": weight_kg}
    inp["dataset" if dataset else "readings"] = dataset or readings
    return {"name": name, "kind": "score_recording", "input": inp, "expected": {"alerts": alerts}}


def case_windows(name, readings, window_seconds):
    return {"name": name, "kind": "windows",
            "input": {"readings": readings, "window_seconds": window_seconds},
            "expected": {"windows": P.aggregate_windows(readings, window_seconds)}}


def stream(readings):
    return [["reading", r] for r in readings]


# ------------------------------------------------------------ the scenarios
def build(real_path=None):
    cases = []
    base = normal_calibration()

    # --- helpers
    weights = [None, 0, 55, 62, 63, 70, 71, 72, 80]
    cases.append({"name": "weight helpers", "kind": "weight",
                  "input": {"weights": weights},
                  "expected": {"scale": [P.weight_scale(w) for w in weights],
                               "category": [P.weight_category(w) if w else None for w in weights],
                               "limits": [P.safety_limits_for(w) for w in weights]}})
    nums = [0.05, 0.15, 0.25, 0.35, 0.45, 0.75, 1.05, 2.25, 2.35, 37.5, 62.857142857142854,
            79.95, 79.85, 3.55, 62.25, 91.375, 0.0, 100.0, 59.95, 12.345, 4.0, 3.65]
    cases.append({"name": "one-decimal formatting (ties)", "kind": "format",
                  "input": {"values": nums}, "expected": {"text": [f"{v:.1f}" for v in nums]}})

    # --- baselines
    cases.append(case_baseline("baseline: normal 60", base))
    cases.append(case_baseline("baseline: weight 55", scaled(base, 55 / 70), 55))
    cases.append(case_baseline("baseline: spikes trimmed",
                               base + [make_reading(heel=90, toe=80, temp=38, motion="standing")] * 3))
    nulls = normal_calibration()
    for i in range(0, 60, 6):
        nulls[i]["temperature_celsius"] = None
    cases.append(case_baseline("baseline: some null temperatures", nulls))
    allnull = normal_calibration()
    for r in allnull:
        r["temperature_celsius"] = None
    cases.append(case_baseline("baseline: all temperatures null", allnull))
    cases.append(case_baseline("baseline: integer values (JSON ints)",
                               [make_reading(heel=40 + (i % 5), midfoot=18, toe=30 + (i % 3), temp=33)
                                for i in range(20)]))

    # --- detector: levels and wording
    seq = [make_reading(), make_reading(heel=60), make_reading(heel=60, temp=36),
           make_reading(heel=60, toe=48, temp=None), make_reading(toe=48), make_reading(midfoot=28),
           make_reading(midfoot=28, temp=36), make_reading(heel=5, temp=30),
           make_reading(heel=100), make_reading(midfoot=90, toe=90), make_reading(temp=38.2), make_reading(heel=60, temp=None),
           make_reading(heel=60, toe=48, midfoot=28, temp=36)]
    for style in ("technical", "plain"):
        cases.append(case_detector(f"detector levels ({style})", base, seq, style=style))
    cases.append(case_detector("detector: weight 55 limits", scaled(base, 55 / 70),
                               scaled([make_reading(heel=75), make_reading(heel=100), make_reading(heel=60, temp=36), make_reading()], 55 / 70),
                               style="technical", weight_kg=55))
    cases.append(case_detector("detector: weight 80 limits", scaled(base, 80 / 70),
                               scaled([make_reading(heel=75), make_reading(heel=100), make_reading(heel=60, temp=36), make_reading()], 80 / 70),
                               style="plain", weight_kg=80))
    cases.append(case_detector("detector: baseline learned while at risk", normal_calibration(heel_shift=60),
                               [make_reading(heel=98), make_reading(heel=60)], style="technical"))
    # standing rule
    standing = [make_reading(motion="standing")] * 9 + [make_reading(heel=60, motion="standing")]
    for style in ("technical", "plain"):
        cases.append(case_detector(f"detector: prolonged standing ({style})", base, standing, style=style))
    cases.append(case_detector("detector: standing streak resets", base,
                               [make_reading(motion="standing")] * 9 + [make_reading(motion="walking"),
                                                                        make_reading(heel=60, motion="standing")]))
    s10 = [make_reading(motion="standing")] * 29 + [make_reading(heel=60, motion="standing")]
    cases.append(case_detector("detector: 10 s samples need 30 standing", base, s10, sample_seconds=10))
    cases.append(case_detector("detector: 10 s samples, only 28 standing", base,
                               [make_reading(motion="standing")] * 28 + [make_reading(heel=60, motion="standing")],
                               sample_seconds=10))
    # weight-scaled planted-style pattern
    for w in (55, 80):
        k = w / 70
        cases.append(case_detector(f"detector: pattern at {w} kg",
                                   scaled(normal_calibration(seed=5), k), scaled(PATTERN, k),
                                   style="technical", weight_kg=w))

    # --- safety_check
    cases.append(case_safety("safety: normal", make_reading()))
    cases.append(case_safety("safety: hot", make_reading(temp=38.0)))
    cases.append(case_safety("safety: heel at 55 kg", make_reading(heel=78), weight_kg=55))
    cases.append(case_safety("safety: all three over (technical)", make_reading(heel=110, midfoot=95, toe=95, temp=39),
                             style="technical"))

    # --- live scorer, one sample per reading
    stream1 = base + [make_reading(heel=60), make_reading(heel=60, temp=36), make_reading()]
    ops = [["status", "NURSE-A"]] + stream(stream1[:30]) + [["status", "NURSE-A"]] + stream(stream1[30:60]) + \
          [["status", "NURSE-A"]] + stream(stream1[60:])
    cases.append(case_scorer("scorer: learn, then score", {"calibration_readings": 60}, ops))
    cases.append(case_scorer("scorer: dangerous reading while learning (weights)",
                             {"weights": {"LIGHT": 55, "HEAVY": 80}},
                             [["reading", make_reading(heel=80, user_id="LIGHT")],
                              ["reading", make_reading(heel=80, user_id="HEAVY")],
                              ["status", "LIGHT"]]))
    two = stream(normal_calibration(user_id="NURSE-A")) + stream(normal_calibration(user_id="NURSE-B", heel_shift=25)) \
        + [["reading", make_reading(heel=65, temp=35.5, user_id="NURSE-A")],
           ["reading", make_reading(heel=65, temp=35.5, user_id="NURSE-B")]]
    cases.append(case_scorer("scorer: two nurses keep separate baselines", {"calibration_readings": 60}, two))
    sw = stream(normal_calibration(heel_shift=30)) + [["reading", make_reading(heel=85)],
                                                       ["set_weight", "NURSE-A", 55],
                                                       ["reading", make_reading(heel=85)]]
    cases.append(case_scorer("scorer: set_weight changes limits", {"weights": {"NURSE-A": 80},
                                                                     "calibration_readings": 60}, sw))
    cases.append(case_scorer("scorer: reset forgets baseline", {"calibration_readings": 60},
                             stream(base) + [["status", "NURSE-A"], ["reset", "NURSE-A"], ["status", "NURSE-A"],
                                             ["reading", make_reading(heel=60)]]))
    cases.append(case_scorer("scorer: technical style", {"calibration_readings": 60, "style": "technical"},
                             stream(base) + stream(PATTERN)))

    # --- windowing
    shift = one_hz_shift(normal_seconds=700, raised_seconds=200)
    DATASETS["shift"] = shift
    cases.append(case_windows("windows: 1 Hz into 30 s", shift[:300], 30))
    cases.append(case_windows("windows: 1 Hz into 10 s", shift[:100], 10))
    tied = stamped([make_reading(motion="standing")] * 5 + [make_reading(motion="walking")] * 5, 1)
    cases.append(case_windows("windows: motion tie goes to latest", tied, 30))
    nt = stamped([make_reading(temp=None)] * 10 + [make_reading(temp=34.0)] * 20, 1)
    cases.append(case_windows("windows: null temperature skipped", nt, 30))
    cases.append(case_windows("windows: 30 s data unchanged", stamped(normal_calibration(n=20), 30), 30))

    n = len(shift)
    cases.append(case_scorer("scorer: windowed 30 s, 20 learning windows",
                             {"window_seconds": 30, "calibration_readings": 20},
                             [["stream", "shift", 0, n], ["status", "NURSE-A"], ["flush", "NURSE-A"]]))
    cases.append(case_scorer("scorer: windowed 10 s, learn 20 windows",
                             {"window_seconds": 10, "calibration_readings": 20},
                             [["stream", "shift", 0, n], ["flush", "NURSE-A"], ["status", "NURSE-A"]]))
    cases.append(case_scorer("scorer: windowed 10 s, weight 65 kg",
                             {"window_seconds": 10, "calibration_readings": 30, "weights": {"NURSE-A": 65}},
                             [["stream", "shift", 0, 600], ["flush", "NURSE-A"]]))
    # technical wording (what the Live tab shows): live windows, with and without weight
    cases.append(case_scorer("live technical: 10 s windows, learn 30 windows",
                             {"window_seconds": 10, "calibration_readings": 30, "style": "technical"},
                             [["stream", "shift", 0, n], ["flush", "NURSE-A"]]))
    cases.append(case_scorer("live technical: 10 s windows, learn 10 windows, 65 kg",
                             {"window_seconds": 10, "calibration_readings": 10, "style": "technical",
                              "weights": {"NURSE-A": 65}},
                             [["stream", "shift", 0, n], ["flush", "NURSE-A"]]))
    hot = one_hz_shift(300, 0)
    for r in hot[200:230]:
        r["pressure"]["heel"] = 100         # above the heel safety limit for a 70 kg nurse
    DATASETS["hot"] = hot
    cases.append(case_scorer("live technical: safety limit while learning and after",
                             {"window_seconds": 10, "calibration_readings": 10, "style": "technical"},
                             [["stream", "hot", 0, len(hot)], ["flush", "NURSE-A"]]))
    cases.append(case_score_recording("score_recording: 1 Hz shift, 30 s, learn 20", shift, 30, 20, dataset="shift"))
    cases.append(case_score_recording("score_recording: 1 Hz shift, 10 s, learn 30", shift, 10, 30, dataset="shift"))
    cases.append(case_score_recording("score_recording: default learning (60 windows) is longer than data",
                                      one_hz_shift(600, 120)[:240], 30, 10))
    hi = one_hz_shift(900, 0)
    for r in hi[600:660]:
        r["pressure"]["heel"] = 75
    for w in (55, 80):
        cases.append(case_score_recording(f"score_recording: limit alerts at {w} kg", hi, 30, 10, weight_kg=w))

    # --- the real recording from the shoe
    if real_path:
        real = json.load(open(real_path))
        DATASETS["real"] = real
        cases.append(case_score_recording("REAL: window 10 s, learn 30", real, 10, 30, dataset="real"))
        cases.append(case_score_recording("REAL: window 30 s, learn 10", real, 30, 10, dataset="real"))
        cases.append(case_score_recording("REAL: window 10 s, learn 30, 65 kg", real, 10, 30, weight_kg=65, dataset="real"))
        cases.append(case_score_recording("REAL: window 10 s, learn 30, technical", real, 10, 30,
                                          style="technical", dataset="real"))
        cases.append(case_scorer("REAL: live technical, 10 s windows, learn 30",
                                 {"window_seconds": 10, "calibration_readings": 30, "style": "technical"},
                                 [["stream", "real", 0, len(real)], ["flush", "NURSE-A"]]))
        cases.append(case_scorer("REAL: live 10 s windows, learn 20",
                                 {"window_seconds": 10, "calibration_readings": 20},
                                 [["stream", "real", 0, len(real)], ["flush", "NURSE-A"]]))
    return cases


def main():
    ap = argparse.ArgumentParser(description="Write cross-language test vectors for the Dart port.")
    ap.add_argument("--real", default=None, help="a real recording (JSON list) to include")
    ap.add_argument("--out", default=str(Path(__file__).parent / "dart_vectors" / "ml_vectors.json"))
    args = ap.parse_args()
    cases = build(args.real)
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    with open(out, "w") as f:
        json.dump({"version": VERSION, "datasets": DATASETS, "cases": cases}, f, separators=(",", ":"))
    kinds = {}
    for c in cases:
        kinds[c["kind"]] = kinds.get(c["kind"], 0) + 1
    print(f"{len(cases)} cases -> {out} ({out.stat().st_size / 1024:.0f} kB)")
    print("  " + ", ".join(f"{k}: {n}" for k, n in sorted(kinds.items())))


if __name__ == "__main__":
    main()
