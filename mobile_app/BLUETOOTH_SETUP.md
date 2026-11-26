# Bluetooth setup (Android phone + real insole)

The Live tab can receive readings from the real insole over Bluetooth Low
Energy. This needs a **real Android phone**. It does not work in Chrome, on an
emulator, or from an iPhone.

The insole (firmware, Person A): device name `SoleGuard-001`, one reading per
second as JSON text ending with `\n`, only one phone connected at a time.

## One-time setup (on the laptop that builds the app)

### 1. Add the package

In the `mobile_app` folder:

```
flutter pub add flutter_blue_plus
flutter pub get
```

The package is free for personal, nonprofit and educational use. No licence
argument is needed.

### 2. Add the Android permissions

Open `android/app/src/main/AndroidManifest.xml`. Paste these lines **inside
`<manifest ...>`, above the `<application ...>` line**:

```xml
<uses-feature android:name="android.hardware.bluetooth_le" android:required="false" />

<uses-permission android:name="android.permission.BLUETOOTH_SCAN" android:usesPermissionFlags="neverForLocation" />
<uses-permission android:name="android.permission.BLUETOOTH_CONNECT" />

<!-- legacy for Android 11 or lower -->
<uses-permission android:name="android.permission.BLUETOOTH" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.BLUETOOTH_ADMIN" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30" />

<!-- legacy for Android 9 or lower -->
<uses-permission android:name="android.permission.ACCESS_COARSE_LOCATION" android:maxSdkVersion="28" />
```

(These are the "no location" permissions from the flutter_blue_plus README.)

### 3. Minimum Android version

The package needs Android SDK 21 or higher. A new Flutter project already
meets this. Only if the build complains about `minSdkVersion`, set it to 21 or
higher in `android/app/build.gradle` (or `build.gradle.kts`).

### 4. Prepare the phone

1. Settings, About phone: tap **Build number** 7 times to enable Developer options.
2. Developer options: switch on **USB debugging**.
3. Connect with a USB cable that carries data. Tap **Allow** on the phone.
4. `flutter devices` should list the phone.

### 5. Run it on the phone

```
flutter run
```

If several devices are listed, choose the phone, not Chrome.

## Testing with the insole

1. Power the ESP32. It advertises as `SoleGuard-001`.
2. **Close nRF Connect on every other phone.** Only one phone can connect.
3. On the phone: switch Bluetooth on. If scanning finds nothing, also switch
   **Location** on.
4. In the app: log in, open **Live**, choose **Bluetooth insole**, press **Connect**.
5. The first time, Android shows a permission pop-up ("Nearby devices"): tap **Allow**.
6. You should see **Connected** and a reading every second.

Things to check: switch the ESP32 off in the middle (the app should show "No
data", then a connection problem, and must not crash); switch it back on and
press **Try again**; let a whole shift run (about 3 minutes).

## If it does not work

| Problem | What to try |
|---|---|
| "Could not find SoleGuard-001" | Is the ESP32 powered? Is another phone (or nRF Connect) connected to it? Switch Location on. Restart the ESP32. Check that a BLE scanner app on the phone can see it. |
| Stuck on "Connecting" | Allow the permission pop-up. Switch Bluetooth off and on. |
| "Permission denied" | Phone settings, Apps, SoleGuard, Permissions: allow **Nearby devices** (Android 12+). |
| Fails right after pressing Try again several times | Android allows only 5 scans per 30 seconds. Wait half a minute. |
| "does not have the expected Bluetooth service" | The UUIDs in `ble_insole_source.dart` do not match the firmware. Check them with Person A. |
| Readings stop after a while | Note the time and ask Person A whether the ESP32 restarted. |
| `MissingPluginException` | Stop the app completely and run again (hot reload is not enough). If it stays, run `flutter clean`, then `flutter pub get`, then `flutter run`. |

A detailed log of everything the plugin does is printed in the debug console
while the app runs. Copy it when asking for help.

## If Bluetooth fails on demo day

On the Live tab press **Disconnect**, choose **Simulated insole**, press
**Connect**. The same screen runs without hardware. The Dashboard tab also
replays any nurse's shift.
