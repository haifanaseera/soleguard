import 'package:flutter_test/flutter_test.dart';
import 'package:soleguard_mobile/models/alert.dart';
import 'package:soleguard_mobile/models/sensor_reading.dart';
import 'package:soleguard_mobile/services/personal_baseline_scorer.dart';
import 'package:soleguard_mobile/services/shift_repository.dart';

/// Tests for the on-device ML scoring (a port of Person C's model).
/// Run with:  flutter test test/personal_baseline_scorer_test.dart

final DateTime _t0 = DateTime(2026, 1, 1, 12);
DateTime _at(int seconds) => _t0.add(Duration(seconds: seconds));

SensorReading _r(
  DateTime t, {
  double heel = 40,
  double midfoot = 18,
  double toe = 30,
  double? temp = 34,
  String motion = 'standing',
}) =>
    SensorReading.fromJson({
      'device_id': 'INSOLE-001',
      'user_id': 'NURSE-01',
      'timestamp': t.toIso8601String(),
      'pressure': {'heel': heel, 'midfoot': midfoot, 'toe': toe},
      'temperature_celsius': temp,
      'motion_state': motion,
      'battery_percent': null,
    });

/// Same reason text, with every number within 0.11 (rounding differences).
bool _sameReason(String? a, String? b) {
  if (a == null || b == null) return a == b;
  final number = RegExp(r'\d+(\.\d+)?');
  if (a.toLowerCase().replaceAll(number, '#') !=
      b.toLowerCase().replaceAll(number, '#')) {
    return false;
  }
  final na = number.allMatches(a).map((m) => double.parse(m.group(0)!)).toList();
  final nb = number.allMatches(b).map((m) => double.parse(m.group(0)!)).toList();
  for (var i = 0; i < na.length; i++) {
    if ((na[i] - nb[i]).abs() > 0.11) return false;
  }
  return true;
}

