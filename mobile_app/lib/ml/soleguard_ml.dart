// ============================================================
// SoleGuard - Personalised baseline + z-score risk detection (Dart)
// ============================================================
// A line-by-line port of ml_personalisation/personalization.py (Person C).
// The Python file is the reference: if the rules change there, change them
// here too, then re-run make_dart_vectors.py and the tests.
//
// Pure Dart (no Flutter imports), so it runs in the app and in plain tests.
//
// How the app uses it:
//
//   final scorer = LiveScorer(windowSeconds: 10, calibrationReadings: 30,
//                             weights: {'NURSE-A': 65});
//   // for every reading that arrives from the insole (decoded JSON map):
//   final alert = scorer.processReading(reading);
//   // alert.riskLevel is 'normal' | 'caution' | 'alert'; alert.reason is text
//   // scorer.status('NURSE-A') -> learning 12 of 30, or ready
//
// A reading is the data-contract map:
//   {user_id, timestamp, pressure: {heel, midfoot, toe},
//    temperature_celsius, motion_state, ...}
// Missing values (null) are allowed: that signal is skipped.
//
// Differences from the Python on purpose:
//   - baselines live in memory (no files). exportBaseline / importBaseline
//     give you a JSON map if you want to save one yourself.
//   - timestamps without a time zone are read as UTC. Only differences
//     between timestamps matter, so this gives the same windows.
// ============================================================

import 'dart:math' as math;

typedef Reading = Map<String, dynamic>;

const List<String> signals = ['heel', 'midfoot', 'toe', 'temperature'];
const List<String> pressureSignals = ['heel', 'midfoot', 'toe'];

/// Smallest standard deviation allowed per signal (avoids absurd z-scores).
const Map<String, double> minStd = {
  'heel': 1.0,
  'midfoot': 1.0,
  'toe': 1.0,
  'temperature': 0.2,
};

const double cautionZ = 2.0; // 2 <= z < 3 -> caution
const double alertZ = 3.0; // z >= 3 -> alert (if corroborated)

const int sampleSeconds = 30;
const int prolongedStandingSeconds = 300;
const int calibrationSeconds = 1800;
const int minCalibrationReadings = 10;

/// PLACEHOLDER limits (relative units, deg C) for a 70 kg person.
const Map<String, double> safetyLimits = {
  'heel': 80.0,
  'midfoot': 55.0,
  'toe': 65.0,
  'temperature': 37.5,
};

const double referenceWeightKg = 70.0;
const List<MapEntry<String, int>> weightCategories = [
  MapEntry('Light', 62),
  MapEntry('Medium', 71),
  MapEntry('Heavy', 80),
];

const Map<String, String> labels = {
  'heel': 'heel pressure',
  'midfoot': 'midfoot pressure',
  'toe': 'toe pressure',
  'temperature': 'foot temperature',
};

const Map<String, String> plainLabels = {
  'heel': 'Heel pressure',
  'midfoot': 'Midfoot pressure',
  'toe': 'Toe pressure',
  'temperature': 'Foot temperature',
};

const String alertAdvice = 'Take a short break and check your feet.';

// ------------------------------------------------------------
// Small helpers
// ------------------------------------------------------------

double? _toDouble(dynamic v) => v == null ? null : (v as num).toDouble();

/// Exact (correctly rounded) sum, like Python's math.fsum.
double fsum(Iterable<double> values) {
  final partials = <double>[];
  for (var x in values) {
    var i = 0;
    final old = List<double>.from(partials);
    for (var y in old) {
      if (x.abs() < y.abs()) {
        final t = x;
        x = y;
        y = t;
      }
      final hi = x + y;
      final lo = y - (hi - x);
      if (lo != 0.0) {
        partials[i++] = lo;
      }
      x = hi;
    }
    partials.length = i;
    partials.add(x);
  }
  var total = 0.0;
  for (final p in partials) {
    total += p;
  }
  return total;
}

double _mean(List<double> v) => fsum(v) / v.length;

/// Sample standard deviation (n - 1), like Python's statistics.stdev.
double _stdev(List<double> v) {
  final m = _mean(v);
  final ss = fsum(v.map((x) => (x - m) * (x - m)));
  return math.sqrt(ss / (v.length - 1));
}

/// Python's round(): halves go to the even number.
int pyRound(double x) {
  final f = x.floorToDouble();
  final diff = x - f;
  if (diff < 0.5) return f.toInt();
  if (diff > 0.5) return f.toInt() + 1;
  return f.toInt().isEven ? f.toInt() : f.toInt() + 1;
}

