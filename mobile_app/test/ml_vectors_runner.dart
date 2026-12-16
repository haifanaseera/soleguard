// Replays ml_vectors.json (made by make_dart_vectors.py from the real Python
// model) through the Dart port and reports every difference.
//
//   dart run test/ml_vectors_runner.dart [path/to/ml_vectors.json]
//
// Pure Dart, no packages. test/soleguard_ml_test.dart calls the same code.

import 'dart:convert';
import 'dart:io';

import '../lib/ml/soleguard_ml.dart';

/// Numbers match within 1e-9 (the two languages may differ in the last bit);
/// strings, nulls and booleans must match exactly.
void _compare(dynamic expected, dynamic actual, String path, List<String> out) {
  if (expected == null || actual == null) {
    if (expected != actual) out.add('$path: expected $expected, got $actual');
    return;
  }
  if (expected is num && actual is num) {
    final e = expected.toDouble(), a = actual.toDouble();
    final tol = 1e-9 * (e.abs() > 1 ? e.abs() : 1);
    if ((e - a).abs() > tol) out.add('$path: expected $e, got $a');
    return;
  }
  if (expected is Map && actual is Map) {
    for (final k in expected.keys) {
      if (!actual.containsKey(k)) {
        out.add('$path.$k: missing in Dart result');
      } else {
        _compare(expected[k], actual[k], '$path.$k', out);
      }
    }
    for (final k in actual.keys) {
      if (!expected.containsKey(k)) out.add('$path.$k: unexpected extra key in Dart result');
    }
    return;
  }
  if (expected is List && actual is List) {
    if (expected.length != actual.length) {
      out.add('$path: expected ${expected.length} items, got ${actual.length}');
      return;
    }
    for (var i = 0; i < expected.length; i++) {
      _compare(expected[i], actual[i], '$path[$i]', out);
    }
    return;
  }
  if (expected != actual) out.add('$path: expected ${jsonEncode(expected)}, got ${jsonEncode(actual)}');
}

List<Reading> _readings(dynamic list) =>
    [for (final r in list as List) (r as Map).cast<String, dynamic>()];

double? _w(dynamic v) => v == null ? null : (v as num).toDouble();

Map<String, dynamic>? _alertJson(MlAlert? a) => a?.toJson();

