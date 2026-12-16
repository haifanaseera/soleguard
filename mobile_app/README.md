# SoleGuard: risk model inside the Live tab

Files here are NEW or CHANGED. Everything else in the app stays as it is
(`alert.dart`, `sensor_reading.dart` and `personal_baseline_scorer.dart` are
unchanged; `ml_live_scorer.dart` still uses `ScoreResult` from the last one).

| File | Copy to | What it is |
|---|---|---|
| `lib/ml/soleguard_ml.dart` | `lib/ml/` | The risk model, ported from `personalization.py` (new) |
| `lib/services/ml_live_scorer.dart` | `lib/services/` | Gives the Live tab `score(reading)` with the model behind it (new) |
| `lib/screens/live_screen.dart` | `lib/screens/` | Live tab, changed (see below). Replace Ilfa's file |
| `test/*` | `test/` | Parity checks against the Python model (51 scenarios) |
| `ml_personalisation/make_dart_vectors.py` | `ml_personalisation/` | Makes `test/ml_vectors.json` from the Python model |

## Check it (once, on your machine)
    flutter test test/soleguard_ml_test.dart test/ml_live_scorer_test.dart
    # or without Flutter:
    dart run test/ml_vectors_runner.dart
    dart run test/ml_live_scorer_runner.dart

## What changed in live_screen.dart
- Uses `MlLiveScorer` instead of `PersonalBaselineScorer`.
- Live shoe: readings are grouped into 10-second windows and each window is
  scored. Baseline choices are now 2, 3 or 5 minutes (default 5; the model
  needs at least 10 windows = 100 s). Replay: the model's own 30-minute baseline.
- The scorer is NOT thrown away on a Bluetooth reconnect, so a dropped
  connection does not restart the learning. A new body weight rescales the
  baseline and the safety limits without restarting it either.
- The learning banner shows "Learning your normal: 0:40 of 5:00" under the bar.
- The simple-rules footer no longer says "The ML model does not run on live
  readings yet" (it now says to switch to ML).
- The SD floors Ilfa added (`_liveMinSd`) are gone; the model has its own.

## Things to know
- Windows are cut by each reading's `timestamp`. The shoe's clock is
  simulated; it only needs to move forward about 1 s per reading.
- Reason text uses the model's 'technical' wording, which is what the app
  parses ("heel pressure 3.4 SD above personal baseline; ...").
- Windows of 10 s mean "standing for 5 min" needs 30 windows in a row, so a
  live alert will mostly come from two signals rising together.
