import Foundation

public struct AppVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Accepts exactly `<major>.<minor>.<patch>` with decimal components.
    public init?(_ string: String) {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 6, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(part) else {
                return nil
            }
            numbers.append(value)
        }
        self.init(major: numbers[0], minor: numbers[1], patch: numbers[2])
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

/// Where the shared installer folder lives. Both values are embedded in Info.plist
/// at build time so the public source never names the internal location.
public struct AppUpdateLocation: Equatable, Sendable {
    public static let prefixKey = "ResAIUpdateCloudStoragePrefix"
    public static let relativePathKey = "ResAIUpdateRelativePath"

    public let cloudStoragePrefix: String
    public let relativePath: String

    public init(cloudStoragePrefix: String, relativePath: String) {
        self.cloudStoragePrefix = cloudStoragePrefix
        self.relativePath = relativePath
    }

    public static func resolve(infoDictionary: [String: Any]?) -> Result<AppUpdateLocation, AppUpdateDisabledReason> {
        let prefix = (infoDictionary?[prefixKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let relative = (infoDictionary?[relativePathKey] as? String)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines)) ?? ""
        guard !prefix.isEmpty else {
            return .failure(.missingInfoValue(prefixKey))
        }
        guard !relative.isEmpty else {
            return .failure(.missingInfoValue(relativePathKey))
        }
        guard !prefix.contains("/"),
              !relative.split(separator: "/").contains(where: { $0 == ".." }) else {
            return .failure(.invalidInfoValue)
        }
        return .success(AppUpdateLocation(cloudStoragePrefix: prefix, relativePath: relative))
    }
}

public enum AppUpdateDisabledReason: Error, Equatable, Sendable, CustomStringConvertible {
    case missingInfoValue(String)
    case invalidInfoValue
    case invalidCurrentVersion(String)
    case notAppBundle
    case currentAppNotTeamSigned

    public var description: String {
        switch self {
        case .missingInfoValue(let key): "Info.plist has no \(key)"
        case .invalidInfoValue: "Info.plist update location is invalid"
        case .invalidCurrentVersion(let value): "current version \"\(value)\" is not major.minor.patch"
        case .notAppBundle: "not running from an app bundle"
        case .currentAppNotTeamSigned: "running app has no team signature to compare against"
        }
    }
}

public struct AppUpdateCandidate: Equatable, Sendable {
    public let version: AppVersion
    public let dmgURL: URL

    public init(version: AppVersion, dmgURL: URL) {
        self.version = version
        self.dmgURL = dmgURL
    }

    /// The installer package published next to the disk image for the same version.
    public var pkgURL: URL {
        dmgURL.deletingLastPathComponent()
            .appendingPathComponent("\(AppUpdateScanner.artifactBaseName)-\(version).pkg")
    }
}

public enum AppUpdateScanner {
    public static let artifactBaseName = "ResponseAi"

    public static func version(fromDMGName name: String) -> AppVersion? {
        let prefix = "\(artifactBaseName)-"
        let suffix = ".dmg"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count > prefix.count + suffix.count else {
            return nil
        }
        return AppVersion(String(name.dropFirst(prefix.count).dropLast(suffix.count)))
    }

    /// Every synced root under CloudStorage whose name starts with the prefix.
    public static func updateFolders(
        cloudStorage: URL,
        location: AppUpdateLocation,
        fileManager: FileManager = .default
    ) -> [URL] {
        let entries = (try? fileManager.contentsOfDirectory(atPath: cloudStorage.path)) ?? []
        return entries
            .filter { $0.hasPrefix(location.cloudStoragePrefix) }
            .sorted()
            .map {
                cloudStorage.appendingPathComponent($0, isDirectory: true)
                    .appendingPathComponent(location.relativePath, isDirectory: true)
            }
    }

