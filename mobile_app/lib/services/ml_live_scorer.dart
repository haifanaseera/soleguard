import '../ml/soleguard_ml.dart';
import '../models/alert.dart';
import '../models/sensor_reading.dart';
import 'personal_baseline_scorer.dart' show ScoreResult;

export 'personal_baseline_scorer.dart' show ScoreResult;

/// Gives the Live tab the same call it already uses,
/// `score(reading)` returning a [ScoreResult], with Person C's tested model
/// (`lib/ml/soleguard_ml.dart`) behind it instead of the reverse-engineered
/// scorer.
///
/// Two modes:
///  * live insole (default): readings arrive about once a second. They are
///    grouped into [windowSeconds] windows (the shoe's motion state flips
///    every ~4 s, so scoring each second would flicker) and each window's
///    average is scored. The baseline is learned from the first
///    [learningSeconds] of windows.
///  * replay (`replay: true`): the recorded shifts, one reading every 30 s.
///    Each reading is scored, with the model's own 30-minute (60 reading)
///    baseline, so the alerts match the recorded ones.
///
/// Keep ONE of these alive for the session; a new object learns again.
/// Alerts use the model's 'technical' wording, which is the format the app
/// reads ("heel pressure 3.4 SD above personal baseline; ...").
class MlLiveScorer {
  /// Length of one scoring window for the live insole.
  static const int windowSeconds = 10;

  final bool replay;
  final int learningSeconds;
  final LiveScorer _scorer;
  double _weightKg;
  final Set<String> _weightSet = {};

  MlLiveScorer({
    required double weightKg,
    this.learningSeconds = 300,
    this.replay = false,
  })  : _weightKg = weightKg,
        _scorer = replay
            ? LiveScorer(style: 'technical')
            : LiveScorer(
                style: 'technical',
                windowSeconds: windowSeconds,
                calibrationReadings: learningSeconds ~/ windowSeconds,
              );

  double get weightKg => _weightKg;

  /// A new body weight rescales the learned baseline and the safety limits;
  /// it does not restart the learning.
  set weightKg(double w) {
    if (w == _weightKg) return;
    _weightKg = w;
    for (final id in _weightSet) {
      _scorer.setWeight(id, w);
    }
  }

  /// Scoring windows (or, in replay, readings) needed to learn a baseline.
  int get learningNeeded => _scorer.calibrationReadings;

  /// Score one reading (in time order).
  ScoreResult score(SensorReading reading) {
    final id = reading.userId;
    if (_weightSet.add(id)) _scorer.setWeight(id, _weightKg);

    final a = _scorer.processReading(reading.toJson());
    final alert = RiskAlert(
      userId: a.userId,
      timestamp: reading.timestamp,
      riskLevel: riskLevelFromString(a.riskLevel),
      reason: a.reason,
    );
    final st = _scorer.status(id);
    final progress = st.isReady ? null : st.readings / st.needed;
    return ScoreResult(alert, progress);
  }

  /// Text for the learning banner, for example "Learning your normal: 0:40
  /// of 5:00". Null once the baseline is learned (or before the first
  /// reading).
  String? learningLabel(String userId) {
    final st = _scorer.status(userId);
    if (st.isReady) return null;
    if (replay) return 'Learning your normal: ${st.readings} of ${st.needed} readings';
    String mmss(int s) => '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
    return 'Learning your normal: ${mmss(st.readings * windowSeconds)} of '
        '${mmss(st.needed * windowSeconds)}';
  }
}
