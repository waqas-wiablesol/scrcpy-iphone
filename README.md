# Scrcpy for iPhone

Controls an Android phone over Wi-Fi from an iPhone: picture, sound, touch, keyboard and clipboard. No computer is
needed while using it. It runs scrcpy-server v5.2 on the Android phone and cuts delay by sending video around ADB.

**Status: early version.** Needs iOS 15 or newer.

## Use it

1. On the Android phone, turn on USB debugging and wireless ADB on a port: `adb tcpip 5555`. Android 11's "Wireless
   debugging" with a pairing code is not supported yet.
2. Put both phones on the same Wi-Fi.
3. Add the phone's IP address in the app. The first time, tick "Always allow" on the Android phone.

Sound needs Android 11 or newer, or Android 10 with root.

## Install it

Download `Scrcpy-iPhone` from the latest run under Actions. The file is unsigned: install it with Sideloadly or
AltStore, which sign it with your own Apple ID. With a free Apple ID it has to be renewed every 7 days.

## Build it

On a Mac: `brew install xcodegen`, then `xcodegen generate`, and open the project in Xcode.

- `ScrcpyCore/`: ADB, scrcpy protocol, touch and buffers. No Apple-only parts.
- `App/`: screens, H.264 decoder, sound and the ADB key.
- `direct/`: source of the small helper that passes video around ADB.
- `tools/fake_phone.py`: pretends to be an Android phone, for tests without one.

## Credits

- [scrcpy](https://github.com/Genymobile/scrcpy) by Genymobile, Apache License 2.0. `App/Resources` holds its server
  v5.2 unchanged, and a copy whose three "requires Android 11" sound checks accept Android 10. The licence is in
  `App/Resources/LICENSE-scrcpy.txt`.
- The connection design comes from [android-scrcpy](https://github.com/alphingj/android-scrcpy) by Alphin GJ.
