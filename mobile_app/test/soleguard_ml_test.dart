// Checks the Dart port of the risk model against the real Python model.
//
//   flutter test test/soleguard_ml_test.dart
//
// test/ml_vectors.json is made by ml_personalisation/make_dart_vectors.py:
// it holds inputs and the answers the Python model gave. Each case below
// replays one scenario through the Dart code and must match.
// (Without Flutter you can run the same checks with:
//   dart run test/ml_vectors_runner.dart)

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'ml_vectors_runner.dart' show runCase;

void main() {
  final vectors = jsonDecode(File('test/ml_vectors.json').readAsStringSync()) as Map<String, dynamic>;
  final datasets = (vectors['datasets'] as Map?)?.cast<String, dynamic>() ?? {};

  group('Dart risk model matches the Python model', () {
    for (final raw in vectors['cases'] as List) {
      final c = (raw as Map).cast<String, dynamic>();
      test(c['name'] as String, () {
        final diffs = runCase(c, datasets);
        expect(diffs, isEmpty, reason: diffs.take(6).join('\n'));
      });
    }
  });
}
