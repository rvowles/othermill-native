import FlutterMacOS
import IOKit.pwr_mgt

/// Holds sleep back until Dart has stopped the mill. macOS waits up to 30
/// seconds for the answer.
final class SleepHalt {
  // From IOMessage.h, where they are macros that Swift can't import.
  private static let canSystemSleep: UInt32 = 0xe000_0270
  private static let systemWillSleep: UInt32 = 0xe000_0280

  private let channel: FlutterMethodChannel
  private var rootPort: io_connect_t = 0
  private var notifier: io_object_t = 0

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "othermill/sleep", binaryMessenger: messenger)
    var port: IONotificationPortRef?
    let this = Unmanaged.passUnretained(self).toOpaque()
    rootPort = IORegisterForSystemPower(this, &port, { context, _, message, argument in
      Unmanaged<SleepHalt>.fromOpaque(context!).takeUnretainedValue().received(message, argument)
    }, &notifier)
    if let port { IONotificationPortSetDispatchQueue(port, .main) }
  }

  private func received(_ message: UInt32, _ argument: UnsafeMutableRawPointer?) {
    let id = Int(bitPattern: argument)
    let port = rootPort
    switch message {
    case Self.canSystemSleep:
      IOAllowPowerChange(port, id)
    case Self.systemWillSleep:
      channel.invokeMethod("willSleep", arguments: nil) { _ in IOAllowPowerChange(port, id) }
    default:
      break
    }
  }
}