/// Formats like Python's f"{v:.1f}". Dart rounds exact halves (2.25) upward
/// where Python rounds them to even (2.2), and the reason text must match.
String formatOneDecimal(double v) {
  if (v.isNaN || v.isInfinite) return v.toString();
  final neg = v < 0 || (v == 0 && (1 / v) < 0);
  final a = v.abs();
  final exact = a.toStringAsFixed(20); // exact decimal expansion
  final dot = exact.indexOf('.');
  final intPart = exact.substring(0, dot);
  final frac = exact.substring(dot + 1);
  final rest = frac.substring(1);
  final isTie = rest.startsWith('5') && rest.substring(1).split('').every((c) => c == '0');
  String body;
  if (isTie) {
    var tenths = int.parse(intPart + frac[0]);
    if (tenths.isOdd) tenths += 1; // round half to even
    body = '${tenths ~/ 10}.${tenths % 10}';
  } else {
    body = a.toStringAsFixed(1);
  }
  return neg ? '-$body' : body;
}

String _formatValue(String signal, double value) =>
    signal == 'temperature' ? '${formatOneDecimal(value)} °C' : formatOneDecimal(value);

// ------------------------------------------------------------
// Body weight
// ------------------------------------------------------------

/// 'Light' (up to 62 kg), 'Medium' (63-71 kg) or 'Heavy' (72 kg and over).
String weightCategory(double weightKg) {
  for (final c in weightCategories) {
    if (weightKg <= c.value) return c.key;
  }
  return weightCategories.last.key;
}

/// 1.0 at 70 kg or when the weight is unknown.
double weightScale(double? weightKg) =>
    (weightKg == null || weightKg == 0) ? 1.0 : weightKg / referenceWeightKg;

/// The safety limits, with the three pressure limits scaled by body weight.
Map<String, double> safetyLimitsFor([double? weightKg]) {
  final k = weightScale(weightKg);
  return {
    for (final e in safetyLimits.entries)
      e.key: pressureSignals.contains(e.key) ? e.value * k : e.value,
  };
}

// ------------------------------------------------------------
// Signals and statistics
// ------------------------------------------------------------

/// Flatten a reading into {signal: value}. A value is null when missing.
/// With weightKg given, the three pressures are divided by weight / 70.
Map<String, double?> extractSignals(Reading reading, {double? weightKg}) {
  final p = (reading['pressure'] as Map?) ?? const {};
  final k = weightScale(weightKg);
  double? pressure(String name) {
    final v = _toDouble(p[name]);
    return v == null ? null : v / k;
  }

  return {
    'heel': pressure('heel'),
    'midfoot': pressure('midfoot'),
    'toe': pressure('toe'),
    'temperature': _toDouble(reading['temperature_celsius']),
  };
}

/// Names of signals that are null/missing in this reading.
List<String> missingSignals(Reading reading) => [
      for (final e in extractSignals(reading).entries)
        if (e.value == null) e.key
    ];

class SignalStat {
  final double mean;
  final double std;
  const SignalStat(this.mean, this.std);

  Map<String, dynamic> toJson() => {'mean': mean, 'std': std};
  factory SignalStat.fromJson(Map<String, dynamic> j) =>
      SignalStat((j['mean'] as num).toDouble(), (j['std'] as num).toDouble());
}

Map<String, SignalStat?> computeStats(List<Map<String, double?>> rows) {
  final stats = <String, SignalStat?>{};
  for (final s in signals) {
    final values = <double>[
      for (final row in rows)
        if (row[s] != null) row[s]!
    ];
    if (values.length < minCalibrationReadings) {
      stats[s] = null;
      continue;
    }
    stats[s] = SignalStat(_mean(values), math.max(_stdev(values), minStd[s]!));
  }
  return stats;
}

// ------------------------------------------------------------
// Alert output
// ------------------------------------------------------------

class MlAlert {
  final String userId;
  final String timestamp;
  final String riskLevel; // 'normal' | 'caution' | 'alert'
  final String? reason;
  const MlAlert(this.userId, this.timestamp, this.riskLevel, this.reason);

  Map<String, dynamic> toJson() => {
        'user_id': userId,
        'timestamp': timestamp,
        'risk_level': riskLevel,
        'reason': reason,
      };

  @override
  String toString() => 'MlAlert($riskLevel, $reason)';
}

