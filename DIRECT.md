# Water Pump 8

Use one controller per pump. The iPhone and Mac use Bluetooth. The iPhone can also join the controller’s own Wi-Fi without a router. A controller that has been added to the home Wi-Fi is also reached there, from anywhere that network reaches. Leave the relay outputs unloaded for these tests.

## First phone

1. Keep the controller in your possession during first setup. With no registered phones it keeps enrollment open whenever the pump is idle. The LED flashes twice each second. The board's access point stays off until the first phone is enrolled.
2. Open Water Pump with Bluetooth and Wi-Fi enabled. Select pump-s3 for the XIAO or pump-devkit for the DevKit if asked. Approve system permissions or Pair if prompted.
3. Hold the phone beside the antenna. Wait for **Bluetooth · Wi-Fi ready**. No BOOT press, PIN, QR code or manual Wi-Fi setup is required. The app remembers one active controller.
4. To test fallback while idle, disable Bluetooth in iPhone Settings, return to Water Pump and tap **Join** and **Allow** if prompted. Look for **Pump Wi-Fi**, **Ready** and the same history. Wireless debugging may disconnect. Turn Bluetooth back on afterwards. The app keeps a working connection until it drops.

## Home Wi-Fi

The first time a phone is connected to a controller that is on no network, the app asks once whether to add the pump to the home Wi-Fi. It waits until the controller has finished looking for networks, so the sheet comes up with the list in hand.

- If the system says which network the phone or Mac is on, and the controller can hear that network, it is offered directly and only the password is typed. Apple's systems give an app the network name only with permission to use the location, so the first time they ask for that. Declining costs nothing: the app shows the list instead.
- Otherwise the app lists the networks the controller can hear, strongest first, with **Other…** for one that hides its name. The controller's radio is 2.4 GHz only; a network it cannot hear is said so.
- **Not Now** is taken for an answer. The app does not ask again for that pump; **Add to Wi-Fi…** in the menu at the top right is always there, and once a network is set up the same item shows it and lets it be changed or forgotten.

The name and password go to the controller over the encrypted Bluetooth link, from a phone that has proved its key, and never over Wi-Fi. The controller tries the network once and keeps it only if it gets on: a mistyped password or a network out of reach leaves it with what it had, and the app says which of the two it was. Looking for networks and joining one are refused while the pump runs.

Once the controller is on the home network the app looks for it there when Bluetooth is out of reach, at the address the controller reported and at `waterpump.local`, before it turns to the controller's own network. Requests over the home network are signed exactly like those over the controller's own network. When the last phone unpairs, the controller leaves the home network and forgets it.

## Adding another device

Once the controller has a registered phone it advertises at full power all the time and alternates two states while idle:

| State | Duration | New registrations |
|---|---:|---|
| Discovery | 10 seconds | No |
| Pairing window | 5 seconds | Yes, near the controller |

Hold the new phone beside the controller and open the app. It waits for the next window automatically; there is no BOOT press. When a new phone starts enrolling, the window is held open for up to 15 seconds. A registered phone that connects meanwhile takes priority and closes the window.

The cycle pauses while a fill is running and while a registered phone is connected. After the pump stops it waits 30 seconds (manual stop) or 60 seconds (safety stop). After a registered phone disconnects it waits 15 seconds, and after power returns it waits 30 seconds. A failed or abandoned attempt cools down for 10 seconds before the cycle resumes. If a new phone walks away midway, the hold expires and normal operation resumes.

The access point stays available to previously enrolled devices. The registry holds eight devices; unpairing a phone frees its place. At the limit new pairing stops until a phone is unpaired.

## Disconnecting and unpairing

The menu at the top right of the app offers two choices:

- **Disconnect** closes the Bluetooth or Wi-Fi connection and stops asking the controller for status until you tap **Connect**. The pump keeps running under its own safety limit. Disconnecting leaves the controller free to serve another registered phone or open a pairing window.
- **Unpair this phone** asks the controller to remove this phone's key, then removes the key from this phone's Keychain. The controller no longer accepts this phone; pair it again like a new phone, held close. When the last phone unpairs, the controller also replaces its access point password and closes the access point.

A phone can only remove its own key, and only by proving it holds that key. A phone that cannot be reached is still forgotten by the app; the controller keeps the old entry, occupying one of its eight places, until the controller's stored settings are erased.

## Access and limits

