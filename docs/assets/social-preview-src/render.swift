// Renders an HTML page to a PNG with WebKit (macOS only, no browser needed).
// Usage: render <input.html> <output.png>  — 1280x640 CSS px at the display scale (2x on Retina).
// Built and run by scripts/build-social-preview.sh; never part of the app or backend.
import AppKit
import WebKit

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write(Data("usage: render <input.html> <output.png>\n".utf8))
    exit(2)
}
let input = URL(fileURLWithPath: args[1])
let output = URL(fileURLWithPath: args[2])
let width = 1280.0
let height = 640.0

final class Snapshotter: NSObject, WKNavigationDelegate {
    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
        // Give fonts and the SVG icon a moment to settle before the snapshot.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            let config = WKSnapshotConfiguration()
            config.rect = CGRect(x: 0, y: 0, width: width, height: height)
            config.snapshotWidth = NSNumber(value: width)
            view.takeSnapshot(with: config) { image, error in
                guard let image, let tiff = image.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else {
                    FileHandle.standardError.write(Data("snapshot failed: \(String(describing: error))\n".utf8))
                    exit(1)
                }
                do { try png.write(to: output) } catch {
                    FileHandle.standardError.write(Data("write failed: \(error)\n".utf8))
                    exit(1)
                }
                exit(0)
            }
        }
    }
}

let app = NSApplication.shared
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                      styleMask: [.borderless], backing: .buffered, defer: false)
let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: height))
let snapshotter = Snapshotter()
webView.navigationDelegate = snapshotter
window.contentView = webView
webView.loadFileURL(input, allowingReadAccessTo: input.deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
app.run()
