import Foundation
import RFBCore

/// Browser-based file transfer (RealVNC's in-viewer transfer is a proprietary extension its viewer
/// only offers to RealVNC Server). Serves a small page on `port`: list + download the files in
/// `folder`, upload new ones. Works from any browser, phones included.
///
/// HTTP Basic auth with the VNC password; never started without one. Plain HTTP like VNC itself —
/// meant for the LAN or a VPN, not the open internet.
final class FileTransferServer {
    let port: Int
    let folder: URL
    private let password: String
    private let localhostOnly: Bool
    private var listener: TCPListener?

    init(port: Int, password: String, localhostOnly: Bool, folder: URL) {
        self.port = port; self.password = password; self.localhostOnly = localhostOnly; self.folder = folder
    }

    /// Port = VNC port + 1000; folder ~/Downloads/KMacVNC (KMACVNC_TRANSFER_DIR overrides, for tests).
    /// Starts it and returns it, or nil when there is no password or the port is taken.
    static func start(for config: ServerConfig) -> FileTransferServer? {
        guard let pw = config.password, !pw.isEmpty else {
            RFBLog.info("file transfer off: no VNC password set")
            return nil
        }
        let folder = ProcessInfo.processInfo.environment["KMACVNC_TRANSFER_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/KMacVNC")
        let s = FileTransferServer(port: config.port + 1000, password: pw, localhostOnly: config.localhostOnly, folder: folder)
        do { try s.start() } catch {
            RFBLog.error("file transfer could not start: \(error)")
            return nil
        }
        return s
    }

