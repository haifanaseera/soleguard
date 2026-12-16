// Checks lib/services/ml_live_scorer.dart (the layer between the Live tab and
// the risk model) against the real Python model.
//
//   dart run test/ml_live_scorer_runner.dart
//
// Pure Dart, no packages. test/ml_live_scorer_test.dart calls the same code.
// The 'ADAPTER ...' scenarios in test/ml_vectors.json hold the answers the
// Python model gave for the same readings.

import 'dart:convert';
import 'dart:io';

import '../lib/models/alert.dart';
import '../lib/models/sensor_reading.dart';
import '../lib/services/ml_live_scorer.dart';

List<SensorReading> _readings(dynamic list) => [
      for (final r in list as List) SensorReading.fromJson((r as Map).cast<String, dynamic>())
    ];

/// Replays one 'ADAPTER ...' scenario through [MlLiveScorer]; returns the differences.
List<String> runAdapterCase(Map<String, dynamic> c, Map<String, dynamic> datasets) {
  final out = <String>[];
  final cfg = (c['input']['config'] as Map).cast<String, dynamic>();
  final replay = cfg['window_seconds'] == null;
  final weight = ((cfg['weights'] as Map)['NURSE-A'] as num).toDouble();
  final scorer = MlLiveScorer(
    weightKg: weight,
    replay: replay,
    learningSeconds: replay ? 0 : (cfg['calibration_readings'] as int) * MlLiveScorer.windowSeconds,
  );
  final expected = c['expected']['results'] as List;
  var k = 0; // index into expected results
  ScoreResult? last;
  SensorReading? lastReading;

  void checkAlert(RiskAlert got, Map exp, String where) {
    if (riskLevelToString(got.riskLevel) != exp['risk_level']) {
      out.add('$where: level ${riskLevelToString(got.riskLevel)}, expected ${exp['risk_level']}');
    }
    if (got.reason != exp['reason']) {
      out.add('$where: reason "${got.reason}", expected "${exp['reason']}"');
    }
  }

  for (final raw in c['input']['ops'] as List) {
    final op = raw as List;
    switch (op[0]) {
      case 'stream':
        final all = _readings(datasets[op[1]]);
        for (final r in all.sublist(op[2] as int, op[3] as int)) {
          last = scorer.score(r);
          lastReading = r;
          final exp = (expected[k] as Map);
          checkAlert(last.alert, exp, 'reading #$k');
          if (last.alert.userId != exp['user_id']) out.add('reading #$k: wrong user');
          if (last.alert.timestamp != r.timestamp) out.add('reading #$k: timestamp changed');
          k++;
          if (out.length > 8) return out;
        }
        break;
      case 'status':
        final exp = (expected[k] as Map).cast<String, dynamic>();
        final needed = exp['needed'] as int;
        if (scorer.learningNeeded != needed) {
          out.add('status #$k: needs ${scorer.learningNeeded}, expected $needed');
        }
        final want = exp['state'] == 'ready' ? null : (exp['readings'] as int) / needed;
        final got = last == null ? want : last.learningProgress; // nothing scored yet
        if (want != got) out.add('status #$k: progress $got, expected $want');
        final label = scorer.learningLabel('NURSE-A');
        if ((exp['state'] == 'ready') != (label == null)) {
          out.add('status #$k: learning label "$label" disagrees with state ${exp['state']}');
        }
        k++;
        break;
      case 'flush':
        // The adapter has no flush (the live screen never ends a window early).
        k++;
        break;
      default:
        out.add('unknown op ${op[0]}');
    }
  }
  if (lastReading == null) out.add('scenario had no readings');
  return out;
}