// ------------------------------------------------------------
// Wording helpers
// ------------------------------------------------------------

String _joinNames(List<String> ls) {
  final names = [ls[0], for (final l in ls.skip(1)) l[0].toLowerCase() + l.substring(1)];
  if (names.length == 1) return names[0];
  return '${names.sublist(0, names.length - 1).join(', ')} and ${names.last}';
}

String _plainSentence(List<String> sigs, String phrase) {
  final names = _joinNames([for (final s in sigs) plainLabels[s]!]);
  final verb = sigs.length == 1 ? 'is' : 'are';
  return '$names $verb $phrase.';
}

String _joinReason(List<String> parts, String style) =>
    style == 'plain' ? parts.join(' ') : parts.join('; ');

/// Entries sorted by value, highest first. Equal values keep their order
/// (Dart's List.sort is not stable, Python's sorted is).
List<MapEntry<String, double>> _byValueDesc(Map<String, double> m) {
  final entries = m.entries.toList();
  final order = {for (var i = 0; i < entries.length; i++) entries[i].key: i};
  entries.sort((a, b) {
    final c = b.value.compareTo(a.value);
    return c != 0 ? c : order[a.key]!.compareTo(order[b.key]!);
  });
  return entries;
}

// ------------------------------------------------------------
// Safety net
// ------------------------------------------------------------

/// Signals above their absolute safety limit: {signal: value}.
Map<String, double> safetyFindings(Reading reading, {double? weightKg}) {
  final sig = extractSignals(reading);
  final limits = safetyLimitsFor(weightKg);
  return {
    for (final s in signals)
      if (sig[s] != null && sig[s]! > limits[s]!) s: sig[s]!,
  };
}

List<String> _safetyParts(Map<String, double> findings, String style, double? weightKg) {
  final limits = safetyLimitsFor(weightKg);
  final parts = <String>[];
  findings.forEach((s, value) {
    if (style == 'plain') {
      parts.add('${plainLabels[s]} is very high (${_formatValue(s, value)}), above the safe limit.');
    } else {
      parts.add('${labels[s]} ${_formatValue(s, value)} above safe limit ${_formatValue(s, limits[s]!)}');
    }
  });
  return parts;
}

/// Alert using ONLY the safety limits (used while a baseline is learned).
MlAlert safetyCheck(Reading reading, {String style = 'plain', double? weightKg}) {
  final findings = safetyFindings(reading, weightKg: weightKg);
  String level;
  String? reason;
  if (findings.isEmpty) {
    level = 'normal';
    reason = null;
  } else {
    final parts = _safetyParts(findings, style, weightKg);
    if (style == 'plain') parts.add(alertAdvice);
    level = 'alert';
    reason = _joinReason(parts, style);
  }
  return MlAlert(reading['user_id'] as String, reading['timestamp'] as String, level, reason);
}

// ------------------------------------------------------------
// Baseline
// ------------------------------------------------------------

/// One user's learned 'normal' (mean + std per signal).
class PersonalBaseline {
  final String userId;
  final Map<String, SignalStat?> stats;
  final int nUsed;
  final int nTotal;
  double? weightKg;

  PersonalBaseline(this.userId, this.stats, this.nUsed, this.nTotal, [this.weightKg]);

  /// Learn a baseline from calibration-phase readings (two passes: spikes
  /// with |z| >= trimZ are dropped and the stats are recomputed).
  factory PersonalBaseline.calibrate(String userId, List<Reading> readings,
      {double trimZ = 3.0, double? weightKg}) {
    if (readings.length < minCalibrationReadings) {
      throw ArgumentError('Need at least $minCalibrationReadings readings to '
          'calibrate, got ${readings.length}');
    }
    final rows = [for (final r in readings) extractSignals(r, weightKg: weightKg)];
    final firstPass = computeStats(rows);

    var clean = [
      for (final row in rows)
        if (signals.every((s) =>
            firstPass[s] == null ||
            row[s] == null ||
            (row[s]! - firstPass[s]!.mean).abs() / firstPass[s]!.std < trimZ))
          row
    ];
    if (clean.length < minCalibrationReadings) clean = rows;

    return PersonalBaseline(userId, computeStats(clean), clean.length, rows.length, weightKg);
  }