/// Runs one case; returns the differences found (empty = pass).
List<String> runCase(Map<String, dynamic> c, Map<String, dynamic> datasets) {
  final out = <String>[];
  final input = (c['input'] as Map).cast<String, dynamic>();
  final exp = (c['expected'] as Map).cast<String, dynamic>();

  List<Reading> data(Map<String, dynamic> inp) =>
      inp.containsKey('dataset') ? _readings(datasets[inp['dataset']]) : _readings(inp['readings']);

  switch (c['kind']) {
    case 'weight':
      final ws = (input['weights'] as List).map(_w).toList();
      _compare(exp['scale'], [for (final w in ws) weightScale(w)], 'scale', out);
      _compare(exp['category'], [for (final w in ws) (w == null || w == 0) ? null : weightCategory(w)],
          'category', out);
      _compare(exp['limits'], [for (final w in ws) safetyLimitsFor(w)], 'limits', out);
      break;

    case 'format':
      final vals = (input['values'] as List).map((v) => (v as num).toDouble()).toList();
      _compare(exp['text'], [for (final v in vals) formatOneDecimal(v)], 'text', out);
      break;

    case 'baseline':
      final b = PersonalBaseline.calibrate('NURSE-A', _readings(input['readings']),
          weightKg: _w(input['weight_kg']));
      _compare(exp['stats'], {for (final e in b.stats.entries) e.key: e.value?.toJson()}, 'stats', out);
      _compare(exp['n_used'], b.nUsed, 'n_used', out);
      _compare(exp['n_total'], b.nTotal, 'n_total', out);
      _compare(exp['weight_kg'], b.weightKg, 'weight_kg', out);
      break;

    case 'detector':
      final w = _w(input['weight_kg']);
      final b = PersonalBaseline.calibrate('NURSE-A', _readings(input['calibration']), weightKg: w);
      final det = RiskDetector(b,
          style: input['style'] as String, sampleSeconds: input['sample_seconds'] as int);
      final seq = _readings(input['sequence']);
      final zs = <dynamic>[], alerts = <dynamic>[];
      for (final r in seq) {
        zs.add(det.zScores(r));
        alerts.add(det.evaluate(r).toJson());
      }
      _compare(exp['z_scores'], zs, 'z_scores', out);
      _compare(exp['alerts'], alerts, 'alerts', out);
      break;

    case 'safety_check':
      final r = (input['reading'] as Map).cast<String, dynamic>();
      final w = _w(input['weight_kg']);
      _compare(exp['alert'], safetyCheck(r, style: input['style'] as String, weightKg: w).toJson(), 'alert', out);
      _compare(exp['findings'], safetyFindings(r, weightKg: w), 'findings', out);
      break;

    case 'windows':
      final ws = aggregateWindows(_readings(input['readings']), windowSeconds: input['window_seconds'] as int);
      _compare(exp['windows'], ws, 'windows', out);
      break;

    case 'score_recording':
      final alerts = scoreRecording(data(input),
          windowSeconds: input['window_seconds'] as int,
          calibrationWindows: input['calibration_windows'] as int?,
          style: input['style'] as String,
          weightKg: _w(input['weight_kg']));
      _compare(exp['alerts'], [for (final a in alerts) a.toJson()], 'alerts', out);
      break;

    case 'scorer':
      final cfg = (input['config'] as Map).cast<String, dynamic>();
      final weights = cfg['weights'] == null
          ? null
          : {for (final e in (cfg['weights'] as Map).entries) e.key as String: (e.value as num).toDouble()};
      final sc = LiveScorer(
        style: (cfg['style'] as String?) ?? 'plain',
        calibrationReadings: cfg['calibration_readings'] as int?,
        windowSeconds: cfg['window_seconds'] as int?,
        sampleSeconds: cfg['sample_seconds'] as int?,
        weights: weights,
      );
      final results = <dynamic>[];
      for (final raw in input['ops'] as List) {
        final op = raw as List;
        switch (op[0]) {
          case 'stream':
            final all = _readings(datasets[op[1]]);
            for (final r in all.sublist(op[2] as int, op[3] as int)) {
              results.add(sc.processReading(r).toJson());
            }
            break;
          case 'reading':
            results.add(sc.processReading((op[1] as Map).cast<String, dynamic>()).toJson());
            break;
          case 'status':
            results.add(sc.status(op[1] as String).toJson());
            break;
          case 'flush':
            results.add(_alertJson(sc.flush(op[1] as String)));
            break;
          case 'set_weight':
            sc.setWeight(op[1] as String, (op[2] as num).toDouble());
            results.add(null);
            break;
          case 'reset':
            sc.reset(op[1] as String);
            results.add(null);
            break;
          default:
            out.add('unknown op ${op[0]}');
        }
      }
      _compare(exp['results'], results, 'results', out);
      break;

    default:
      out.add('unknown case kind ${c['kind']}');
  }
  return out;
}

/// Runs every case. Returns {case name: differences} for the failing ones.
Map<String, List<String>> runAll(Map<String, dynamic> vectors) {
  final datasets = (vectors['datasets'] as Map?)?.cast<String, dynamic>() ?? {};
  final failures = <String, List<String>>{};
  for (final raw in vectors['cases'] as List) {
    final c = (raw as Map).cast<String, dynamic>();
    List<String> diffs;
    try {
      diffs = runCase(c, datasets);
    } catch (e, st) {
      diffs = ['threw $e\n$st'];
    }
    if (diffs.isNotEmpty) failures[c['name'] as String] = diffs;
  }
  return failures;
}

void main(List<String> args) {
  final path = args.isNotEmpty ? args.first : 'test/ml_vectors.json';
  final vectors = jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
  final cases = vectors['cases'] as List;
  final failures = runAll(vectors);
  for (final c in cases) {
    final name = (c as Map)['name'] as String;
    final bad = failures[name];
    stdout.writeln('${bad == null ? 'PASS' : 'FAIL'}  $name');
    if (bad != null) {
      for (final d in bad.take(6)) {
        stdout.writeln('        $d');
      }
      if (bad.length > 6) stdout.writeln('        ... and ${bad.length - 6} more');
    }
  }
  stdout.writeln('\n${cases.length - failures.length} of ${cases.length} cases match the Python model.');
  exit(failures.isEmpty ? 0 : 1);
}
