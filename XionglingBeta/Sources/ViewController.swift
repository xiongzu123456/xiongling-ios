import UIKit
import WebKit
import Network

/// 极简本地静态文件服务器：监听 127.0.0.1:8765，把 App 内置的 www 目录通过 HTTP 提供给 WKWebView，
/// 从而使 ES Module / fetch / WASM 线程不受 file:// 限制，实现完全读线运行。
final class LocalServer {
    private var listener: NWListener?
    private let root: URL
    private let queue = DispatchQueue(label: "xiongling.local-server")
    private(set) var port: UInt16 = 8765
    private var started = false

    init(root: URL) { self.root = root }

    func start(preferredPort: UInt16 = 8765) {
        guard !started else { return }
        started = true
        guard let p = try? NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: preferredPort)) else { return }
        self.port = preferredPort
        listener = p
        p.newConnectionHandler = { [weak self] conn in
            guard let self = self else { conn.cancel(); return }
            conn.start(queue: self.queue)
            self.receive(conn, buffer: Data())
        }
        p.start(queue: queue)
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self else { conn.cancel(); return }
            var buf = buffer
            if let d = data { buf.append(d) }
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(data: buf.subdata(in: 0..<r.lowerBound), encoding: .utf8) ?? ""
                self.respond(head: head, to: conn)
                return
            }
            if error != nil || isComplete || buf.count > 2_000_000 { conn.cancel(); return }
            self.receive(conn, buffer: buf)
        }
    }

    private func respond(head: String, to conn: NWConnection) {
        let lines = head.split(separator: "\r\n")
        guard let first = lines.first else { conn.cancel(); return }
        let fields = first.split(separator: " ")
        guard fields.count >= 2 else { conn.cancel(); return }
        var path = String(fields[1])
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        if path == "/" { path = "/index.html" }
        let decoded = path.removingPercentEncoding ?? path
        let rel = String(decoded.drop(while: { $0 == "/" }))
        let base = root.standardizedFileURL.path
        let fileURL = root.appendingPathComponent(rel).standardizedFileURL
        guard fileURL.path.hasPrefix(base), FileManager.default.fileExists(atPath: fileURL.path) else {
            sendSimple("404 Not Found", to: conn)
            return
        }
        var size: UInt64 = 0
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path), let n = attrs[.size] as? NSNumber { size = n.uint64Value }
        let ext = fileURL.pathExtension.lowercased()
        let mime: String
        switch ext {
        case "html": mime = "text/html; charset=utf-8"
        case "js", "mjs": mime = "application/javascript; charset=utf-8"
        case "json": mime = "application/json; charset=utf-8"
        case "wasm": mime = "application/wasm"
        case "css": mime = "text/css; charset=utf-8"
        default: mime = "application/octet-stream"
        }
        let header = "HTTP/1.1 200 OK\r\nContent-Type: \(mime)\r\nContent-Length: \(size)\r\nAccess-Control-Allow-Origin: *\r\nCross-Origin-Opener-Policy: same-origin\r\nCross-Origin-Embedder-Policy: require-corp\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] _ in
            self?.sendFile(fileURL, to: conn, offset: 0)
        })
    }

    private func sendSimple(_ status: String, to conn: NWConnection) {
        let resp = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
    }

    private func sendFile(_ url: URL, to conn: NWConnection, offset: UInt64) {
        guard let fh = try? FileHandle(forReadingFrom: url) else { conn.cancel(); return }
        defer { try? fh.close() }
        do { try fh.seek(toOffset: offset) } catch { conn.cancel(); return }
        let chunk = (try? fh.read(upToCount: 512 * 1024)) ?? Data()
        if chunk.isEmpty { conn.cancel(); return }
        conn.send(content: chunk, completion: .contentProcessed { [weak self] _ in
            self?.sendFile(url, to: conn, offset: offset + UInt64(chunk.count))
        })
    }
}

class ViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {

    static let fallbackURL = "https://aka.doubaocdn.com/s/GmkjPVBfjm"

    var webView: WKWebView!
    var server: LocalServer?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.043, green: 0.063, blue: 0.125, alpha: 1)

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaPlaybackRequiresUserAction = false
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")

        webView = WKWebView(frame: view.bounds, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.backgroundColor = UIColor(red: 0.043, green: 0.063, blue: 0.125, alpha: 1)
        webView.isOpaque = false
        view.addSubview(webView)

        // 优先使用打包在 App 内的离线页面 + 模型
        if let www = Bundle.main.resourceURL?.appendingPathComponent("www"),
           FileManager.default.fileExists(atPath: www.appendingPathComponent("index.html").path) {
            let s = LocalServer(root: www)
            s.start()
            server = s
            if let url = URL(string: "http://127.0.0.1:\(s.port)/index.html") {
                webView.load(URLRequest(url: url))
                return
            }
        }
        // 兼容旧包（无内置资源时走在线页面）
        if let url = URL(string: Self.fallbackURL) { webView.load(URLRequest(url: url)) }
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url,
           url.scheme == "tel" || url.scheme == "mailto" {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}
