import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  private var sleepHalt: SleepHalt?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController
    self.setContentSize(NSSize(width: 1360, height: 860))
    self.contentMinSize = NSSize(width: 1180, height: 740)
    self.center()
    self.delegate = self

    RegisterGeneratedPlugins(registry: flutterViewController)
    sleepHalt = SleepHalt(messenger: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }

  /// Closing the window quits the app, and the app then asks and stops the mill
  /// while its window is still there.
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    NSApp.terminate(sender)
    return false
  }
}
