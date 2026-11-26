class PressureReading {
  final double heel;
  final double midfoot;
  final double toe;

  PressureReading({
    required this.heel,
    required this.midfoot,
    required this.toe,
  });

  factory PressureReading.fromJson(Map<String, dynamic> json) {
    return PressureReading(
      heel: (json['heel'] as num).toDouble(),
      midfoot: (json['midfoot'] as num).toDouble(),
      toe: (json['toe'] as num).toDouble(),
    );
  }

  Map<String, dynamic> toJson() => {'heel': heel, 'midfoot': midfoot, 'toe': toe};
}

class SensorReading {
  final String deviceId;
  final String userId;
  final DateTime timestamp;
  final PressureReading pressure;
  /// Null when the temperature sensor is unplugged.
  final double? temperatureCelsius;
  final String motionState; // standing, walking or sitting
  /// Null when the battery level is not measured.
  final int? batteryPercent;

  SensorReading({
    required this.deviceId,
    required this.userId,
    required this.timestamp,
    required this.pressure,
    required this.temperatureCelsius,
    required this.motionState,
    required this.batteryPercent,
  });

  factory SensorReading.fromJson(Map<String, dynamic> json) {
    return SensorReading(
      deviceId: json['device_id'] as String,
      userId: json['user_id'] as String,
      timestamp: DateTime.parse(json['timestamp'] as String),
      pressure: PressureReading.fromJson(
        json['pressure'] as Map<String, dynamic>,
      ),
      temperatureCelsius: (json['temperature_celsius'] as num?)?.toDouble(),
      motionState: json['motion_state'] as String,
      batteryPercent: (json['battery_percent'] as num?)?.toInt(),
    );
  }

  /// Same key order as the data contract and the insole firmware.
  Map<String, dynamic> toJson() => {
        'device_id': deviceId,
        'user_id': userId,
        // No milliseconds, like the contract: 2026-10-08T07:55:30
        'timestamp': timestamp.toIso8601String().split('.').first,
        'pressure': pressure.toJson(),
        'temperature_celsius': temperatureCelsius,
        'motion_state': motionState,
        'battery_percent': batteryPercent,
      };
}