    public static func candidates(in folders: [URL], fileManager: FileManager = .default) -> [AppUpdateCandidate] {
        folders.flatMap { folder -> [AppUpdateCandidate] in
            let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
            return names.sorted().compactMap { name in
                guard let version = version(fromDMGName: name) else { return nil }
                return AppUpdateCandidate(version: version, dmgURL: folder.appendingPathComponent(name))
            }
        }
    }

    /// The highest version above `current`. On a tie the first folder wins.
    public static func select(from candidates: [AppUpdateCandidate], newerThan current: AppVersion) -> AppUpdateCandidate? {
        var best: AppUpdateCandidate?
        for candidate in candidates where candidate.version > current {
            if best == nil || candidate.version > best!.version {
                best = candidate
            }
        }
        return best
    }
}

/// What was read from the app inside a downloaded disk image.
public struct AppBundleFacts: Equatable, Sendable {
    public var signatureValid: Bool
    public var teamID: String?
    public var isAdHoc: Bool
    public var bundleIdentifier: String?
    public var shortVersion: String?

    public init(signatureValid: Bool, teamID: String?, isAdHoc: Bool, bundleIdentifier: String?, shortVersion: String?) {
        self.signatureValid = signatureValid
        self.teamID = teamID
        self.isAdHoc = isAdHoc
        self.bundleIdentifier = bundleIdentifier
        self.shortVersion = shortVersion
    }
}

public enum AppUpdateVerificationFailure: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidSignature
    case adHocSignature
    case teamMismatch(found: String?)
    case bundleIdentifierMismatch(found: String?)
    case versionMismatch(found: String?)
    case notNewer(found: AppVersion)

    public var description: String {
        switch self {
        case .invalidSignature: "codesign verification failed"
        case .adHocSignature: "ad-hoc signature"
        case .teamMismatch(let found): "team mismatch found=\(found ?? "none")"
        case .bundleIdentifierMismatch(let found): "bundle id mismatch found=\(found ?? "none")"
        case .versionMismatch(let found): "version mismatch found=\(found ?? "none")"
        case .notNewer(let found): "version \(found) is not newer"
        }
    }
}

public enum AppUpdateVerifier {
    public static func verify(
        _ facts: AppBundleFacts,
        candidate: AppUpdateCandidate,
        expectedTeamID: String,
        expectedBundleIdentifier: String,
        currentVersion: AppVersion
    ) -> Result<Void, AppUpdateVerificationFailure> {
        guard facts.signatureValid else { return .failure(.invalidSignature) }
        guard !facts.isAdHoc else { return .failure(.adHocSignature) }
        guard facts.teamID == expectedTeamID else { return .failure(.teamMismatch(found: facts.teamID)) }
        guard facts.bundleIdentifier == expectedBundleIdentifier else {
            return .failure(.bundleIdentifierMismatch(found: facts.bundleIdentifier))
        }
        guard let shortVersion = facts.shortVersion, let found = AppVersion(shortVersion),
              found == candidate.version else {
            return .failure(.versionMismatch(found: facts.shortVersion))
        }
        guard found > currentVersion else { return .failure(.notNewer(found: found)) }
        return .success(())
    }
}

public enum AppUpdateInstallDecision: Equatable, Sendable {
    case install
    case waitUntilIdle
    case requiresAdministrator
}

public enum AppUpdateInstallPolicy {
    public static func decide(isBusy: Bool, canReplaceBundle: Bool) -> AppUpdateInstallDecision {
        guard canReplaceBundle else { return .requiresAdministrator }
        return isBusy ? .waitUntilIdle : .install
    }
}

/// Remembers the version of the previous launch so an update can be announced once.
public struct AppUpdateLaunchRecord {
    public static let lastVersionKey = "update.lastLaunchedVersion"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// Returns the previous version when this launch runs a newer one.
    @discardableResult
    public func recordLaunch(version: String) -> String? {
        let previous = defaults.string(forKey: Self.lastVersionKey)
        defaults.set(version, forKey: Self.lastVersionKey)
        guard let previous, let old = AppVersion(previous), let new = AppVersion(version), new > old else {
            return nil
        }
        return previous
    }
}
