import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var windowChannel: FlutterMethodChannel?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    let channel = FlutterMethodChannel(
      name: "obs_flutter/window",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "keepAbove" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let window = self, let keepAbove = call.arguments as? Bool else {
        result(FlutterError(code: "window", message: "スタジオの表示を変更できませんでした。", details: nil))
        return
      }
      window.level = keepAbove ? .floating : .normal
      result(nil)
    }
    windowChannel = channel

    super.awakeFromNib()
  }
}
