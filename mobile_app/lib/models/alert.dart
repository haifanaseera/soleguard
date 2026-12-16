import 'sensor_reading.dart';

enum RiskLevel { normal, caution, alert }

RiskLevel riskLevelFromString(String value) {
  switch (value) {
    case 'caution':
      return RiskLevel.caution;
    case 'alert':
      return RiskLevel.alert;
    case 'normal':
    default:
      return RiskLevel.normal;
  }
}

String riskLevelToString(RiskLevel level) {
  switch (level) {
    case RiskLevel.caution:
      return 'caution';
    case RiskLevel.alert:
      return 'alert';
    case RiskLevel.normal:
      return 'normal';
  }
}

/// Fixed limits used ONLY as a backup when an ML alert file is missing.
/// The real result comes from the personalized ML alerts (ml_personalization).
class RiskThresholds {
  static const double heelCaution = 90, heelAlert = 95;
  static const double midfootCaution = 75, midfootAlert = 85;
  static const double toeCaution = 75, toeAlert = 85;
  static const double tempCaution = 36.5, tempAlert = 37.5;
  static const int standingCautionMin = 50, standingAlertMin = 90;

  /// Body weight the fixed pressure limits above were chosen for. This is an
  /// assumption for the prototype, not a clinical value.
  static const double referenceWeightKg = 70;

  /// Label for a body weight, from the ranges Person C uses for the simulated
  /// nurses: Light (up to 62 kg), Medium (63 to 71 kg), Heavy (72 kg and up).
  /// It is only a label; the limits use the exact weight.
  static String weightCategory(double kg) {
    if (kg < 63) return 'Light';
    if (kg < 72) return 'Medium';
    return 'Heavy';
  }

  /// Scale for the pressure limits. Pressure is force over area, and the force
  /// on the foot grows with body weight, so (assuming similar foot size and
  /// gait) the limits grow in proportion. Clamped so a typing mistake cannot
  /// switch the limits off. A missing weight means no scaling.
  static double weightFactor(double? weightKg) {
    if (weightKg == null || weightKg <= 0) return 1.0;
    return (weightKg / referenceWeightKg).clamp(0.5, 1.8).toDouble();
  }

  static RiskLevel _level(double v, double caution, double alert) {
    if (v > alert) return RiskLevel.alert;
    if (v > caution) return RiskLevel.caution;
    return RiskLevel.normal;
  }

  /// [scale] is the result of [weightFactor]; temperature is not scaled.
  static RiskLevel heel(double v, [double scale = 1.0]) =>
      _level(v, heelCaution * scale, heelAlert * scale);
  static RiskLevel midfoot(double v, [double scale = 1.0]) =>
      _level(v, midfootCaution * scale, midfootAlert * scale);
  static RiskLevel toe(double v, [double scale = 1.0]) =>
      _level(v, toeCaution * scale, toeAlert * scale);
  static RiskLevel temperature(double v) => _level(v, tempCaution, tempAlert);
}

class _Finding {
  final RiskLevel level;
  final String reason;
  const _Finding(this.level, this.reason);
}

class RiskAlert {
  final String userId;
  final DateTime timestamp;
  final RiskLevel riskLevel;
  final String? reason;

  RiskAlert({
    required this.userId,
    required this.timestamp,
    required this.riskLevel,
    this.reason,
  });

  /// Parses the alert format from the team data contract:
  /// { "user_id", "timestamp", "risk_level", "reason" }
  factory RiskAlert.fromJson(Map<String, dynamic> json) {
    return RiskAlert(
      userId: json['user_id'] as String,
      timestamp: DateTime.parse(json['timestamp'] as String),
      riskLevel: riskLevelFromString(json['risk_level'] as String),
      reason: json['reason'] as String?,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'user_id': userId,
      'timestamp': timestamp.toIso8601String(),
      'risk_level': riskLevelToString(riskLevel),
      'reason': reason,
    };
  }

  bool get isFlagged => riskLevel != RiskLevel.normal;

