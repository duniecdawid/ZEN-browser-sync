import AppKit
import CryptoKit

struct SyncConfig: Codable {
    var firstRunDone: Bool
    var currentVersionId: String?
    var serverEnabled: Bool
    var serverPort: Int
    /// Optional address for the Link Server to bind, e.g. "127.0.0.1" to keep it local-only
    /// (behind a reverse proxy such as Tailscale Serve). nil = all interfaces (default).
    var serverBindAddress: String?
    
    enum CodingKeys: String, CodingKey {
        case firstRunDone
        case currentVersionId
        case serverEnabled
        case serverPort
        case serverBindAddress
    }
    
    init(firstRunDone: Bool, currentVersionId: String? = nil, serverEnabled: Bool = false, serverPort: Int = 7878, serverBindAddress: String? = nil) {
        self.firstRunDone = firstRunDone
        self.currentVersionId = currentVersionId
        self.serverEnabled = serverEnabled
        self.serverPort = serverPort
        self.serverBindAddress = serverBindAddress
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.firstRunDone = try container.decode(Bool.self, forKey: .firstRunDone)
        self.currentVersionId = try container.decodeIfPresent(String.self, forKey: .currentVersionId)
        self.serverEnabled = try container.decodeIfPresent(Bool.self, forKey: .serverEnabled) ?? false
        self.serverPort = try container.decodeIfPresent(Int.self, forKey: .serverPort) ?? 7878
        self.serverBindAddress = try container.decodeIfPresent(String.self, forKey: .serverBindAddress)
    }
}

struct VersionEntry: Codable {
    let id: String          // "2026-03-19-001"
    let timestamp: String   // ISO 8601
    let machineId: String
    // Payload fingerprint of zen-sessions.jsonlz4 at push time. Optional for backward
    // compatibility: manifests written before this fix decode with these as nil, and the
    // pull falls back to a best-effort (download-only) check in that case.
    var sessionSize: Int? = nil
    var sessionHash: String? = nil
}

struct VersionManifest: Codable {
    var schemaVersion: Int = 1
    var latest: VersionEntry?
}

final class SyncEngine {
    static let zenBundleID = "app.zen-browser.zen"

    /// Human-readable reason for the most recent sync failure, surfaced in notifications.
    static var lastError: String?