    func start() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let l = try TCPListener(port: port, localhostOnly: localhostOnly)
        listener = l
        let t = Thread { [weak self] in
            while let conn = l.accept() {
                let worker = Thread { self?.serve(conn); conn.close() }
                worker.name = "FileTransfer"
                worker.start()
            }
        }
        t.name = "FileTransferAccept"
        t.start()
        RFBLog.info("file transfer on port \(port), folder \(folder.path)")
    }

    func stop() { listener?.close(); listener = nil }

    // MARK: HTTP (one request per connection)

    private func serve(_ conn: TCPConnection) {
        do {
            guard let req = try readHead(conn) else { return }
            guard authorized(req.headers["authorization"]) else {
                return try respond(conn, 401, "text/plain", Array("Authentication required".utf8),
                                   extra: ["WWW-Authenticate": "Basic realm=\"KMacVNC\", charset=\"UTF-8\""])
            }
            switch (req.method, req.path) {
            case ("GET", "/"):
                try respond(conn, 200, "text/html; charset=utf-8", Array(page().utf8))
            case ("GET", let p) where p.hasPrefix("/files/"):
                try download(conn, name: String(p.dropFirst("/files/".count)))
            case ("PUT", let p) where p.hasPrefix("/files/"):
                try upload(conn, name: String(p.dropFirst("/files/".count)), headers: req.headers)
            default:
                try respond(conn, 404, "text/plain", Array("Not found".utf8))
            }
        } catch {
            RFBLog.debug("file transfer [\(conn.peer)]: \(error)")
        }
    }

    private struct Request { let method: String; let path: String; let headers: [String: String] }

    private func readHead(_ conn: TCPConnection) throws -> Request? {
        var head = [UInt8]()
        while !head.suffix(4).elementsEqual([13, 10, 13, 10]) {
            head.append(try conn.readU8())
            if head.count > 16 * 1024 { return nil }   // oversized header: drop
        }
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let c = line.firstIndex(of: ":") else { continue }
            headers[line[..<c].lowercased()] = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        let path = String(parts[1]).removingPercentEncoding ?? String(parts[1])
        return Request(method: String(parts[0]), path: path, headers: headers)
    }

    private func authorized(_ header: String?) -> Bool {
        guard let h = header, h.hasPrefix("Basic "),
              let data = Data(base64Encoded: String(h.dropFirst(6))),
              let creds = String(data: data, encoding: .utf8),
              let colon = creds.firstIndex(of: ":") else { return false }
        // Any user name; the password is the VNC password.
        return Self.constantTimeEqual(Array(creds[creds.index(after: colon)...].utf8), Array(password.utf8))
    }

    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// A plain file name inside `folder` — no separators, no `..`, no hidden files — or nil.
    static func safeName(_ raw: String) -> String? {
        let n = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, n.count <= 255, !n.hasPrefix("."), !n.contains("/"), !n.contains("\\"),
              !n.contains("\0") else { return nil }
        return n
    }

    private func download(_ conn: TCPConnection, name: String) throws {
        guard let n = Self.safeName(name), let fh = try? FileHandle(forReadingFrom: folder.appendingPathComponent(n)),
              let size = try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(n).path)[.size] as? Int
        else { return try respond(conn, 404, "text/plain", Array("Not found".utf8)) }
        defer { try? fh.close() }
        let encoded = n.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file"
        try conn.write(Array(("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(size)\r\n" +
            "Content-Disposition: attachment; filename*=UTF-8''\(encoded)\r\nConnection: close\r\n\r\n").utf8))
        while let chunk = try fh.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try conn.write([UInt8](chunk))
        }
    }

    private func upload(_ conn: TCPConnection, name: String, headers: [String: String]) throws {
        guard let n = Self.safeName(name) else { return try respond(conn, 400, "text/plain", Array("Bad file name".utf8)) }
        guard let len = headers["content-length"].flatMap(Int.init), len >= 0 else {
            return try respond(conn, 411, "text/plain", Array("Content-Length required".utf8))
        }
        // Stream into a hidden temp file, then move into place under a non-clashing name, so a
        // dropped connection never leaves a half file and nothing existing is overwritten.
        let tmp = folder.appendingPathComponent(".upload-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        guard let out = try? FileHandle(forWritingTo: tmp) else {
            return try respond(conn, 500, "text/plain", Array("Cannot write".utf8))
        }
        var left = len
        do {
            while left > 0 {
                let chunk = try conn.readExact(min(left, 256 * 1024))
                try out.write(contentsOf: chunk)
                left -= chunk.count
            }
            try out.close()
        } catch {
            try? out.close(); try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        let dest = uniqueDestination(for: n)
        try FileManager.default.moveItem(at: tmp, to: dest)
        RFBLog.info("file transfer: received \(dest.lastPathComponent) (\(len) bytes) from \(conn.peer)")
        try respond(conn, 200, "text/plain; charset=utf-8", Array(dest.lastPathComponent.utf8))
    }

    private func uniqueDestination(for name: String) -> URL {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var url = folder.appendingPathComponent(name), i = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent(ext.isEmpty ? "\(base) (\(i))" : "\(base) (\(i)).\(ext)")
            i += 1
        }
        return url
    }

    private func respond(_ conn: TCPConnection, _ code: Int, _ type: String, _ body: [UInt8],
                         extra: [String: String] = [:]) throws {
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found",
                      411: "Length Required", 500: "Internal Server Error"][code] ?? "Error"
        var h = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        for (k, v) in extra { h += "\(k): \(v)\r\n" }
        try conn.write(Array((h + "\r\n").utf8) + body)
    }

    // MARK: Page

    private func page() -> String {
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".") && ((try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let rows = files.map { f -> String in
            let n = f.lastPathComponent
            let size = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize).map {
                ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? ""
            let href = "/files/" + (n.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/", "?", "#"])) ?? "")
            return "<li><a href=\"\(href)\" download>\(Self.html(n))</a> <small>\(size)</small></li>"
        }.joined()
        return """
        <!doctype html><html lang="zh"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>KMacVNC 文件传输</title>
        <style>body{font:16px -apple-system,system-ui,sans-serif;max-width:640px;margin:0 auto;padding:16px}
        li{padding:6px 0;word-break:break-all}small{color:#888}#s{margin-top:8px;color:#555}</style></head><body>
        <h2>KMacVNC 文件传输</h2>
        <p>上传到 Mac 的 <code>\(Self.html(folder.path))</code></p>
        <input type="file" id="f" multiple> <button onclick="up()">上传</button><div id="s"></div>
        <h3>下载</h3><ul>\(rows.isEmpty ? "<li><small>（文件夹为空）</small></li>" : rows)</ul>
        <script>
        async function up(){const fs=[...document.getElementById('f').files],s=document.getElementById('s');
         for(const f of fs){s.textContent='正在上传 '+f.name+' …';
          const r=await fetch('/files/'+encodeURIComponent(f.name),{method:'PUT',body:f});
          if(!r.ok){s.textContent='上传失败：'+f.name+'（'+r.status+'）';return}}
         s.textContent='完成';setTimeout(()=>location.reload(),600)}
        </script></body></html>
        """
    }

    private static func html(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