  /// The reason split into separate lines, first letter capitalised.
  /// The ML module joins several findings with "; " and the backup rules
  /// join them with " • ", so both are handled.
  List<String> get reasonLines {
    final text = reason;
    if (text == null || text.trim().isEmpty) return const [];
    return text
        .split(RegExp(r';\s*|\s•\s'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .map((s) => s[0].toUpperCase() + s.substring(1))
        .toList();
  }

  /// True if the reason text names this body zone, e.g. "heel", "toe",
  /// "midfoot" or "temperature". Used to highlight the matching tile.
  /// If the ML wording ever changes, tiles simply stay neutral.
  bool mentions(String zoneWord) {
    final text = reason;
    if (text == null) return false;
    return text.toLowerCase().contains(zoneWord.toLowerCase());
  }

  /// The "N.N SD above personal baseline" number the ML module reports for a
  /// zone, or null when the reason doesn't contain one.
  double? sdFor(String zoneWord) {
    final text = reason;
    if (text == null) return null;
    final match = RegExp(
      '${RegExp.escape(zoneWord)}[a-zA-Z ]*?(\\d+(?:\\.\\d+)?) SD',
      caseSensitive: false,
    ).firstMatch(text);
    if (match == null) return null;
    return double.tryParse(match.group(1)!);
  }

  /// Indexes where a new caution/alert episode begins (a flagged reading
  /// whose previous reading was normal, or the first reading).
  static List<int> episodeStarts(List<RiskAlert> alerts) {
    final starts = <int>[];
    for (var i = 0; i < alerts.length; i++) {
      if (alerts[i].isFlagged && (i == 0 || !alerts[i - 1].isFlagged)) {
        starts.add(i);
      }
    }
    return starts;
  }

  /// How long (in minutes) the wearer has been continuously standing,
  /// counted back from [index] using the reading timestamps.
  static int standingMinutes(List<SensorReading> readings, int index) {
    if (readings[index].motionState != 'standing') return 0;
    var start = index;
    while (start > 0 && readings[start - 1].motionState == 'standing') {
      start--;
    }
    return readings[index]
        .timestamp
        .difference(readings[start].timestamp)
        .inMinutes;
  }

  static String _zoneText(String zone, RiskLevel level, double v) {
    final word = level == RiskLevel.alert ? 'critically high' : 'elevated';
    return '$zone pressure $word (${v.toStringAsFixed(1)})';
  }

  /// BACKUP risk rules with fixed limits. Only used if an ML alert file is
  /// missing or incomplete. These ignore each nurse's personal baseline.
  factory RiskAlert.evaluate(
    List<SensorReading> readings,
    int index, {
    double? weightKg,
  }) {
    final r = readings[index];
    final scale = RiskThresholds.weightFactor(weightKg);
    final findings = <_Finding>[];

    void add(RiskLevel level, String reason) {
      if (level != RiskLevel.normal) findings.add(_Finding(level, reason));
    }

    final heel = RiskThresholds.heel(r.pressure.heel, scale);
    add(heel, _zoneText('Heel', heel, r.pressure.heel));

    final mid = RiskThresholds.midfoot(r.pressure.midfoot, scale);
    add(mid, _zoneText('Midfoot', mid, r.pressure.midfoot));

    final toe = RiskThresholds.toe(r.pressure.toe, scale);
    add(toe, _zoneText('Toe', toe, r.pressure.toe));

    // The temperature sensor can be unplugged (null): skip that check.
    final tempValue = r.temperatureCelsius;
    if (tempValue != null) {
      final temp = RiskThresholds.temperature(tempValue);
      final tempWord = temp == RiskLevel.alert ? 'elevated' : 'rising';
      add(temp, 'Temperature $tempWord (${tempValue.toStringAsFixed(1)}°C)');
    }

    final minutes = standingMinutes(readings, index);
    final standing = minutes >= RiskThresholds.standingAlertMin
        ? RiskLevel.alert
        : minutes >= RiskThresholds.standingCautionMin
            ? RiskLevel.caution
            : RiskLevel.normal;
    add(standing, 'Standing continuously for $minutes min');

    if (findings.isEmpty) {
      return RiskAlert(
        userId: r.userId,
        timestamp: r.timestamp,
        riskLevel: RiskLevel.normal,
        reason: null,
      );
    }

    var top = RiskLevel.normal;
    for (final f in findings) {
      if (f.level.index > top.index) top = f.level;
    }

    return RiskAlert(
      userId: r.userId,
      timestamp: r.timestamp,
      riskLevel: top,
      reason: findings
          .where((f) => f.level == top)
          .map((f) => f.reason)
          .join(' • '),
    );
  }
}
