import Security
import Cocoa
import CoreLocation
import CoreWLAN
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController

    // A compact, phone-shaped window whose content runs up under the title
    // bar, so the app reads as one calm surface.
    self.titleVisibility = .hidden
    self.titlebarAppearsTransparent = true
    self.styleMask.insert(.fullSizeContentView)
    self.contentMinSize = NSSize(width: 360, height: 640)
    self.setContentSize(NSSize(width: 400, height: 760))
    self.center()
    self.setFrameAutosaveName("MainWindow")

    RegisterGeneratedPlugins(registry: flutterViewController)
    FlutterMethodChannel(name: "waterpump/enrollment", binaryMessenger: flutterViewController.engine.binaryMessenger).setMethodCallHandler(enrollmentRequest)
    FlutterMethodChannel(name: "waterpump/wifi", binaryMessenger: flutterViewController.engine.binaryMessenger).setMethodCallHandler(WifiName.shared.handle)

    super.awakeFromNib()
  }
}

/// Tells the app which Wi-Fi network this Mac is on, so the pump can be
/// offered the same one. macOS only says so to an app that may use the
/// location, so the first request brings up that question. Whatever the
/// answer, the app gets a name or nil and carries on.
private final class WifiName: NSObject, CLLocationManagerDelegate {
  static let shared = WifiName()
  private let manager = CLLocationManager()
  private var waiting: [FlutterResult] = []

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "current" else {
      result(FlutterMethodNotImplemented)
      return
    }
    if manager.authorizationStatus == .notDetermined {
      waiting.append(result)
      manager.delegate = self
      manager.requestWhenInUseAuthorization()
    } else {
      result(current())
    }
  }

  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    guard manager.authorizationStatus != .notDetermined else { return }
    let name = current()
    waiting.forEach { $0(name) }
    waiting.removeAll()
  }

  private func current() -> String? {
    return CWWiFiClient.shared().interface()?.ssid()
  }
}

private func enrollmentRequest(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
  guard let args = call.arguments as? [String: String],
        let id = args["id"], id.count == 12, id.allSatisfy({ $0.isHexDigit }) else {
    result(nil)
    return
  }
  let item: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "waterpump.enrollment.v6",
    kSecAttrAccount as String: id
  ]
  if call.method == "save" {
    guard let key = args["key"], key.count == 64, key.allSatisfy({ $0.isHexDigit }) else {
      result(false)
      return
    }
    let values: [String: Any] = [
      kSecValueData as String: Data(key.utf8),
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    ]
    var status = SecItemUpdate(item as CFDictionary, values as CFDictionary)
    if status == errSecItemNotFound {
      status = SecItemAdd(item.merging(values) { _, new in new } as CFDictionary, nil)
    }
    guard status == errSecSuccess else { result(false); return }
  }
  if call.method == "delete" {
    let status = SecItemDelete(item as CFDictionary)
    result(status == errSecSuccess || status == errSecItemNotFound)
    return
  }
  var query = item
  query[kSecReturnData as String] = true
  var value: CFTypeRef?
  let status = SecItemCopyMatching(query as CFDictionary, &value)
  if status == errSecItemNotFound { result(nil); return }
  guard status == errSecSuccess, let data = value as? Data else {
    result(FlutterError(code: "keychain", message: nil, details: nil))
    return
  }
  let key = String(data: data, encoding: .utf8)
  if call.method == "save" { result(key == args["key"]) } else { result(key) }
}
