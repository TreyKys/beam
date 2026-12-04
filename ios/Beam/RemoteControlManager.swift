import Foundation
import BeamCore

/// Polls ND Labs' remote control endpoints whenever internet happens to be
/// reachable, caches the latest policy in `UserDefaults`, and accepts relayed
/// policies from the Windows PC browser (`POST /api/control-sync`) so ND Labs
/// can deactivate or push an update even if only one of the two devices is online.
public final class RemoteControlManager: @unchecked Sendable {
    public static let primaryURL = URL(string: "https://neurodevlabs.cloud/beam/control.json")!
    public static let fallbackURL = URL(string: "https://raw.githubusercontent.com/TreyKys/beam/main/control.json")!

    private static let cacheKey = "app.ndlabs.beam.cachedControlConfig"

    private let lock = NSLock()
    private var currentConfig: AppControlConfig
    private let installedVersion: String

    public var onEvaluationChanged: ((ControlEvaluation, AppControlConfig) -> Void)?

    public init(installedVersion: String? = nil) {
        let ver = installedVersion
            ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            ?? "1.0.0"
        self.installedVersion = ver

        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           let cached = try? JSONDecoder().decode(AppControlConfig.self, from: data) {
            self.currentConfig = cached
        } else {
            self.currentConfig = AppControlConfig()
        }
    }

    public var versionString: String { installedVersion }

    public func currentSnapshot() -> (ControlEvaluation, AppControlConfig) {
        lock.lock()
        let cfg = currentConfig
        lock.unlock()
        return (AppControlEvaluator.evaluate(config: cfg, installedVersion: installedVersion), cfg)
    }

    /// Non-blocking remote check against ND Labs control plane (silent no-op when offline).
    @discardableResult
    public func refreshFromNDLabs() async -> Bool {
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.timeoutIntervalForRequest = 4.5
        sessionCfg.timeoutIntervalForResource = 6.0
        sessionCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: sessionCfg)
        defer { session.finishTasksAndInvalidate() }

        for base in [Self.primaryURL, Self.fallbackURL] {
            var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)
            comps?.queryItems = [URLQueryItem(name: "t", value: "\(Int(Date().timeIntervalSince1970))")]
            guard let url = comps?.url else { continue }
            do {
                let (data, resp) = try await session.data(from: url)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { continue }
                if applyIncomingJSON(data) {
                    return true
                }
            } catch {
                continue
            }
        }
        return false
    }

    /// Accepts a validated `AppControlConfig` JSON (either fetched directly or relayed from the PC browser).
    @discardableResult
    public func applyIncomingJSON(_ data: Data) -> Bool {
        guard let incoming = try? JSONDecoder().decode(AppControlConfig.self, from: data),
              incoming.product.lowercased() == "beam" else {
            return false
        }
        lock.lock()
        let changed = (incoming != currentConfig)
        currentConfig = incoming
        lock.unlock()

        if let encoded = try? JSONEncoder().encode(incoming) {
            UserDefaults.standard.set(encoded, forKey: Self.cacheKey)
        }
        if changed, let cb = onEvaluationChanged {
            let eval = AppControlEvaluator.evaluate(config: incoming, installedVersion: installedVersion)
            DispatchQueue.main.async { cb(eval, incoming) }
        }
        return true
    }
}
