import Foundation
import Security

// MARK: - Self-updater
//
// Checks the latest GitHub release, downloads KeyHaptics.zip, verifies that the new app is signed
// with the SAME identity as the running app, swaps the bundle and relaunches.
//
// Safety rules:
//  - only HTTPS URLs under the project's own releases are accepted
//  - the new app must satisfy the designated requirement of the running app (same bundle id + same
//    signing certificate), so a replaced or tampered zip is rejected
//  - the new app must be newer than the running one (no downgrades, no endless update loops)
//  - ad-hoc signed builds can't prove who made an update, so for them updates are disabled

enum UpdateState: Equatable {
    case idle
    case checking
    case upToDate
    case available(String)
    case working(String)      // downloading / installing this version
    case failed(String)
    case disabled(String)
}

final class Updater {
    struct Release { let version: String; let assetURL: URL }

    static let defaultAPI = URL(string: "https://api.github.com/repos/AitoreSailau/Key-Haptics/releases/latest")!
    static let defaultAssetPrefix = "https://github.com/AitoreSailau/Key-Haptics/releases/download/"
    static let assetName = "KeyHaptics.zip"

    private let apiURL: URL
    private let assetPrefix: String
    private let autoInstall: () -> Bool
    private let quit: () -> Void
    private let session = URLSession(configuration: .ephemeral)
    private let defaults = UserDefaults.standard
    private var release: Release?
    private var busy = false

    /// Always changed on the main thread
    private(set) var state: UpdateState = .idle {
        didSet { if state != oldValue { onChange?() } }
    }
    var onChange: (() -> Void)?

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    init(apiURL: URL = Updater.defaultAPI,
         assetPrefix: String = Updater.defaultAssetPrefix,
         autoInstall: @escaping () -> Bool,
         quit: @escaping () -> Void) {
        self.apiURL = apiURL
        self.assetPrefix = assetPrefix
        self.autoInstall = autoInstall
        self.quit = quit
        // The previous launch installed this version successfully
        if let pending = defaults.string(forKey: "updatePending"), !Updater.isNewer(pending, than: currentVersion) {
            defaults.removeObject(forKey: "updatePending")
        }
    }

    // MARK: Public API (main thread)