  /// Change the body weight without relearning: the stored pressure numbers
  /// are rescaled so the same raw readings score the same; only the
  /// weight-based safety limits change.
  void setWeight(double? newWeightKg) {
    final ratio = weightScale(weightKg) / weightScale(newWeightKg);
    for (final s in pressureSignals) {
      final st = stats[s];
      if (st != null) stats[s] = SignalStat(st.mean * ratio, st.std * ratio);
    }
    weightKg = newWeightKg;
  }

  Map<String, dynamic> toJson() => {
        'user_id': userId,
        'n_used': nUsed,
        'n_total': nTotal,
        'weight_kg': weightKg,
        'stats': {for (final e in stats.entries) e.key: e.value?.toJson()},
      };

  factory PersonalBaseline.fromJson(Map<String, dynamic> j) {
    final raw = (j['stats'] as Map).cast<String, dynamic>();
    return PersonalBaseline(
      j['user_id'] as String,
      {
        for (final e in raw.entries)
          e.key: e.value == null ? null : SignalStat.fromJson((e.value as Map).cast<String, dynamic>())
      },
      j['n_used'] as int,
      j['n_total'] as int,
      _toDouble(j['weight_kg']),
    );
  }
}

// ------------------------------------------------------------
// Detector
// ------------------------------------------------------------

/// Live phase: one per user, fed readings in order (it tracks how long the
/// user has been standing).
class RiskDetector {
  final PersonalBaseline baseline;
  final String style; // 'technical' or 'plain'
  final int sampleSecs;
  late final int prolongedAfter;
  int standingStreak = 0;

  RiskDetector(this.baseline, {this.style = 'technical', int sampleSeconds = 30})
      : sampleSecs = sampleSeconds {
    if (style != 'technical' && style != 'plain') {
      throw ArgumentError("style must be 'technical' or 'plain'");
    }
    prolongedAfter = math.max(1, (prolongedStandingSeconds / sampleSeconds).ceil());
  }

  Map<String, double> zScores(Reading reading) {
    final sig = extractSignals(reading, weightKg: baseline.weightKg);
    final z = <String, double>{};
    for (final s in signals) {
      final st = baseline.stats[s];
      if (sig[s] != null && st != null) {
        z[s] = (sig[s]! - st.mean) / st.std;
      }
    }
    return z;
  }

  MlAlert evaluate(Reading reading) {
    final z = zScores(reading);

    if (reading['motion_state'] == 'standing') {
      standingStreak += 1;
    } else {
      standingStreak = 0;
    }
    final prolonged = standingStreak >= prolongedAfter;

    // Only HIGH readings are risky.
    final elevated = {
      for (final e in z.entries)
        if (e.value >= cautionZ) e.key: e.value
    };
    final weight = baseline.weightKg;
    final safety = safetyFindings(reading, weightKg: weight);

    var personalLevel = 'normal';
    final pressureElevated = elevated.keys.any(pressureSignals.contains);
    if (elevated.isNotEmpty) {
      final top = elevated.values.reduce(math.max);
      // A single signal alone never triggers an alert: it needs a second
      // elevated signal, or high pressure combined with prolonged standing.
      final corroborated = elevated.length >= 2 || (prolonged && pressureElevated);
      personalLevel = (top >= alertZ && corroborated) ? 'alert' : 'caution';
    }

    // The safety net can only raise the level.
    final level = safety.isNotEmpty ? 'alert' : personalLevel;

    String? reason;
    if (level == 'normal') {
      reason = null;
    } else if (style == 'technical') {
      final parts = _safetyParts(safety, 'technical', weight);
      for (final e in _byValueDesc(elevated)) {
        parts.add('${labels[e.key]} ${formatOneDecimal(e.value)} SD above personal baseline');
      }
      if (elevated.isNotEmpty && prolonged && pressureElevated) {
        final minutes = standingStreak * sampleSecs / 60;
        parts.add('standing for ~${pyRound(minutes)} min');
      }
      reason = _joinReason(parts, 'technical');
    } else {
      final parts = _safetyParts(safety, 'plain', weight);
      final rest = {
        for (final e in elevated.entries)
          if (!safety.containsKey(e.key)) e.key: e.value
      };
      final sorted = _byValueDesc(rest);
      final strong = [for (final e in sorted) if (e.value >= alertZ) e.key];
      final mild = [for (final e in sorted) if (e.value < alertZ) e.key];
      if (strong.isNotEmpty) parts.add(_plainSentence(strong, 'well above your usual'));
      if (mild.isNotEmpty) parts.add(_plainSentence(mild, 'above your usual'));
      if (elevated.isNotEmpty && prolonged && pressureElevated) {
        final minutes = standingStreak * sampleSecs / 60;
        parts.add('You have been standing for about ${pyRound(minutes)} min.');
      }
      if (level == 'alert') parts.add(alertAdvice);
      reason = _joinReason(parts, 'plain');
    }

    return MlAlert(reading['user_id'] as String, reading['timestamp'] as String, level, reason);
  }
}