    static let iCloudFolder: URL = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/ZenSync")
    }()

    static let manifestFile: URL = {
        iCloudFolder.appendingPathComponent("manifest.json")
    }()

    static let configFile: URL = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".zensync/config.json")
    }()

    // MARK: - Path Resolution

    static func zenProfilePath() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let zenDir = home.appendingPathComponent("Library/Application Support/zen")
        let profilesDir = zenDir.appendingPathComponent("Profiles")

        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: profilesDir,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            Logger.shared.log("Zen Profiles directory not found", level: .error)
            return nil
        }

        // Candidate set: the profiles Zen actually launches per install (from installs.ini),
        // falling back to any folder matching the ".Default (release)" naming convention.
        let installDefaults = installsDefaultProfiles(zenDir: zenDir)
        var candidates = installDefaults.isEmpty
            ? []
            : contents.filter { installDefaults.contains($0.lastPathComponent) }
        if candidates.isEmpty {
            candidates = contents.filter { $0.lastPathComponent.contains(".Default (release)") }
        }

        if candidates.isEmpty {
            Logger.shared.log("No Zen profile candidates found", level: .error)
            return nil
        }
        if candidates.count == 1 {
            Logger.shared.log("Resolved profile: \(candidates[0].lastPathComponent)")
            return candidates[0]
        }

        // Multiple candidates: pick the genuinely-live one by the most recent NEVER-SYNCED
        // browsing artifact. rsync excludes cookies/places/favicons, so their mtimes reflect
        // real browsing — unlike prefs.js, which sync itself rewrites (making it a circular,
        // unreliable signal that could flip to a dead profile).
        let best = candidates.max { profileLiveness($0) < profileLiveness($1) }
        if let best = best {
            Logger.shared.log("Resolved profile (live activity): \(best.lastPathComponent)")
            return best
        }
        return candidates.first
    }

    /// Most recent modification time of a never-synced browsing artifact in `profile`,
    /// preferring rsync-excluded files over prefs.js. `.distantPast` if none exist.
    private static func profileLiveness(_ profile: URL) -> Date {
        let livenessFiles = ["cookies.sqlite", "places.sqlite", "favicons.sqlite", "prefs.js"]
        for name in livenessFiles {
            let f = profile.appendingPathComponent(name)
            if let date = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                return date
            }
        }
        return .distantPast
    }

    /// Parse installs.ini for the `Default=Profiles/<name>` entries — the profile folder
    /// Zen launches for each install. Returns the last path components (folder names).
    private static func installsDefaultProfiles(zenDir: URL) -> Set<String> {
        let installs = zenDir.appendingPathComponent("installs.ini")
        guard let text = try? String(contentsOf: installs, encoding: .utf8) else { return [] }
        var result: Set<String> = []
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("Default=") else { continue }
            let value = String(line.dropFirst("Default=".count))   // "Profiles/<name>"
            if let name = value.split(separator: "/").last {
                result.insert(String(name))
            }
        }
        return result
    }

    // MARK: - rsync

    @discardableResult
    static func runRsync(source: URL, destination: URL) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: destination, withIntermediateDirectories: true)

        let sourcePath = source.path.hasSuffix("/") ? source.path : source.path + "/"
        let destPath = destination.path.hasSuffix("/") ? destination.path : destination.path + "/"

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/rsync")
        process.arguments = [
            "-a", "--delete",
            "--exclude=cache/",
            "--include=storage/",
            "--include=storage/default/",
            "--include=storage/default/chrome/",
            "--include=storage/default/chrome/**",
            "--exclude=storage/**",
            "--exclude=sessionstore-backups/",
            "--exclude=sessionstore-logs/",
            "--exclude=crashes/",
            "--exclude=datareporting/",
            "--exclude=gmp-*/",
            "--exclude=security_state/",
            "--exclude=*.lock",
            "--exclude=.parentlock",
            "--exclude=*.sqlite-wal",
            "--exclude=*.sqlite-journal",
            "--exclude=places.sqlite",
            "--exclude=favicons.sqlite",
            "--exclude=cookies.sqlite",
            "--exclude=formhistory.sqlite",
            "--exclude=sessionstore.jsonlz4",
            "--exclude=sessionCheckpoints.json",
            "--exclude=extensions.json",
            "--exclude=weave/",
            "--exclude=key4.db",
            "--exclude=cert9.db",
            "--exclude=manifest.json",
            sourcePath,
            destPath
        ]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            Logger.shared.log("rsync failed to launch: \(error.localizedDescription)", level: .error)
            return false
        }

        if process.terminationStatus != 0 {
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            Logger.shared.log("rsync exited with status \(process.terminationStatus): \(output)", level: .error)
            return false
        }
        return true
    }

    static func cleanICloudStorageLegacy() {
        let fm = FileManager.default
        let storageDir = iCloudFolder.appendingPathComponent("storage")
        let junk = [
            storageDir.appendingPathComponent("permanent"),
            storageDir.appendingPathComponent("temporary"),
            storageDir.appendingPathComponent("ls-archive.sqlite"),
        ]
        for url in junk {
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
                Logger.shared.log("Cleaned legacy iCloud file: \(url.lastPathComponent)")
            }
        }
    }

    // MARK: - iCloud readiness & payload fingerprint

    /// SHA256 hex + byte size of `zen-sessions.jsonlz4` inside `folder`. nil if absent/unreadable.
    static func sessionFingerprint(in folder: URL) -> (size: Int, hash: String)? {
        let url = folder.appendingPathComponent("zen-sessions.jsonlz4")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (data.count, hex)
    }

    /// Force every item under `iCloudFolder` to download and wait until they all report
    /// `.current`, or `timeout` elapses. iCloud delivers tiny files (manifest.json) almost
    /// instantly but lags on the ~9 MB zen-sessions.jsonlz4; this closes that gap before a pull.
    /// Returns true when everything is current. Must run off the main thread (it blocks).
    @discardableResult
    static func ensureICloudDownloaded(timeout: TimeInterval = 120) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: iCloudFolder.path) else { return true }
        let keys: Set<URLResourceKey> = [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
        let deadline = Date().addingTimeInterval(timeout)

        func realURL(_ url: URL) -> URL {
            let name = url.lastPathComponent
            guard name.hasPrefix("."), name.hasSuffix(".icloud") else { return url }
            let real = String(name.dropFirst().dropLast(".icloud".count))
            return url.deletingLastPathComponent().appendingPathComponent(real)
        }

        func pass() -> Bool {
            guard let en = fm.enumerator(at: iCloudFolder, includingPropertiesForKeys: Array(keys)) else { return true }
            var ready = true
            for case let url as URL in en {
                let name = url.lastPathComponent
                // Not-yet-downloaded placeholder: trigger the real item and keep waiting.
                if name.hasPrefix("."), name.hasSuffix(".icloud") {
                    try? fm.startDownloadingUbiquitousItem(at: realURL(url))
                    ready = false
                    continue
                }
                let vals = try? url.resourceValues(forKeys: keys)
                guard vals?.isUbiquitousItem == true else { continue }   // already local
                // `.downloaded` (not `.current`) means an old local copy exists but a newer
                // version is still coming down — exactly today's stale-payload case. A nil
                // status (e.g. directories) is not a definite signal, so don't block on it —
                // the fingerprint check in pullVersioned is the real guarantee.
                if let status = vals?.ubiquitousItemDownloadingStatus, status != .current {
                    try? fm.startDownloadingUbiquitousItem(at: url)
                    ready = false
                }
            }
            return ready
        }

        while Date() < deadline {
            if pass() { return true }
            Thread.sleep(forTimeInterval: 2)
        }
        return pass()
    }

    private static func push() -> Bool {
        guard let profile = zenProfilePath() else {
            Logger.shared.log("Cannot push: Zen profile not found", level: .error)
            return false
        }
        cleanICloudStorageLegacy()
        Logger.shared.log("Pushing profile to iCloud")
        return runRsync(source: profile, destination: iCloudFolder)
    }

    private static func pull() -> Bool {
        guard let profile = zenProfilePath() else {
            Logger.shared.log("Cannot pull: Zen profile not found", level: .error)
            return false
        }
        if hasICloudStubs() {
            Logger.shared.log("iCloud stubs detected, skipping pull", level: .warning)
            return false
        }
        Logger.shared.log("Pulling iCloud to profile")
        return runRsync(source: iCloudFolder, destination: profile)
    }

    // MARK: - Versioned Sync

    static func pushVersioned() -> Bool {
        guard push() else { return false }

        // Strip regular open tabs from the iCloud copy (keep only pinned/essential) BEFORE
        // fingerprinting, so the manifest hash matches the bytes pullers receive. Reads the local
        // profile, never modifies it. On failure the full rsync'd file is left in place.
        if let profile = zenProfilePath() {
            LinkExporter.writeFilteredSessionToICloud(profileURL: profile, iCloudFolder: iCloudFolder)
        }

        var manifest = readManifest()
        let versionId = nextVersionId(manifest: manifest)
        var entry = VersionEntry(
            id: versionId,
            timestamp: ISO8601DateFormatter().string(from: Date()),
            machineId: Host.current().localizedName ?? "Unknown"
        )
        // Fingerprint the just-uploaded payload so pullers can prove the bytes they receive
        // actually correspond to this version (defeats the manifest/payload propagation race).
        if let fp = sessionFingerprint(in: iCloudFolder) {
            entry.sessionSize = fp.size
            entry.sessionHash = fp.hash
        }
        manifest.latest = entry
        writeManifest(manifest)

        var config = readConfig()
        config.currentVersionId = versionId
        writeConfig(config)

        Logger.shared.log("Pushed version \(versionId)")
        LinkExporter.exportLinks()
        return true
    }

    static func pullVersioned() -> Bool {
        lastError = nil
        let deadline = Date().addingTimeInterval(180)

        // Gate: force-download and wait until the local iCloud copy actually matches the
        // manifest's payload fingerprint before copying anything or stamping a version.
        // This is the core fix — never stamp a version onto bytes that don't belong to it.
        while true {
            ensureICloudDownloaded(timeout: 60)
            let manifest = readManifest()
            guard let latest = manifest.latest else { break }   // empty iCloud — nothing to verify

            if let expectedHash = latest.sessionHash {
                if let fp = sessionFingerprint(in: iCloudFolder),
                   fp.size == latest.sessionSize, fp.hash == expectedHash {
                    break                                       // payload matches manifest → safe
                }
            } else if !hasICloudStubs() {
                break                                           // pre-fix manifest, fully downloaded → best effort
            }

            if Date() >= deadline {
                lastError = "iCloud still syncing \(latest.id) — try again shortly"
                Logger.shared.log("Pull aborted: iCloud payload for \(latest.id) not delivered before timeout", level: .warning)
                return false
            }
            Thread.sleep(forTimeInterval: 2)
        }

        guard pull() else { return false }

        let manifest = readManifest()
        var config = readConfig()
        config.currentVersionId = manifest.latest?.id
        writeConfig(config)

        Logger.shared.log("Pulled version \(manifest.latest?.id ?? "unknown")")
        return true
    }

    // MARK: - Manifest

    static func readManifest() -> VersionManifest {
        guard let data = try? Data(contentsOf: manifestFile),
              let manifest = try? JSONDecoder().decode(VersionManifest.self, from: data) else {
            return VersionManifest()
        }
        return manifest
    }

    static func writeManifest(_ manifest: VersionManifest) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(manifest) else { return }
        try? FileManager.default.createDirectory(
            at: iCloudFolder,
            withIntermediateDirectories: true
        )
        try? data.write(to: manifestFile)
    }

    static func nextVersionId(manifest: VersionManifest) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let today = df.string(from: Date())

        if let latestId = manifest.latest?.id,
           latestId.hasPrefix(today),
           let lastPart = latestId.split(separator: "-").last,
           let num = Int(lastPart) {
            return String(format: "%@-%03d", today, num + 1)
        }
        return "\(today)-001"
    }

    static func latestICloudVersion() -> VersionEntry? {
        readManifest().latest
    }

    static func hasNewerVersion() -> Bool {
        let config = readConfig()
        guard let remoteId = readManifest().latest?.id else { return false }
        return config.currentVersionId != remoteId
    }

    // MARK: - Migration

    static func migrateIfNeeded() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: iCloudFolder.path),
              !iCloudFolderIsEmpty(),
              !fm.fileExists(atPath: manifestFile.path) else { return }

        Logger.shared.log("Migrating existing iCloud data to versioned format")

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let versionId = "\(df.string(from: Date()))-001"

        let entry = VersionEntry(
            id: versionId,
            timestamp: ISO8601DateFormatter().string(from: Date()),
            machineId: Host.current().localizedName ?? "Unknown"
        )
        var manifest = VersionManifest()
        manifest.latest = entry
        writeManifest(manifest)

        var config = readConfig()
        config.currentVersionId = versionId
        writeConfig(config)

        Logger.shared.log("Migration complete: assigned version \(versionId)")
    }

    // MARK: - iCloud Stubs

    static func hasICloudStubs() -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: iCloudFolder,
            includingPropertiesForKeys: nil
        ) else { return false }

        for case let fileURL as URL in enumerator {
            if fileURL.lastPathComponent.hasPrefix(".") && fileURL.lastPathComponent.hasSuffix(".icloud") {
                return true
            }
        }
        return false
    }


    // MARK: - Zen Process

    static func isZenRunning() -> Bool {
        !NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == zenBundleID }.isEmpty
    }

    static func quitZen(completion: @escaping (Bool) -> Void) {
        guard let zenApp = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == zenBundleID
        }) else {
            completion(true)
            return
        }

        zenApp.terminate()

        var elapsed: TimeInterval = 0
        let interval: TimeInterval = 0.5
        Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { timer in
            elapsed += interval
            if zenApp.isTerminated {
                timer.invalidate()
                completion(true)
            } else if elapsed >= 10 {
                timer.invalidate()
                completion(false)
            }
        }
    }

    static func launchZen() {
        let config = NSWorkspace.OpenConfiguration()
        let zenURL = URL(fileURLWithPath: "/Applications/Zen.app")
        NSWorkspace.shared.openApplication(at: zenURL, configuration: config) { _, error in
            if let error = error {
                Logger.shared.log("Failed to launch Zen: \(error.localizedDescription)", level: .error)
            }
        }
    }

    // MARK: - Config

    static func readConfig() -> SyncConfig {
        guard let data = try? Data(contentsOf: configFile),
              let config = try? JSONDecoder().decode(SyncConfig.self, from: data) else {
            return SyncConfig(firstRunDone: false)
        }
        return config
    }

    static func writeConfig(_ config: SyncConfig) {
        try? FileManager.default.createDirectory(
            at: configFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if let data = try? JSONEncoder().encode(config) {
            try? data.write(to: configFile)
        }
    }

    // MARK: - iCloud Folder State

    static func iCloudFolderIsEmpty() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: iCloudFolder.path) else { return true }
        guard let contents = try? fm.contentsOfDirectory(atPath: iCloudFolder.path) else { return true }
        return contents.isEmpty
    }
}
