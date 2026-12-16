import 'dart:math' as math;

import '../models/alert.dart';
import '../models/sensor_reading.dart';

/// The result of scoring one reading.
class ScoreResult {
  final RiskAlert alert;

  /// 0 to 1 while the nurse's baseline is still being learned, null once it
  /// has been learned.
  final double? learningProgress;

  const ScoreResult(this.alert, this.learningProgress);

  bool get learning => learningProgress != null;
}

/// Person C's personalised scoring rule, ported to Dart so it can run on live
/// readings on the phone.
///
/// The rule was recovered from the model's output and reproduces it exactly on
/// the 10 simulated nurses (every risk level and every reason text, see
/// test/personal_baseline_scorer_test.dart). It still has to be confirmed by
/// the model's author.
///
/// How it works:
///  1. Pressures are divided by (weight / 70), so a heavier nurse's readings
///     are compared in the same units. Temperature is not scaled.
///  2. The first [baselineSeconds] of readings are the baseline (30 minutes in
///     the model). While learning, the result is normal, except that a reading
///     above a fixed safety limit is an alert.
///  3. The baseline is the mean and sample standard deviation (n - 1) of each
///     signal over those readings.
///  4. After that, a signal 2 SD or more above its baseline is flagged
///     (caution). It is an alert when one flagged signal is 3 SD or more and
///     there is a second signal: another flagged signal, or standing for 5
///     minutes or more.
///  5. The reason lists the flagged signals, strongest first, then the
///     standing time if it is 5 minutes or more.
class PersonalBaselineScorer {
  static const double cautionSd = 2.0;
  static const double alertSd = 3.0;
  static const double longStandingMinutes = 5.0;
  static const double referenceWeightKg = 70;

  /// Fixed safety limits, in weight-normalised units (they are the limits for
  /// a 70 kg nurse).
  static const Map<String, double> safetyLimits = {
    'heel': 80,
    'midfoot': 55,
    'toe': 65,
    'temp': 37.5,
  };

  static const List<String> _keys = ['heel', 'midfoot', 'toe', 'temp'];
  static const Map<String, String> _names = {
    'heel': 'heel pressure',
    'midfoot': 'midfoot pressure',
    'toe': 'toe pressure',
    'temp': 'foot temperature',
  };

  PersonalBaselineScorer({
    required double? weightKg,
    this.baselineSeconds = 1800,
    this.minSd = const {},
  }) : _weightScale = (weightKg == null || weightKg <= 0)
            ? 1.0
            : weightKg / referenceWeightKg;

  /// How long the baseline lasts. 1800 (30 minutes) is the model's value; a
  /// shorter time can be used for a quick demo.
  final int baselineSeconds;

  /// Smallest standard deviation to use per signal (keys: heel, midfoot, toe,
  /// temp). A short, still baseline can have a standard deviation close to
  /// zero, which would turn tiny changes into huge SD values. The model has no
  /// such floor (the default is none, which reproduces it exactly).
  final Map<String, double> minSd;

  final double _weightScale;

  DateTime? _firstTime;
  DateTime? _previousTime;
  double _minutesPerReading = 0;
  int _standingRun = 0;

  final Map<String, List<double>> _baseline = {
    for (final k in _keys) k: <double>[],
  };
  Map<String, List<double>>? _stats; // key -> [mean, sd]

  /// Scores one reading. Call it for every reading, in order.
  ScoreResult score(SensorReading reading) {
    final time = reading.timestamp;
    _firstTime ??= time;
    if (_previousTime != null) {
      final minutes = time.difference(_previousTime!).inMilliseconds / 60000.0;
      if (minutes > 0 && minutes <= 10) _minutesPerReading = minutes;
    }
    _previousTime = time;

    _standingRun = reading.motionState == 'standing' ? _standingRun + 1 : 0;
    final standingMinutes = _standingRun * _minutesPerReading;

    final values = <String, double?>{
      'heel': reading.pressure.heel / _weightScale,
      'midfoot': reading.pressure.midfoot / _weightScale,
      'toe': reading.pressure.toe / _weightScale,
      'temp': reading.temperatureCelsius,
    };

    final elapsedSeconds = time.difference(_firstTime!).inSeconds;

    // ---- still learning the baseline ----
    if (elapsedSeconds < baselineSeconds) {
      for (final k in _keys) {
        final v = values[k];
        if (v != null) _baseline[k]!.add(v);
      }
      final hits = <String>[];
      for (final k in _keys) {
        final v = values[k];
        if (v != null && v > safetyLimits[k]!) {
          hits.add('${_names[k]} above the safety limit');
        }
      }
      final alert = RiskAlert(
        userId: reading.userId,
        timestamp: time,
        riskLevel: hits.isEmpty ? RiskLevel.normal : RiskLevel.alert,
        reason: hits.isEmpty ? null : hits.join('; '),
      );
      final progress = (elapsedSeconds / baselineSeconds).clamp(0.0, 1.0);
      return ScoreResult(alert, progress.toDouble());
    }

    // ---- baseline learned: score against it ----
    final stats = _stats ??= _computeStats();
    final z = <String, double>{};
    for (final k in _keys) {
      final v = values[k];
      final s = stats[k]!;
      if (v == null || s[1] <= 1e-9) continue;
      z[k] = (v - s[0]) / s[1];
    }

    final flagged = z.keys.where((k) => z[k]! >= cautionSd).toList()
      ..sort((a, b) {
        final byZ = z[b]!.compareTo(z[a]!);
        return byZ != 0 ? byZ : _keys.indexOf(a).compareTo(_keys.indexOf(b));
      });

    final longStanding = standingMinutes >= longStandingMinutes;
    final hasSecond = flagged.length >= 2 || (flagged.isNotEmpty && longStanding);
    final strongest = flagged.isEmpty ? 0.0 : z[flagged.first]!;

    final RiskLevel level;
    if (flagged.isNotEmpty && strongest >= alertSd && hasSecond) {
      level = RiskLevel.alert;
    } else if (flagged.isNotEmpty) {
      level = RiskLevel.caution;
    } else {
      level = RiskLevel.normal;
    }

    String? reason;
    if (flagged.isNotEmpty) {
      final parts = [
        for (final k in flagged)
          '${_names[k]} ${z[k]!.toStringAsFixed(1)} SD above personal baseline',
      ];
      if (longStanding) {
        parts.add('standing for ~${_roundHalfEven(standingMinutes)} min');
      }
      reason = parts.join('; ');
    }

    return ScoreResult(
      RiskAlert(
        userId: reading.userId,
        timestamp: time,
        riskLevel: level,
        reason: reason,
      ),
      null,
    );
  }

  Map<String, List<double>> _computeStats() {
    final stats = <String, List<double>>{};
    for (final k in _keys) {
      final v = _baseline[k]!;
      var mean = 0.0;
      var sd = 0.0;
      if (v.isNotEmpty) {
        mean = v.reduce((a, b) => a + b) / v.length;
      }
      if (v.length >= 2) {
        var sumSq = 0.0;
        for (final x in v) {
          sumSq += (x - mean) * (x - mean);
        }
        sd = math.sqrt(sumSq / (v.length - 1));
      }
      final floor = minSd[k];
      if (floor != null && sd < floor) sd = floor;
      stats[k] = [mean, sd];
    }
    return stats;
  }

  /// Rounds half to even, like the model does (6.5 gives 6, 7.5 gives 8).
  static int _roundHalfEven(double x) {
    final floor = x.floor();
    final fraction = x - floor;
    if (fraction > 0.5) return floor + 1;
    if (fraction < 0.5) return floor;
    return floor.isEven ? floor : floor + 1;
  }
}