/// A 60 second baseline at one reading per second: heel alternates 40 and 50
/// (mean 45, sample SD 5.04). Optionally toe alternates 30 and 40.
void _learn(PersonalBaselineScorer scorer, {bool toe = false}) {
  for (var s = 0; s < 60; s++) {
    scorer.score(_r(
      _at(s),
      heel: s.isEven ? 40 : 50,
      toe: toe ? (s.isEven ? 30 : 40) : 30,
    ));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('reproduces the ML model on all 10 simulated nurses', () async {
    final nurses = await ShiftRepository.loadNurses();
    expect(nurses.length, 10);
    var compared = 0;
    for (final nurse in nurses) {
      final shift = await ShiftRepository.loadShift(nurse);
      // The recorded files hold the model's own alerts. The scorer gets the
      // nurse's weight, exactly like the app does.
      final scorer = PersonalBaselineScorer(weightKg: nurse.weightKg);
      for (var i = 0; i < shift.readings.length; i++) {
        final mine = scorer.score(shift.readings[i]).alert;
        final model = shift.alerts[i];
        final where = '${nurse.userId} reading ${i + 1}';
        expect(mine.riskLevel, model.riskLevel, reason: where);
        expect(
          _sameReason(mine.reason, model.reason),
          isTrue,
          reason: '$where: "${mine.reason}" vs "${model.reason}"',
        );
        compared++;
      }
    }
    expect(compared, 2000);
  });

  group('learning the baseline', () {
    test('progress goes from 0 to 1 and the level stays normal', () {
      final scorer = PersonalBaselineScorer(weightKg: 70, baselineSeconds: 60);
      final first = scorer.score(_r(_at(0)));
      final half = scorer.score(_r(_at(30)));
      expect(first.learning, isTrue);
      expect(first.learningProgress, 0.0);
      expect(half.learningProgress, 0.5);
      expect(first.alert.riskLevel, RiskLevel.normal);
      expect(half.alert.riskLevel, RiskLevel.normal);
    });

    test('a reading over a safety limit is still an alert while learning', () {
      final scorer = PersonalBaselineScorer(weightKg: 70, baselineSeconds: 60);
      final result = scorer.score(_r(_at(10), heel: 85));
      expect(result.alert.riskLevel, RiskLevel.alert);
      expect(result.alert.reason, 'heel pressure above the safety limit');
      expect(result.learning, isTrue);
    });

    test('learning is over after the baseline time', () {
      final scorer = PersonalBaselineScorer(weightKg: 70, baselineSeconds: 60);
      _learn(scorer);
      expect(scorer.score(_r(_at(60))).learning, isFalse);
    });
  });

  group('scoring against the baseline', () {
    test('2 SD or more above the baseline is a caution', () {
      final scorer = PersonalBaselineScorer(weightKg: 70, baselineSeconds: 60);
      _learn(scorer);
      final a = scorer.score(_r(_at(60), heel: 60)).alert;
      expect(a.riskLevel, RiskLevel.caution);
      expect(a.reason, 'heel pressure 3.0 SD above personal baseline');
    });

    test('one strong signal alone is only a caution', () {
      final scorer = PersonalBaselineScorer(weightKg: 70, baselineSeconds: 60);
      _learn(scorer);
      scorer.score(_r(_at(60), heel: 60));
      final a = scorer.score(_r(_at(61), heel: 70)).alert;
      expect(a.riskLevel, RiskLevel.caution);
      expect(a.reason, 'heel pressure 5.0 SD above personal baseline');
    });

    test('3 SD plus a second flagged signal is an alert, strongest first', () {
      final scorer = PersonalBaselineScorer(weightKg: 70, baselineSeconds: 60);
      _learn(scorer, toe: true);
      final a = scorer.score(_r(_at(60), heel: 62, toe: 55)).alert;
      expect(a.riskLevel, RiskLevel.alert);
      expect(
        a.reason,
        'toe pressure 4.0 SD above personal baseline; '
        'heel pressure 3.4 SD above personal baseline',
      );
    });

    test('a normal reading after the baseline stays normal', () {
      final scorer = PersonalBaselineScorer(weightKg: 70, baselineSeconds: 60);
      _learn(scorer);
      final a = scorer.score(_r(_at(60), heel: 47)).alert;
      expect(a.riskLevel, RiskLevel.normal);
      expect(a.reason, isNull);
    });
  });

  group('standing for a long time counts as a second signal', () {
    PersonalBaselineScorer learned30Minutes() {
      // The model's own timing: 60 readings, 30 seconds apart = 30 minutes.
      final scorer = PersonalBaselineScorer(weightKg: 70);
      for (var i = 0; i < 60; i++) {
        scorer.score(_r(_at(i * 30), heel: i.isEven ? 40 : 50));
      }
      return scorer;
    }

    test('while standing it becomes an alert and says so', () {
      final a = learned30Minutes().score(_r(_at(60 * 30), heel: 80)).alert;
      expect(a.riskLevel, RiskLevel.alert);
      expect(
        a.reason,
        'heel pressure 6.9 SD above personal baseline; standing for ~30 min',
      );
    });

    test('when walking it is only a caution', () {
      final a = learned30Minutes()
          .score(_r(_at(60 * 30), heel: 80, motion: 'walking'))
          .alert;
      expect(a.riskLevel, RiskLevel.caution);
      expect(a.reason, 'heel pressure 6.9 SD above personal baseline');
    });
  });

  group('body weight', () {
    test('the same pattern gives the same result for a heavier nurse', () {
      final light = PersonalBaselineScorer(weightKg: 70, baselineSeconds: 60);
      final heavy = PersonalBaselineScorer(weightKg: 105, baselineSeconds: 60);
      const f = 1.5; // 105 / 70
      for (var s = 0; s < 60; s++) {
        final heel = s.isEven ? 40.0 : 50.0;
        final toe = s.isEven ? 30.0 : 40.0;
        light.score(_r(_at(s), heel: heel, toe: toe));
        heavy.score(_r(_at(s), heel: heel * f, toe: toe * f, midfoot: 18 * f));
      }
      final a = light.score(_r(_at(60), heel: 62, toe: 55)).alert;
      final b = heavy
          .score(_r(_at(60), heel: 62 * f, toe: 55 * f, midfoot: 18 * f))
          .alert;
      expect(b.riskLevel, a.riskLevel);
      expect(b.reason, a.reason);
    });
  });

  group('live readings', () {
    test('a missing temperature does not break scoring', () {
      final scorer = PersonalBaselineScorer(weightKg: 70, baselineSeconds: 60);
      for (var s = 0; s < 60; s++) {
        scorer.score(_r(_at(s), temp: null, heel: s.isEven ? 40 : 50));
      }
      final a = scorer.score(_r(_at(60), temp: null, heel: 60)).alert;
      expect(a.riskLevel, RiskLevel.caution);
      expect(a.reason, 'heel pressure 3.0 SD above personal baseline');
    });

    test('a minimum SD stops a still baseline from flagging everything', () {
      final withFloor = PersonalBaselineScorer(
        weightKg: 70,
        baselineSeconds: 60,
        minSd: const {'heel': 3},
      );
      final noFloor = PersonalBaselineScorer(weightKg: 70, baselineSeconds: 60);
      for (var s = 0; s < 60; s++) {
        withFloor.score(_r(_at(s)));
        noFloor.score(_r(_at(s)));
      }
      // A constant baseline has no spread. Without a floor the SD is 0 and the
      // signal cannot be scored; with a floor of 3, a rise of 10 is 3.3 SD.
      expect(noFloor.score(_r(_at(60), heel: 50)).alert.riskLevel,
          RiskLevel.normal);
      final a = withFloor.score(_r(_at(60), heel: 50)).alert;
      expect(a.riskLevel, RiskLevel.caution);
      expect(a.reason, 'heel pressure 3.3 SD above personal baseline');
    });
  });
}