    func check() {
        guard !busy else { return }
        if let why = unsupportedReason() { state = .disabled(why); return }
        busy = true
        state = .checking
        var req = URLRequest(url: apiURL, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("KeyHaptics-Updater/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        session.dataTask(with: req) { [weak self] data, resp, err in
            DispatchQueue.main.async { self?.handleFeed(data, resp, err) }
        }.resume()
    }

    func install() {
        guard !busy, let rel = release else { return }
        if let why = unsupportedReason() { state = .disabled(why); return }
        busy = true
        state = .working(rel.version)
        let appPath = Bundle.main.bundlePath
        var req = URLRequest(url: rel.assetURL, timeoutInterval: 120)
        req.setValue("KeyHaptics-Updater/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        session.downloadTask(with: req) { [weak self] tmp, resp, err in
            guard let self = self else { return }
            // The temporary file disappears when this handler returns, so everything happens here
            let error = self.stage(tmp, resp, err, appPath: appPath)
            DispatchQueue.main.async {
                if let error = error {
                    self.busy = false
                    self.state = .failed(error)
                } else {
                    self.quit()          // the helper script swaps the bundle and relaunches the app
                }
            }
        }.resume()
    }

    // MARK: Feed

    private func handleFeed(_ data: Data?, _ response: URLResponse?, _ error: Error?) {
        busy = false
        guard error == nil, let http = response as? HTTPURLResponse else {
            state = .failed("нет связи с GitHub"); return
        }
        if http.statusCode == 404 { state = .upToDate; return }          // no releases yet
        guard http.statusCode == 200, let data = data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else {
            state = .failed("GitHub ответил \(http.statusCode)"); return
        }
        let version = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        guard Updater.isNewer(version, than: currentVersion) else { state = .upToDate; return }

        // The release may exist for a few seconds before the build attaches the zip: just wait
        let assets = json["assets"] as? [[String: Any]] ?? []
        guard let urlString = assets.first(where: { $0["name"] as? String == Updater.assetName })?["browser_download_url"] as? String,
              urlString.hasPrefix(assetPrefix), let assetURL = URL(string: urlString) else {
            state = .upToDate; return
        }
        release = Release(version: version, assetURL: assetURL)

        // We already tried to install exactly this version and ended up on the old one again
        if defaults.string(forKey: "updatePending") == version {
            defaults.removeObject(forKey: "updatePending")
            state = .failed("не удалось установить \(version) автоматически")
            return
        }
        if autoInstall() { install() } else { state = .available(version) }
    }

    // MARK: Install (background thread)

    /// Unpacks, verifies and stages the update, then starts the helper that swaps the bundle.
    /// Returns an error text, or nil when the helper is running and the app should quit.
    private func stage(_ tmp: URL?, _ response: URLResponse?, _ error: Error?, appPath: String) -> String? {
        guard error == nil, let tmp = tmp, (response as? HTTPURLResponse)?.statusCode == 200 else {
            return "не удалось скачать обновление"
        }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("keyhaptics-update-\(UUID().uuidString)")
        func bail(_ message: String) -> String { try? fm.removeItem(at: work); return message }

        let zip = work.appendingPathComponent("update.zip")
        let out = work.appendingPathComponent("new")
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            try fm.moveItem(at: tmp, to: zip)
        } catch { return bail("не удалось сохранить обновление") }

        guard Updater.run("/usr/bin/ditto", ["-x", "-k", zip.path, out.path]) == 0 else {
            return bail("архив не распаковывается")
        }
        let apps = ((try? fm.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "app" }
        guard apps.count == 1, let newApp = apps.first else { return bail("в архиве нет приложения") }

        guard let bundle = Bundle(url: newApp), bundle.bundleIdentifier == Bundle.main.bundleIdentifier else {
            return bail("в архиве другое приложение")
        }
        let newVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        guard Updater.isNewer(newVersion, than: currentVersion) else {
            return bail("версия в архиве (\(newVersion)) не новее текущей")
        }
        guard Updater.signatureMatchesRunningApp(newApp) else {
            return bail("подпись обновления не совпадает с подписью приложения")
        }

        // Wait for this process to exit, swap the bundles (rolling back on failure), relaunch
        let script = """
        OLD="$1"; NEW="$2"; WORK="$3"; PID="$4"
        n=0
        while kill -0 "$PID" 2>/dev/null && [ "$n" -lt 100 ]; do sleep 0.2; n=$((n+1)); done
        BAK="$OLD.update-backup"
        rm -rf "$BAK"
        if mv "$OLD" "$BAK"; then
          if mv "$NEW" "$OLD"; then rm -rf "$BAK"; else mv "$BAK" "$OLD"; fi
        fi
        rm -rf "$WORK"
        xattr -dr com.apple.quarantine "$OLD" 2>/dev/null
        open "$OLD"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "sh", appPath, newApp.path, work.path, String(getpid())]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        defaults.set(newVersion, forKey: "updatePending")
        do { try p.run() } catch {
            defaults.removeObject(forKey: "updatePending")
            return bail("не удалось запустить установку")
        }
        return nil
    }

    // MARK: Checks

    /// nil when this copy of the app can update itself, otherwise the reason why not
    private func unsupportedReason() -> String? {
        let path = Bundle.main.bundlePath
        guard path.hasSuffix(".app"), !currentVersion.isEmpty else { return "приложение запущено не из .app" }
        if path.contains("/AppTranslocation/") { return "перенесите приложение в «Программы» и откройте заново" }
        let parent = (path as NSString).deletingLastPathComponent
        guard FileManager.default.isWritableFile(atPath: parent) else { return "нет прав на запись в \(parent)" }
        guard Updater.hasStableSignature() else { return "сборка без постоянной подписи" }
        return nil
    }

    private static func staticCode(_ url: URL) -> SecStaticCode? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess else { return nil }
        return code
    }

    /// Ad-hoc signatures only identify one exact build, so they can't tell a genuine update from a fake one
    private static func hasStableSignature() -> Bool {
        guard let code = staticCode(Bundle.main.bundleURL),
              SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let flags = dict[kSecCodeInfoFlags as String] as? UInt32 else { return false }
        return flags & SecCodeSignatureFlags.adhoc.rawValue == 0
    }

    /// The new app must satisfy the designated requirement of the running one: same identifier and same certificate
    static func signatureMatchesRunningApp(_ newApp: URL) -> Bool {
        guard let current = staticCode(Bundle.main.bundleURL), let candidate = staticCode(newApp) else { return false }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(current, [], &requirement) == errSecSuccess, let req = requirement else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        return SecStaticCodeCheckValidity(candidate, flags, req) == errSecSuccess
    }

    // MARK: Helpers

    /// "1.10" is newer than "1.9"; a leading "v" and anything after the digits of a part are ignored
    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            s.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    private static func run(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
