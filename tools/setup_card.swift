// Supply a board ID and its Wi-Fi key on stdin. Never put credentials in argv or files.
import AppKit
import CoreImage
import Foundation

guard let payload = readLine(),
      payload.range(of: "^WP1:[0-9a-f]{12}:[A-HJ-NP-Z2-9]{16}$", options: .regularExpression) != nil,
      let qr = CIFilter(name: "CIQRCodeGenerator") else { exit(1) }
qr.setValue(Data(payload.utf8), forKey: "inputMessage")
qr.setValue("M", forKey: "inputCorrectionLevel")
let code = qr.outputImage!.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
let context = CIContext()
let image = context.createCGImage(code, from: code.extent)!
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let alert = NSAlert()
let id = payload.split(separator: ":")[1]
alert.messageText = "Connect to Pump" + id.suffix(4).uppercased()
alert.informativeText = "In Water Pump, tap Scan pump code, then point your phone at this square. Keep this code private."
let size = CGFloat(image.width) + 100
let view = NSView(frame: NSRect(x: 0, y: 0, width: size, height: size))
view.wantsLayer = true
view.layer?.backgroundColor = NSColor.white.cgColor
let picture = NSImageView(frame: view.bounds.insetBy(dx: 50, dy: 50))
picture.image = NSImage(cgImage: image, size: picture.bounds.size)
view.addSubview(picture)
alert.accessoryView = view
alert.addButton(withTitle: "Done")
alert.window.sharingType = .none
app.activate(ignoringOtherApps: true)
let expiry = Timer(timeInterval: 300, repeats: false) { _ in app.stopModal() }
RunLoop.main.add(expiry, forMode: .modalPanel)
alert.runModal()
