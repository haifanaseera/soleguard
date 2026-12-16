import 'package:flutter_test/flutter_test.dart';
import 'package:soleguard_mobile/models/alert.dart';
import 'package:soleguard_mobile/models/sensor_reading.dart';

/// Tests for the body-weight scaling of the simple pressure limits.
/// Run with:  flutter test test/weight_test.dart

SensorReading _reading({
  double heel = 40,
  double midfoot = 18,
  double toe = 30,
  double? temp = 34,
}) =>
    SensorReading.fromJson({
      'device_id': 'INSOLE-001',
      'user_id': 'NURSE-01',
      'timestamp': '2026-10-08T07:00:00',
      'pressure': {'heel': heel, 'midfoot': midfoot, 'toe': toe},
      'temperature_celsius': temp,
      'motion_state': 'walking',
      'battery_percent': null,
    });

RiskLevel _level(SensorReading r, {double? weightKg}) =>
    RiskAlert.evaluate([r], 0, weightKg: weightKg).riskLevel;

void main() {
  group('weightFactor', () {
    test('no weight, or the reference weight, means no scaling', () {
      expect(RiskThresholds.weightFactor(null), 1.0);
      expect(RiskThresholds.weightFactor(70), 1.0);
      expect(RiskThresholds.weightFactor(0), 1.0);
      expect(RiskThresholds.weightFactor(-5), 1.0);
    });

    test('scales in proportion to weight', () {
      expect(RiskThresholds.weightFactor(105), closeTo(1.5, 1e-9));
      expect(RiskThresholds.weightFactor(56), closeTo(0.8, 1e-9));
    });

    test('is clamped so a typing mistake cannot switch the limits off', () {
      expect(RiskThresholds.weightFactor(700), 1.8);
      expect(RiskThresholds.weightFactor(5), 0.5);
    });
  });

  group('weightCategory', () {
    test('uses the ranges of the simulated cohort', () {
      expect(RiskThresholds.weightCategory(55), 'Light');
      expect(RiskThresholds.weightCategory(62), 'Light');
      expect(RiskThresholds.weightCategory(63), 'Medium');
      expect(RiskThresholds.weightCategory(70), 'Medium');
      expect(RiskThresholds.weightCategory(71), 'Medium');
      expect(RiskThresholds.weightCategory(72), 'Heavy');
      expect(RiskThresholds.weightCategory(80), 'Heavy');
    });
  });

  group('risk rules with weight', () {
    final heavyPress = _reading(heel: 92); // heel 92 

    test('without a weight the original limits apply (heel 92 is a caution)', () {
      expect(_level(heavyPress), RiskLevel.caution);
      expect(_level(heavyPress, weightKg: 70), RiskLevel.caution);
    });

    test('the same reading is normal for a heavier nurse', () {
      // 105 kg: heel caution limit becomes 90 x 1.5 = 135.
      expect(_level(heavyPress, weightKg: 105), RiskLevel.normal);
    });

    test('the same reading is an alert for a lighter nurse', () {
      // 50 kg: factor 0.714, heel alert limit becomes 95 x 0.714 = 68.
      expect(_level(heavyPress, weightKg: 50), RiskLevel.alert);
    });

    test('temperature limits are not scaled by weight', () {
      final hot = _reading(temp: 37.8);
      expect(_level(hot, weightKg: 70), RiskLevel.alert);
      expect(_level(hot, weightKg: 105), RiskLevel.alert);
    });

    test('midfoot and toe limits scale too', () {
      final r = _reading(midfoot: 78, toe: 80); // both over the 70 kg caution limits
      expect(_level(r, weightKg: 70), RiskLevel.caution);
      expect(_level(r, weightKg: 105), RiskLevel.normal);
    });
  });
}