/// Checks that do not need Python's answers.
List<String> runExtraChecks(Map<String, dynamic> datasets) {
  final out = <String>[];
  final shift = _readings(datasets['shift']);

  // 1. Reason text can be read by the app (zone word + number before "SD").
  final a = MlLiveScorer(weightKg: 70, learningSeconds: 300, replay: false);
  RiskAlert? firstFlag;
  for (final r in shift) {
    final res = a.score(r);
    if (firstFlag == null && res.alert.isFlagged && res.learningProgress == null) firstFlag = res.alert;
  }
  if (firstFlag == null) {
    out.add('no alert found in the raised part of the shift');
  } else {
    final text = firstFlag.reason ?? '';
    if (!text.contains(' SD above personal baseline')) out.add('reason not in app format: "$text"');
    final sd = [for (final z in ['heel', 'midfoot', 'toe', 'temperature']) firstFlag.sdFor(z)]
        .whereType<double>()
        .fold<double?>(null, (a, b) => a ?? b);
    if (sd == null) out.add('app cannot read an SD value from: "$text"');
  }

  // 2. Learning text and progress at the start.
  final b = MlLiveScorer(weightKg: 70, learningSeconds: 300);
  if (b.learningNeeded != 30) out.add('300 s should need 30 windows, got ${b.learningNeeded}');
  final first = b.score(shift[0]);
  if (first.learningProgress != 0.0) out.add('progress at the first reading should be 0');
  if (first.alert.riskLevel != RiskLevel.normal) out.add('first reading should be normal');
  if (b.learningLabel('NURSE-A') != 'Learning your normal: 0:00 of 5:00') {
    out.add('label at start: ${b.learningLabel('NURSE-A')}');
  }
  for (final r in shift.sublist(1, 41)) {
    b.score(r);
  }
  if (b.learningLabel('NURSE-A') != 'Learning your normal: 0:40 of 5:00') {
    out.add('label after 41 readings: ${b.learningLabel('NURSE-A')}');
  }

  // 3. Asking for less than the minimum still gives the model's 10-window minimum.
  if (MlLiveScorer(weightKg: 70, learningSeconds: 30).learningNeeded != 10) {
    out.add('learning shorter than 10 windows should be raised to 10');
  }

  // 4. A new weight does not restart the learning and changes the safety limits.
  final w = MlLiveScorer(weightKg: 70, learningSeconds: 100);
  for (final r in shift.sublist(0, 130)) {
    w.score(r);
  }
  if (w.learningLabel('NURSE-A') != null) out.add('baseline should be ready after 130 s');
  w.weightKg = 55;
  if (w.learningLabel('NURSE-A') != null) out.add('changing weight restarted the learning');
  final heavyRead = SensorReading(
    deviceId: 'INSOLE-001',
    userId: 'NURSE-A',
    timestamp: shift[130].timestamp.add(const Duration(seconds: 30)),
    pressure: PressureReading(heel: 70, midfoot: 18, toe: 30),
    temperatureCelsius: 33,
    motionState: 'walking',
    batteryPercent: null,
  );
  // Two more windows so the heavy reading's window is scored.
  final next = heavyRead.timestamp.add(const Duration(seconds: 25));
  final r2 = SensorReading(
    deviceId: 'INSOLE-001', userId: 'NURSE-A', timestamp: next,
    pressure: PressureReading(heel: 40, midfoot: 18, toe: 30),
    temperatureCelsius: 33, motionState: 'walking', batteryPercent: null);
  w.score(heavyRead);
  final res = w.score(r2);
  if (!(res.alert.reason ?? '').contains('above safe limit')) {
    out.add('55 kg limit not applied after weight change: ${res.alert.reason}');
  }
  return out;
}

int main(List<String> args) {
  final path = args.isNotEmpty ? args[0] : 'test/ml_vectors.json';
  final vectors = jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
  final datasets = (vectors['datasets'] as Map).cast<String, dynamic>();
  var failed = 0, total = 0;
  for (final raw in vectors['cases'] as List) {
    final c = (raw as Map).cast<String, dynamic>();
    if (!(c['name'] as String).startsWith('ADAPTER')) continue;
    total++;
    final diffs = runAdapterCase(c, datasets);
    print('${diffs.isEmpty ? 'PASS' : 'FAIL'}  ${c['name']}');
    for (final d in diffs.take(6)) {
      print('        $d');
    }
    if (diffs.isNotEmpty) failed++;
  }
  total++;
  final extra = runExtraChecks(datasets);
  print('${extra.isEmpty ? 'PASS' : 'FAIL'}  adapter extra checks');
  for (final d in extra) {
    print('        $d');
  }
  if (extra.isNotEmpty) failed++;
  print('\n${total - failed} of $total adapter checks pass.');
  return failed == 0 ? 0 : 1;
}
