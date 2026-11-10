import Foundation
import RFBCore

/// User-facing configuration, persisted to ~/Library/Preferences via UserDefaults and
/// overridable from the command line (so it also works headless under launchd).
struct ServerConfig {
    var port: Int = 5900
    var desktopName: String = "KMacVNC"
    var password: String?           // nil = no auth
    var viewOnly: Bool = false
    var localhostOnly: Bool = false
    var fps: Int = 30

    private static let d = UserDefaults.standard

    /// Bundle id before the move to the HKAI team; its settings are carried over once.
    static let legacyDomain = "com.seaovers.kmacvnc"

    /// One-time migration of preferences (port, altIsCommand, …) from the old bundle id.
    private static func migrateLegacyDefaults() {
        guard let id = Bundle.main.bundleIdentifier, id != legacyDomain,
              d.persistentDomain(forName: id) == nil,
              let old = d.persistentDomain(forName: legacyDomain), !old.isEmpty else { return }
        d.setPersistentDomain(old, forName: id)
        RFBLog.info("migrated preferences from \(legacyDomain)")
    }

    /// - Parameter includePassword: false for session agents — the daemon authenticates viewers, and
    ///   touching the keychain could raise an access prompt nobody can answer (login window).
    static func load(includePassword: Bool = true) -> ServerConfig {
        migrateLegacyDefaults()
        var c = ServerConfig()
        if d.object(forKey: "port") != nil { c.port = d.integer(forKey: "port") }
        if let n = d.string(forKey: "desktopName") { c.desktopName = n }
        // root (the pre-login agent) has no login keychain; it gets the password via --password-file.
        if includePassword, getuid() != 0, let p = KeychainPassword.load(), !p.isEmpty { c.password = p }
        c.viewOnly = d.bool(forKey: "viewOnly")
        c.localhostOnly = d.bool(forKey: "localhostOnly")
        if d.object(forKey: "fps") != nil { c.fps = max(1, d.integer(forKey: "fps")) }
        return c
    }

    func save() {
        ServerConfig.d.set(port, forKey: "port")
        ServerConfig.d.set(desktopName, forKey: "desktopName")
        ServerConfig.d.set(viewOnly, forKey: "viewOnly")
        ServerConfig.d.set(localhostOnly, forKey: "localhostOnly")
        ServerConfig.d.set(fps, forKey: "fps")
        if let p = password { KeychainPassword.save(p) } else { KeychainPassword.delete() }
    }

    /// Apply command-line overrides (used by the launchd/headless mode).
    mutating func applyArguments(_ args: [String]) {
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--port": i += 1; if i < args.count { port = Int(args[i]) ?? port }
            case "--name": i += 1; if i < args.count { desktopName = args[i] }
            case "--password": i += 1; if i < args.count { password = args[i] }
            case "--password-file":
                // First line of a root-only file (written by Scripts/install-prelogin.sh).
                i += 1
                if i < args.count, let text = try? String(contentsOfFile: args[i], encoding: .utf8),
                   let line = text.split(whereSeparator: \.isNewline).first, !line.isEmpty {
                    password = String(line)
                } else {
                    RFBLog.error("cannot read password file \(i < args.count ? args[i] : "(missing)") — refusing to run without auth")
                    exit(1)
                }
            case "--no-auth": password = nil
            case "--view-only": viewOnly = true
            case "--localhost": localhostOnly = true
            case "--fps": i += 1; if i < args.count { fps = Int(args[i]) ?? fps }
            default: break
            }
            i += 1
        }
    }

    var rfbConfig: RFBConfig { RFBConfig(desktopName: desktopName, password: password, viewOnly: viewOnly) }
}
