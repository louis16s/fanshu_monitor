import AppKit
import WebKit

final class PreviewRenderer: NSObject, NSApplicationDelegate, WKNavigationDelegate {
    private let app = NSApplication.shared
    private let window: NSWindow
    private let webView: WKWebView
    private let outputURL: URL
    private let rootURL: URL
    private let language: String
    private var hasRendered = false

    init(root: URL, language: String) {
        rootURL = root
        self.language = language
        let filename = language == "en" ? "site-preview.en.png" : "site-preview.png"
        outputURL = root.appendingPathComponent("docs/images/\(filename)")
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720), configuration: configuration)
        window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 1280, height: 720),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        super.init()
        webView.navigationDelegate = self
        window.contentView = webView
        window.isReleasedWhenClosed = false
        window.level = .normal
        window.appearance = NSAppearance(named: .aqua)
        webView.appearance = NSAppearance(named: .aqua)
        app.setActivationPolicy(.accessory)
        app.delegate = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.orderBack(nil)
        webView.loadFileURL(rootURL.appendingPathComponent("docs/\(language)/index.html"), allowingReadAccessTo: rootURL)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !hasRendered else { return }
        hasRendered = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [self] in
            let snapshotConfiguration = WKSnapshotConfiguration()
            snapshotConfiguration.rect = CGRect(x: 0, y: 0, width: 1280, height: 720)
            webView.takeSnapshot(with: snapshotConfiguration) { [self] image, error in
                defer {
                    window.close()
                    app.terminate(nil)
                }
                guard let image, error == nil,
                      let tiff = image.tiffRepresentation,
                      let bitmap = NSBitmapImageRep(data: tiff),
                      let png = bitmap.representation(using: .png, properties: [:]) else {
                    fputs("Could not capture website preview: \(error?.localizedDescription ?? "unknown error")\n", stderr)
                    exit(1)
                }
                do {
                    try png.write(to: outputURL, options: .atomic)
                    print("Rendered website preview at \(outputURL.path)")
                } catch {
                    fputs("Could not write website preview: \(error)\n", stderr)
                    exit(1)
                }
            }
        }
    }
}

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let language = CommandLine.arguments.dropFirst().first ?? "zh"
guard ["zh", "en"].contains(language) else { exit(2) }
let renderer = PreviewRenderer(root: root, language: language)
NSApplication.shared.run()
