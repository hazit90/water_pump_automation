import CoreLocation
import Flutter
import NetworkExtension
import Security
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let channel = FlutterMethodChannel(
      name: "waterpump/hotspot", binaryMessenger: engineBridge.applicationRegistrar.messenger())
    channel.setMethodCallHandler(PumpHotspot.handle)
    FlutterMethodChannel(name: "waterpump/enrollment", binaryMessenger: engineBridge.applicationRegistrar.messenger()).setMethodCallHandler(enrollmentRequest)
    FlutterMethodChannel(name: "waterpump/wifi", binaryMessenger: engineBridge.applicationRegistrar.messenger()).setMethodCallHandler(WifiName.shared.handle)
  }
}

private enum PumpHotspot {
  // Flutter invokes this channel on the main queue. Keep only the latest
  // board in memory so a temporary Keychain error cannot block a live handoff.
  private static var current: (id: String, key: String)?
  static func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if call.method == "restore" {
      // Recover the account name only. Ambiguous matches require explicit selection.
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "waterpump.direct.v6",
        kSecMatchLimit as String: kSecMatchLimitAll,
        kSecReturnAttributes as String: true
      ]
      var items: CFTypeRef?
      if SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
         let entries = items as? [[String: Any]], entries.count == 1,
         let id = entries[0][kSecAttrAccount as String] as? String {
        result(id)
      } else {
        result(nil)
      }
      return
    }
    guard let args = call.arguments as? [String: String],
          let id = args["id"], id.count == 12, id.allSatisfy({ $0.isHexDigit }) else {
      result(FlutterError(code: "invalidBoard", message: nil, details: nil))
      return
    }
    let item: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "waterpump.direct.v6",
      kSecAttrAccount as String: id.lowercased()
    ]
    switch call.method {
    case "save":
      guard let key = args["key"], key.utf8.count == 16 else {
        result(false)
        return
      }
      current = (id.lowercased(), key)
      let values: [String: Any] = [
        kSecValueData as String: Data(key.utf8),
        kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      ]
      var status = SecItemUpdate(item as CFDictionary, values as CFDictionary)
      if status == errSecItemNotFound {
        status = SecItemAdd(item.merging(values) { _, new in new } as CFDictionary, nil)
      }
      var check = item
      check[kSecReturnData as String] = true
      var saved: CFTypeRef?
      result(status == errSecSuccess &&
             SecItemCopyMatching(check as CFDictionary, &saved) == errSecSuccess &&
             (saved as? Data) == Data(key.utf8))
    case "delete":
      let status = SecItemDelete(item as CFDictionary)
      if current?.id == id.lowercased() { current = nil }
      result(status == errSecSuccess || status == errSecItemNotFound)
    case "join":
      guard UIApplication.shared.applicationState == .active else {
        result("inactive")
        return
      }
      var query = item
      query[kSecReturnData as String] = true
      var stored: CFTypeRef?
      let key: String
      if let session = current, session.id == id.lowercased() {
        key = session.key
      } else if SecItemCopyMatching(query as CFDictionary, &stored) == errSecSuccess,
                let data = stored as? Data, let saved = String(data: data, encoding: .utf8) {
        key = saved
      } else {
        result("missing")
        return
      }
      // The pump's Wi-Fi network carries its Bluetooth name. A pump adopted
      // before the app kept names used "Pump" and the end of its address.
      let named = args["ssid"].flatMap { (1...32).contains($0.utf8.count) ? $0 : nil }
      let configuration = NEHotspotConfiguration(
        ssid: named ?? "Pump" + id.suffix(4).uppercased(), passphrase: key, isWEP: false)
      configuration.joinOnce = true
      NEHotspotConfigurationManager.shared.apply(configuration) { error in
        DispatchQueue.main.async {
          guard let error = error as NSError? else {
            result("applied")
            return
          }
          guard error.domain == NEHotspotConfigurationErrorDomain else {
            result("failed")
            return
          }
          switch error.code {
          case NEHotspotConfigurationError.alreadyAssociated.rawValue: result("applied")
          case NEHotspotConfigurationError.userDenied.rawValue: result("declined")
          case NEHotspotConfigurationError.applicationIsNotInForeground.rawValue: result("inactive")
          default: result("failed")
          }
        }
      }
    default: result(FlutterMethodNotImplemented)
    }
  }
}

/// Tells the app which Wi-Fi network this iPhone is on, so the pump can be
/// offered the same one. iOS only says so to an app that may use the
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
      current(result)
    }
  }

  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    guard manager.authorizationStatus != .notDetermined else { return }
    let pending = waiting
    waiting.removeAll()
    pending.forEach(current)
  }

  private func current(_ result: @escaping FlutterResult) {
    NEHotspotNetwork.fetchCurrent { network in
      DispatchQueue.main.async { result(network?.ssid) }
    }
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
