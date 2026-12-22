# othermill-native

Clean-room controller for the **Bantam Tools / Othermill** desktop CNC mills, for macOS, Windows
and Linux. Written in Dart and Flutter. Independent implementation of the machine's JSON-lines
serial protocol; not affiliated with Bantam Tools / OMC2 LLC (see [NOTICE.md](NOTICE.md)).

**Firmware flashing is intentionally not implemented** (hardware safety): use the vendor
application for firmware updates.

This was a quick rewrite, as the current latest version of Bantam Tools for Apple Silicon does not work with my old mill. When I emailed, I was advised to use the legacy software which only works via Rosetta 2 (for which support will be ended after Golden Gate 27.0.1).

THIS IS AS OF YET UNTESTED, SO USE AT YOUR OWN RISK!
(I just let Qwen35b take free reign)

The Flutter version replaces an earlier one in Swift. Its tests run against a simulated mill; it has
not yet been used with a real one either.

## Build from source

You need [Flutter](https://docs.flutter.dev/get-started/install) 3.50 or later, set up for desktop
development on your system (`flutter doctor` says what is missing):

| System | Also needed |
|---|---|
| macOS 12 or later | Xcode |
| Windows 10 or later | Visual Studio with "Desktop development with C++" |
| Linux | `clang cmake ninja-build pkg-config libgtk-3-dev` |

```bash
cd app
flutter run -d macos                    # or windows, or linux
flutter build macos --release           # or windows, or linux
flutter run -d macos -t tool/simulated_mill.dart    # try it without a mill
```

`./make-app.sh` builds `Othermill.app` for macOS, and signs and notarizes it if you have a Developer
ID (see the comments in it). Without one, right-click the app and choose **Open** the first time.

Every push is built and tested on all three systems by
[GitHub Actions](.github/workflows/build.yml), which also keeps the built apps for a while.

### Linux: access to the mill

Serial ports belong to a group, usually `dialout` (`uucp` on Arch). Add yourself to it, then log in
again:

```bash
sudo usermod -aG dialout "$USER"
```

If ModemManager is installed it may send commands of its own to a mill that was just plugged in. To
keep it away, create `/etc/udev/rules.d/70-othermill.rules`:

```
ATTRS{idVendor}=="1d50", ATTRS{idProduct}=="606d", ENV{ID_MM_DEVICE_IGNORE}="1"
```

then run `sudo udevadm control --reload` and plug the mill in again.

## Tests

```bash
cd packages/othermill_core && dart test     # protocol and safety, with a simulated mill
cd app && flutter test                      # the app, with the same simulated mill
```

## Command line

For a first check with real hardware. Everything it sends and receives is printed.

```bash
cd packages/othermill_core
dart run bin/othermill.dart list                      # find mills
dart run bin/othermill.dart status --wait 15          # connect, configure, print the status
dart run bin/othermill.dart jog --axis z --delta 1    # one jog (homed and cover closed only)
dart run bin/othermill.dart probe                     # Z probe
dart run bin/othermill.dart spindle 8000              # run the spindle for 3 seconds
```

`dart compile exe bin/othermill.dart` makes a program that needs no Dart installation.

Protocol details (discovery, handshake, `sr` fields, flow control, e-stop/interlock semantics) are
documented in [`docs/othermill-protocol.md`](docs/othermill-protocol.md).

## Safety model

- The mill moves only when it is connected, homed and idle, the cover is closed, no e-stop is active
  and the spindle controller is ready. A V1 does not report its cover or its e-stop; the operator has
  to accept that for each connection.
- G-code files are not trusted. Only known codes are allowed, every line is rewritten before it is
  sent, and a toolpath that leaves the travel of the mill is refused.
- ARM mills: lines are sent while fewer than 250 bytes are unanswered and the planner has room. AVR
  (the original Othermill): the free characters in its receive buffer are counted.
- A stop is always feedhold, planner flush, then spindle off. A cancelled job also raises the tool;
  an emergency stop, an open cover or an alarm does not, and requires homing again.
- Closing the app stops the mill first. The computer is kept awake while the mill works, and if it
  goes to sleep anyway (a closed lid), the mill is stopped before.

The app is no replacement for the e-stop button on the mill.

## Layout

```
packages/othermill_core/      everything but the user interface, in plain Dart
  lib/src/protocol/           start-up, flow control, jobs, jogging, homing, probing, stopping
  lib/src/serial/             serial ports of macOS, Linux and Windows
  lib/src/discovery/          finds mills on USB
  lib/src/gcode/              checks G-code files
  lib/src/testing/            the simulated mill
  resources/                  command templates, default tools and materials (see NOTICE.md);
                              run `dart run tool/embed_resources.dart` after changing them
  bin/othermill.dart          command-line tool
app/                          the Flutter app
```

Optional: the PCB section drives a local [pcb2gcode](https://github.com/pcb2gcode/pcb2gcode), to turn
Gerber and Excellon files into isolation-routed G-code.

## License

MIT — see [LICENSE](LICENSE). Extracted vendor data files are covered by the
interoperability notice in [NOTICE.md](NOTICE.md).