// ------------------------------------------------------------
// Windows (readings that arrive faster than every 30 s)
// ------------------------------------------------------------

int _epochMillis(String ts) {
  final timePart = ts.contains('T') ? ts.substring(ts.indexOf('T') + 1) : '';
  final hasZone = timePart.endsWith('Z') || timePart.contains('+') || timePart.contains('-');
  return DateTime.parse(hasZone ? ts : '${ts}Z').millisecondsSinceEpoch;
}

/// Which fixed time window (aligned to the clock) this reading falls in.
int windowId(Reading reading, int windowSeconds) {
  final ts = reading['timestamp'];
  if (ts == null) throw ArgumentError('Windowing needs a timestamp on every reading');
  return ((_epochMillis(ts as String) / 1000.0) / windowSeconds).floor();
}

/// One reading that stands for several: mean of each signal (nulls skipped),
/// the most common motion state (a tie goes to the most recent), and the
/// last timestamp.
Reading summarizeWindow(List<Reading> readings) {
  double? meanOf(List<double?> values) {
    final v = [for (final x in values) if (x != null) x];
    if (v.isEmpty) return null;
    return v.length == 1 ? v[0] : _mean(v);
  }

  final sigs = [for (final r in readings) extractSignals(r)];
  final counts = <dynamic, int>{};
  for (final r in readings) {
    counts[r['motion_state']] = (counts[r['motion_state']] ?? 0) + 1;
  }
  final top = counts.values.reduce(math.max);
  dynamic motion;
  for (final r in readings.reversed) {
    if (counts[r['motion_state']] == top) {
      motion = r['motion_state'];
      break;
    }
  }
  final last = readings.last;
  return {
    'device_id': last['device_id'],
    'user_id': last['user_id'],
    'timestamp': last['timestamp'],
    'pressure': {for (final s in pressureSignals) s: meanOf([for (final x in sigs) x[s]])},
    'temperature_celsius': meanOf([for (final x in sigs) x['temperature']]),
    'motion_state': motion,
    'battery_percent': last['battery_percent'],
    'readings_in_window': readings.length,
  };
}

/// Group one nurse's readings (in time order) into fixed windows.
List<Reading> aggregateWindows(List<Reading> readings, {int windowSeconds = sampleSeconds}) {
  final windows = <Reading>[];
  var current = <Reading>[];
  int? currentId;
  for (final r in readings) {
    final wid = windowId(r, windowSeconds);
    if (current.isNotEmpty && wid != currentId) {
      windows.add(summarizeWindow(current));
      current = [];
    }
    currentId = wid;
    current.add(r);
  }
  if (current.isNotEmpty) windows.add(summarizeWindow(current));
  return windows;
}

// ------------------------------------------------------------
// Live scoring: one reading at a time
// ------------------------------------------------------------

class LearningStatus {
  final String state; // 'ready' | 'learning'
  final int readings;
  final int needed;
  const LearningStatus(this.state, this.readings, this.needed);

  bool get isReady => state == 'ready';

  Map<String, dynamic> toJson() => {'state': state, 'readings': readings, 'needed': needed};
}

class _WindowState {
  int? id;
  List<Reading> readings = [];
  MlAlert? alert;
}

/// Scores readings as they arrive, for any number of users.
///
/// For each user_id it collects the first `calibrationReadings` samples,
/// learns the baseline, then scores every sample against it. While a
/// baseline is being learned, samples are 'normal' (reason null) EXCEPT
/// samples above the safety limits, which are always alerts.
///
/// windowSeconds == null: every reading is one sample (readings should
/// arrive about every 30 s).
/// windowSeconds == 10 (or 30...): readings are grouped into windows and the
/// window average is scored. A window is scored when the next one starts,
/// so processReading returns the alert of the last COMPLETED window,
/// stamped with the current reading's timestamp. Call flush(userId) to
/// score the window still being filled.
class LiveScorer {
  final String style;
  final int? windowSeconds;
  final int sampleSecs;
  final int calibrationReadings;
  final Map<String, double> weights;

  final Map<String, RiskDetector> _detectors = {};
  final Map<String, List<Reading>> _buffers = {};
  final Map<String, _WindowState> _windows = {};

