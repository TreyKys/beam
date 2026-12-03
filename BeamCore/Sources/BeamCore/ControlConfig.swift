import Foundation

/// Remote Control, Kill-Switch & Live Update policy fetched from ND Labs
/// (`https://neurodevlabs.cloud/beam/control.json` with GitHub fallback).
///
/// Works seamlessly with 100% offline transfers:
/// - Offline transfers work immediately out of the box (zero internet required).
/// - Whenever the iPhone or connected PC has internet, Beam silently checks
///   `control.json` and caches the signed/canonical policy locally.
/// - If ND Labs sets `status: "deactivated"` (or `"maintenance"`) or bumps
///   `minSupportedVersion` above the installed build, Beam immediately stops
///   the transfer server and displays ND Labs' message + update CTA.
public struct AppControlConfig: Codable, Equatable, Sendable {
    public enum OperationalStatus: String, Codable, Equatable, Sendable {
        case active
        case maintenance
        case deactivated
    }

    public var schemaVersion: Int
    public var product: String
    public var publisher: String
    public var status: OperationalStatus
    public var minSupportedVersion: String
    public var latestVersion: String
    public var forceUpdate: Bool
    public var downloadURL: String
    public var releaseNotes: String?
    public var bannerMessage: String?
    public var deactivationTitle: String?
    public var deactivationMessage: String?
    public var updatedAt: String?

    public init(
        schemaVersion: Int = 1,
        product: String = "Beam",
        publisher: String = "Product of ND Labs",
        status: OperationalStatus = .active,
        minSupportedVersion: String = "1.0.0",
        latestVersion: String = "1.0.0",
        forceUpdate: Bool = false,
        downloadURL: String = "https://neurodevlabs.cloud/beam/",
        releaseNotes: String? = nil,
        bannerMessage: String? = nil,
        deactivationTitle: String? = nil,
        deactivationMessage: String? = nil,
        updatedAt: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.product = product
        self.publisher = publisher
        self.status = status
        self.minSupportedVersion = minSupportedVersion
        self.latestVersion = latestVersion
        self.forceUpdate = forceUpdate
        self.downloadURL = downloadURL
        self.releaseNotes = releaseNotes
        self.bannerMessage = bannerMessage
        self.deactivationTitle = deactivationTitle
        self.deactivationMessage = deactivationMessage
        self.updatedAt = updatedAt
    }
}

public enum SemanticVersion: Comparable, Equatable, Sendable {
    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = parse(lhs)
        let b = parse(rhs)
        let count = max(a.count, b.count)
        for i in 0..<count {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av < bv { return .orderedAscending }
            if av > bv { return .orderedDescending }
        }
        return .orderedSame
    }

    public static func isOlder(_ current: String, than target: String) -> Bool {
        compare(current, target) == .orderedAscending
    }

    private static func parse(_ s: String) -> [Int] {
        let cleaned = s.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^v", with: "", options: .regularExpression)
        let core = cleaned.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? cleaned
        return core.split(separator: ".").map { Int($0) ?? 0 }
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool { false }
}

public enum ControlEvaluation: Equatable, Sendable {
    case allowed(updateAvailable: Bool, banner: String?, downloadURL: String, latestVersion: String)
    case blockedDeactivated(title: String, message: String, actionURL: String)
    case blockedForceUpdate(currentVersion: String, requiredVersion: String, latestVersion: String, downloadURL: String, notes: String?)
}

public enum AppControlEvaluator {
    public static func evaluate(config: AppControlConfig, installedVersion: String) -> ControlEvaluation {
        switch config.status {
        case .deactivated, .maintenance:
            let defaultTitle = config.status == .maintenance
                ? "Beam Is Temporarily Offline for Maintenance"
                : "This Build of Beam Has Been Deactivated"
            let defaultMsg = config.status == .maintenance
                ? "ND Labs is rolling out an infrastructure update. Check neurodevlabs.cloud/beam for status and the latest build."
                : "ND Labs has deactivated this release. Download the latest verified build from neurodevlabs.cloud/beam."
            return .blockedDeactivated(
                title: config.deactivationTitle?.nonEmpty ?? defaultTitle,
                message: config.deactivationMessage?.nonEmpty ?? defaultMsg,
                actionURL: config.downloadURL
            )

        case .active:
            let belowMin = SemanticVersion.isOlder(installedVersion, than: config.minSupportedVersion)
            let newerExists = SemanticVersion.isOlder(installedVersion, than: config.latestVersion)

            if belowMin || (config.forceUpdate && newerExists) {
                return .blockedForceUpdate(
                    currentVersion: installedVersion,
                    requiredVersion: config.minSupportedVersion,
                    latestVersion: config.latestVersion,
                    downloadURL: config.downloadURL,
                    notes: config.releaseNotes?.nonEmpty
                )
            }

            return .allowed(
                updateAvailable: newerExists,
                banner: config.bannerMessage?.nonEmpty,
                downloadURL: config.downloadURL,
                latestVersion: config.latestVersion
            )
        }
    }
}

private extension String {
    var nonEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
