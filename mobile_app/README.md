# SoleGuard Mobile App (`mobile_app/`)

Flutter app for SoleGuard, a smart insole for personalized foot-risk monitoring in diabetic nurses. It shows pressure and temperature readings with a risk banner (normal / caution / alert).

**Status:** working prototype. It plays back recorded sample shifts and shows the **ML module's alerts** (from `ml_personalization`). It is not connected to real hardware or Bluetooth yet.

## Where the data comes from

All demo data is in `assets/app_demo/`. It is a copy of the files Person C exported to `data/app_demo/` on the `ml-personalization` branch:

- `nurses.json`: the 10 nurse profiles (same cohort as the team's cohort Excel).
- `sample_shift_nurseNN.json`: 200 sensor readings per nurse, 30 seconds apart, in the data-contract sensor format.
- `alerts_nurseNN.json`: the ML output, one alert per reading with the same timestamp, in the data-contract alert format.

The app pairs each reading with the ML alert that has the same timestamp. If Person C regenerates the data, copy the new files from `data/app_demo/` into `mobile_app/assets/app_demo/` and run the app again.

If an alert file is missing, the app falls back to simple fixed-limit backup rules (`RiskAlert.evaluate` in `lib/models/alert.dart`) and shows a "Backup rules in use" chip. The backup rules ignore each nurse's personal baseline, so they are only a safety net.

## Screens

| Screen | What it does |
|---|---|
| Login | Sign in as one of the 10 demo nurses. Tap a nurse in the demo list to fill the form. |
| Dashboard | Risk banner with the ML reasons, heel / midfoot / toe pressure, temperature, motion and battery. Playback controls and a shift timeline. |
| History | Trend chart (heel, midfoot, toe or temperature) with bands where the ML model raised an alert, counts, and a list of readings. Filter to caution and alert only. |
| Live | Readings arriving from an insole source, with the risk banner. Works with the real **Bluetooth insole** or a **simulated insole** (see below). |
| Profile | Nurse details, health profile from `nurses.json`, device ID, demo scenario, log out. |

### Dashboard details

- **Banner:** shows the ML `risk_level` and every line of the ML `reason`.
- **Tile colors:** a pressure or temperature tile is highlighted only when the ML reason names that zone, with the SD value from the reason (for example "+3.5 SD"). Because the ML model compares each nurse with their own baseline, a tile is never colored just because a value looks high. If the wording of the ML reason changes, tiles simply stay neutral and the banner is still correct.
- **Playback:** play/pause, speed (1×, 3×, 10×; 1× is one reading every 3 seconds), **Prev alert / Next alert** buttons that jump to the start of the previous or next caution/alert episode, and a timeline you can tap or drag. Orange and red marks on the timeline show where the ML model raised alerts.

### Live tab

The Live tab shows readings arriving one per second from an *insole source*. Today the source is a **simulated insole** that replays the recorded shift as text in 20-byte chunks, exactly like the real insole's Bluetooth messages, so the whole receiving code is exercised without hardware.

- **Connect / Disconnect**, with a status chip (not connected, connecting, connected, connection problem).
- **Banner:** the app looks up the ML alert by the **nurse in the reading and its timestamp**, across all 10 nurses, so the banner follows whichever nurse's shift the insole is playing (all nurses share the same timestamps, so the nurse is part of the key). If no ML alert exists (for example for real readings from the insole), it uses simple fixed-limit rules and says so.
- **Source switch:** when more than one source is available (Bluetooth insole and Simulated insole), choose between them above the Connect button. It is locked while connected.
- **Warnings:** no data for 5 seconds, or the insole belongs to a different nurse than the one logged in.
- **Unplugged sensor:** a switch simulates a null temperature, shown as "Sensor unplugged".

## Body weight

Body weight affects plantar pressure: pressure is force over area, and the force on the foot grows with body weight. The app therefore uses each nurse's weight:

- **Profile:** shows the nurse's weight (field `weight_kg` in `nurses.json`) and lets you edit it. Edits last until you log out. A nurse with no weight in `nurses.json` gets 70 kg, shown as "default".
- **Live tab:** the simple pressure limits (heel, midfoot, toe) are multiplied by `weight / 70`, limited to between 0.5 and 1.8. For example, a 105 kg nurse has limits 1.5 times higher. Temperature limits are not scaled. The banner shows the weight used.
- **ML model (recorded nurses):** the ML alerts are precomputed by Person C's model. They change with weight only when the model and the simulated data include it; the app just displays them.

Assumptions: similar foot size and gait across nurses, and 70 kg as the reference weight. The sensors are uncalibrated and on a relative 0 to 100 scale, so weight-adjusted limits are approximate and not clinical values.

## Demo day plan

The demo has two honest parts:

1. **Live insole (real sensors):** the Live tab shows real readings from the insole over Bluetooth. Press on the sensors and the numbers move. The banner uses simple fixed-limit rules and says so, because the ML model does not run on live readings yet.
2. **ML personalization (recorded nurses):** on the Dashboard tab, log in as `n7` (Lakshmi Bhat) and press **Next alert**: a red alert appears at about 07:32:30, while her heel value is still below the fixed limits. Then `n5` (Joseph Pinto): his values look high, but the ML correctly says normal.

The firmware also has a **stored-data mode** that replays the prepared shifts (`DEMO_NURSE`); the ML alerts then match by nurse and timestamp. The Dashboard replay covers the same story without hardware.

Checklist:
1. Power the ESP32 (it advertises as `SoleGuard-001`). Close nRF Connect on every other phone: only one phone can connect.
2. Log in on the Android phone as the nurse whose number is set in the firmware (`USER_ID`), open the **Live** tab, choose **Bluetooth insole**, press **Connect**.
3. Temperature reads about 26 °C unless the probe touches skin (tape it to the skin under the foam, and give it a minute or two).
4. If Bluetooth fails: press **Disconnect**, choose **Simulated insole**, press **Connect**. The same screen runs without hardware.
5. Backup: keep a screen recording of the app working.

## Bluetooth link (from Person A, firmware)

The insole is a BLE server (ESP32); the phone app is the client.

| Item | Value |
|---|---|
| Device name | `SoleGuard-001` |
| Service UUID | `5a3b0001-6f1e-4c1a-9a53-501e6a7d0001` |
| Characteristic UUID | `5a3b0002-6f1e-4c1a-9a53-501e6a7d0001` (NOTIFY and READ) |
| Rate | one reading per second |
| Pressure scale | a **relative 0 to 100 scale** (the firmware maps the 12-bit ADC reading onto 0 to 100). It is not kPa and not calibrated; the sensors saturate under a hard press. 0 means no load, and an unplugged sensor also reads about 0. |
| Temperature | about 26 °C on the bench; about 30 to 35 °C against the skin after a minute or two |
| Battery | `null` while the battery is not measured (older firmware sent 0; the Live tab hides both) |
| Timestamp | in live-sensor mode it is **not a real clock**: it restarts at `2026-09-24T14:32:00` at each power-up and counts up one second per reading. The Live tab shows the phone's time when the reading arrived. |
| user_id | set per insole in the firmware (`USER_ID`); in stored-data mode it is replaced by `DEMO_NURSE` |
| Format | the contract JSON as UTF-8 text, ending with `\n` |
| Packet size | firmware asks for MTU 247 (one reading per notification); otherwise 20-byte chunks. The app collects bytes until `\n`. |
| Connections | only one phone at a time |

The receiving code is in `lib/services/` (`line_assembler.dart`, `insole_source.dart`) and is tested by `test/live_test.dart`. The Bluetooth source itself is `lib/services/ble_insole_source.dart` (uses the `flutter_blue_plus` package). Setup, Android permissions and a test checklist are in `BLUETOOTH_SETUP.md`. It needs a real Android phone: it does not work in Chrome or on an emulator.

## Demo accounts

Each nurse has a short password: username `n1` uses `p1`, `n2` uses `p2`, and so on up to `n10` with `p10`. On the login screen you can also tap a nurse in the demo list to fill both fields.

The last column is the number of readings the ML model rated normal / caution / alert.

| Username | User ID | Name | Ward | Scenario | Normal / caution / alert |
|---|---|---|---|---|---|
| `n1` | NURSE-01 | Anitha D'Souza | Medical ward | Stable all shift, stays within own normal | 200 / 0 / 0 |
| `n2` | NURSE-02 | Rekha Shetty | Surgical ward | Heel pressure rises after long standing; temperature normal | 180 / 17 / 3 |
| `n3` | NURSE-03 | Fathima Noor | ICU | Foot temperature rises in short hot-spot episodes; pressure normal | 185 / 15 / 0 |
| `n4` | NURSE-04 | Savitha Rao | Operation theatre | Pressure and temperature both rise, repeatedly | 177 / 3 / 20 |
| `n5` | NURSE-05 | Joseph Pinto | Emergency | High readings by other nurses' standards, but normal and stable for this nurse | 200 / 0 / 0 |
| `n6` | NURSE-06 | Deepa Nayak | Paediatric ward | Toe (forefoot) pressure rises, mostly while standing; temperature normal | 182 / 15 / 3 |
| `n7` | NURSE-07 | Lakshmi Bhat | ICU | Long standing stretches with pressure and temperature rising together | 153 / 3 / 44 |
| `n8` | NURSE-08 | Mohammed Rafiq | Medical ward | Stable all shift, stays within own normal | 200 / 0 / 0 |
| `n9` | NURSE-09 | Prema Kumari | Maternity ward | Foot temperature drifts upward through the second half of the shift; pressure normal | 145 / 55 / 0 |
| `n10` | NURSE-10 | Sunitha George | Surgical ward | Mild rise in both pressure and temperature | 182 / 7 / 11 |

## How to run

Requirements: [Flutter SDK](https://docs.flutter.dev/get-started/install) (developed with Flutter 3.29.3).

```bash
cd mobile_app
flutter pub get
flutter run -d chrome
```

To preview at phone size in Chrome: open developer tools (Ctrl+Shift+I), toggle device mode (Ctrl+Shift+M) and pick a phone.

To check the receiving code (chunk reassembly, parsing, simulated insole):

```bash
flutter test test/live_test.dart
```

To check the app against the ML files (10 nurses, 200 readings each, expected alert counts):

```bash
flutter test test/risk_scenarios_test.dart
```

Only Chrome (web) has been tested so far. Android and iOS builds have not been tested yet.

## Data contract

The app follows the team data contract exactly (see `docs/data-contract.md`).

Sensor reading:

```json
{
  "device_id": "INSOLE-001",
  "user_id": "NURSE-01",
  "timestamp": "2026-10-08T07:00:00",
  "pressure": { "heel": 42.5, "midfoot": 18.2, "toe": 30.1 },
  "temperature_celsius": 33.4,
  "motion_state": "standing",
  "battery_percent": 78
}
```

`motion_state` is `standing`, `walking` or `sitting` in the sample data.

`temperature_celsius` can be `null` when the temperature sensor is unplugged. The app then shows "Sensor unplugged" and skips the temperature check; the History chart leaves a gap.

Alert (output of the ML module):

```json
{
  "user_id": "NURSE-01",
  "timestamp": "2026-10-08T07:00:00",
  "risk_level": "normal",
  "reason": null
}
```

## Project structure

```
mobile_app/
├── pubspec.yaml
├── assets/app_demo/           nurses.json, sample shifts and ML alerts
├── BLUETOOTH_SETUP.md         Bluetooth setup and test checklist
├── test/
│   ├── risk_scenarios_test.dart
│   └── live_test.dart
└── lib/
    ├── main.dart              app entry, loads nurses, starts at login
    ├── models/
    │   ├── sensor_reading.dart    sensor reading (matches contract)
    │   ├── alert.dart             alert (matches contract), reason helpers, backup rules
    │   └── user.dart              nurse profile
    ├── services/
    │   ├── auth_service.dart      local demo login
    │   ├── shift_repository.dart  loads a shift and pairs readings with ML alerts
    │   ├── line_assembler.dart    rebuilds newline-terminated lines from Bluetooth chunks
    │   ├── insole_source.dart     insole source interface and the simulated insole
    │   └── ble_insole_source.dart real Bluetooth insole (flutter_blue_plus)
    ├── widgets/
    │   └── ui_helpers.dart        colors, icons, time formatting
    └── screens/
        ├── login_screen.dart
        ├── home_shell.dart        loads the shift once, bottom navigation
        ├── dashboard_screen.dart
        ├── history_screen.dart
        ├── live_screen.dart
        └── profile_screen.dart
```

## What is real and what is placeholder

- **Risk level:** comes from the ML module's exported alerts. The alerts are precomputed from the sample data, not calculated live in the app.
- **Sensor data:** the Dashboard and History use recorded sample shifts. The Live tab can use the real Bluetooth insole (the insole currently replays the team's prepared nurse shifts) or a simulated insole.
- **Login:** credentials are checked against the demo nurses in `nurses.json`. The passwords are plain text in the source code and there is no server. This is a demo only. Do not use it for real patient data. For production, use a real authentication backend, HTTPS/TLS for all network calls, and encrypted storage on the device.
- **Nurse profiles:** the names and health details are simulated test data, not real people.

## Planned next steps

- Test the Bluetooth connection with the real insole on an Android phone, and keep the simulated insole as the fallback.
- Run the ML module on live readings instead of precomputed alerts.
- Test on Android hardware.

## Owner

Mobile app: Person B. ML module: Person C.