  LiveScorer({
    this.style = 'plain',
    int? calibrationReadings,
    this.windowSeconds,
    int? sampleSeconds,
    Map<String, double>? weights,
  })  : sampleSecs = sampleSeconds ?? windowSeconds ?? 30,
        weights = Map.of(weights ?? const {}),
        calibrationReadings = math.max(
            calibrationReadings ?? pyRound(calibrationSeconds / (sampleSeconds ?? windowSeconds ?? 30)),
            minCalibrationReadings);

  /// Set (or change) a user's body weight in kg; it scales her safety limits.
  void setWeight(String userId, double weightKg) {
    weights[userId] = weightKg;
    _detectors[userId]?.baseline.setWeight(weightKg);
  }

  RiskDetector _makeDetector(PersonalBaseline b) =>
      RiskDetector(b, style: style, sampleSeconds: sampleSecs);

  LearningStatus status(String userId) {
    if (_detectors.containsKey(userId)) {
      return LearningStatus('ready', calibrationReadings, calibrationReadings);
    }
    return LearningStatus('learning', _buffers[userId]?.length ?? 0, calibrationReadings);
  }

  /// Forget this user's baseline so it is learned again.
  void reset(String userId) {
    _detectors.remove(userId);
    _buffers.remove(userId);
    _windows.remove(userId);
  }

  /// The learned baseline as a JSON map (to save it yourself), or null.
  Map<String, dynamic>? exportBaseline(String userId) => _detectors[userId]?.baseline.toJson();

  /// Load a baseline saved earlier with exportBaseline.
  void importBaseline(Map<String, dynamic> json) {
    final b = PersonalBaseline.fromJson(json);
    final w = weights[b.userId];
    if (w != null && w != b.weightKg) b.setWeight(w);
    _detectors[b.userId] = _makeDetector(b);
    _buffers.remove(b.userId);
  }

  MlAlert _scoreSample(Reading sample) {
    final userId = sample['user_id'] as String;
    final detector = _detectors[userId];
    if (detector != null) return detector.evaluate(sample);

    final buffer = _buffers.putIfAbsent(userId, () => []);
    buffer.add(sample);
    if (buffer.length >= calibrationReadings) {
      final baseline = PersonalBaseline.calibrate(userId, buffer, weightKg: weights[userId]);
      _detectors[userId] = _makeDetector(baseline);
      _buffers.remove(userId);
    }
    return safetyCheck(sample, style: style, weightKg: weights[userId]);
  }

  MlAlert? _finishWindow(String userId) {
    final w = _windows[userId];
    if (w == null || w.readings.isEmpty) return null;
    w.alert = _scoreSample(summarizeWindow(w.readings));
    w.readings = [];
    w.id = null;
    return w.alert;
  }

  /// Score the window still being filled (use at the end of a recording).
  MlAlert? flush(String userId) => _finishWindow(userId);

  /// Returns the alert for this reading.
  MlAlert processReading(Reading reading) {
    if (windowSeconds == null) return _scoreSample(reading);

    final userId = reading['user_id'] as String;
    final w = _windows.putIfAbsent(userId, () => _WindowState());
    final wid = windowId(reading, windowSeconds!);
    if (w.id != null && wid != w.id) _finishWindow(userId);
    w.id = wid;
    w.readings.add(reading);

    final alert = w.alert;
    return MlAlert(userId, reading['timestamp'] as String,
        alert?.riskLevel ?? 'normal', alert?.reason);
  }
}

/// Score a saved recording of ONE person (readings in time order, any rate).
/// The first `calibrationWindows` windows teach the baseline (default
/// 1800 / windowSeconds). Returns one alert per window.
List<MlAlert> scoreRecording(
  List<Reading> readings, {
  int windowSeconds = sampleSeconds,
  int? calibrationWindows,
  String style = 'plain',
  double? weightKg,
}) {
  if (readings.map((r) => r['user_id']).toSet().length > 1) {
    throw ArgumentError('scoreRecording takes one nurse at a time');
  }
  final samples = aggregateWindows(readings, windowSeconds: windowSeconds);
  final scorer = LiveScorer(
    style: style,
    calibrationReadings: calibrationWindows,
    sampleSeconds: windowSeconds,
    weights: weightKg != null ? {samples.first['user_id'] as String: weightKg} : null,
  );
  return [for (final s in samples) scorer.processReading(s)];
}
