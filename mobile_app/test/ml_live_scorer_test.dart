// Checks the app-facing layer (lib/services/ml_live_scorer.dart) against the
// Python model's answers.
//
//   flutter test test/ml_live_scorer_test.dart
//   # or, without Flutter:  dart run test/ml_live_scorer_runner.dart

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'ml_live_scorer_runner.dart' show runAdapterCase, runExtraChecks;

void main() {
  final vectors = jsonDecode(File('test/ml_vectors.json').readAsStringSync()) as Map<String, dynamic>;
  final datasets = (vectors['datasets'] as Map).cast<String, dynamic>();

  group('MlLiveScorer gives the same alerts as the Python model', () {
    for (final raw in vectors['cases'] as List) {
      final c = (raw as Map).cast<String, dynamic>();
      if (!(c['name'] as String).startsWith('ADAPTER')) continue;
      test(c['name'] as String, () {
        final diffs = runAdapterCase(c, datasets);
        expect(diffs, isEmpty, reason: diffs.take(6).join('\n'));
      });
    }
  });

  test('reason text, learning text and weight changes', () {
    final diffs = runExtraChecks(datasets);
    expect(diffs, isEmpty, reason: diffs.join('\n'));
  });
}