The controller advertises Bluetooth at +9 dBm all the time, so a registered phone never has to wait for a pairing cycle. When an unregistered phone asks to enroll, the controller drops to −12 dBm for a two-second proximity check, then restores full power. It requires three signal samples at or above −60 dBm, spaced at least 200 ms apart. These are initial values for testing. Actual distance varies by antenna, orientation and surroundings. Signal strength cannot establish who is holding a phone. A nearby person could claim an unowned unit or race an authorized phone during enrollment.

A new encrypted Bluetooth session must prove possession of an enrolled key before accessing status, history, controls or the Wi-Fi key. The phone stores a separate key per controller in Keychain. Pump/7 creates a new access point password independent of pump/5. The iPhone requests temporary association and signs each direct HTTP request with a fresh controller challenge. The Wi-Fi transport relies on the network for confidentiality. On the home network the controller answers the same signed requests as on its own network, and nothing else: a request must reach the controller at its own address or as `waterpump.local`, carry the app's header and no browser origin, and be signed by a registered phone with a fresh challenge. Status and history are therefore readable only with a key, but they cross the home network unencrypted, and any device on that network can keep the controller's one-at-a-time challenge busy; Bluetooth is not affected by that. The old browser controls stay disabled. Android enrollment and automatic joining are pending, and so is reading the current network's name on Android.

Priority, highest first: safety cutoff and relay control, Stop, registered-user reconnection, registered-user interaction, new-user enrollment, idle pairing cycle.

## Diagnostics

From the project root, close the serial monitor and inspect the pairing cycle without exporting any keys.

```sh
python3 tools/pairing.py --port /dev/cu.usbmodem2101
python3 tools/pairing.py --port /dev/cu.usbserial-0001
```

The reply reports the cycle state, whether enrollment is open, and roughly how many seconds remain until the next window. While a serial monitor is open the controller also prints a `{"t":"ble",…}` line for each Bluetooth connection, pairing result, disconnection and access request, with the signal strength of each closeness sample and never a key.

The USB console can do what the app's Wi-Fi sheet does: `wifi` reports where the controller stands with the home network, `wifi-scan` starts a look around and `wifi-list` prints what it heard, and `wifi-try <name as hex> <password as hex>` joins a network the way the app does, keeping it only if it works. The older `join` saves the network at once and keeps trying.

Erasing a controller's stored settings also erases its Bluetooth pairings. Each iPhone or Mac that used it must then forget the pump in its Bluetooth settings before it can connect again; the app says so when it meets this. The USB console is trusted. Protect physical access. Keep the Mac test app closed during iPhone pairing. To test an additional device, use the following command from water_pump_app/.

```sh
flutter run -d macos --dart-define=BLE_ONLY=true --dart-define=PUMP_BLE_NAME=pump-s3
```

Build the iPhone app with `flutter build ios --release` using a signing team with Hotspot Configuration enabled.

## Firmware

Each controller's name is `kName` in its `src/config.h`: `pump-s3` for the XIAO and `pump-devkit` for the DevKit. It is the Bluetooth name and the name of the controller's own Wi-Fi network. The app remembers the name of the pump it belongs to, so after renaming a controller unpair the phone and pair it again.

Open firmware/ or firmware_devkit/ directly in PlatformIO. The `pump` environment uploads over USB. Bench-test with the motor isolated before commissioning. No phone or wireless link replaces a local means to stop the motor.

### Updates over Wi-Fi

Once a controller runs a build with Wi-Fi updates and is on the home network, `pio run -e ota -t upload` sends new builds to it over Wi-Fi. Both controllers answer to waterpump.local, so with both online add `--upload-port` and the address that `hello` reports. The Mac app that runs the upload (Terminal, VS Code) needs Local Network access in System Settings → Privacy & Security.

The first build on a Mac makes a password in `~/.config/water-pump/ota-password`, outside the repository. A controller takes updates only from a Mac with the password it was built with; to change it, delete the file and upload once over USB. The controller turns an update away while the pump runs.

A build that arrives over Wi-Fi is on trial until it is back on the home network. If it is not back within five minutes, or it restarts before then, the controller returns to the build before it. With no home network set up, a minute without a restart is enough. No other update is taken during the trial. The USB console reports each step as an `{"t":"ota",…}` line.

The DevKit's `partitions.csv` splits its 4 MB flash into two program slots of 1984 KB, one to run from and one to receive into; the build uses about 90% of a slot. It replaced the single-slot huge_app.csv. The switch takes one upload over USB, and the settings area stays where it was, so pairings, the home network and the fill log are kept.
