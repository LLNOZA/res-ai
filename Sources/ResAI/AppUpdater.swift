import AppKit
import Foundation
import ResAICore

/// A downloaded update: the local copy of the disk image and the app taken out of it.
struct AppUpdateWorkspace: Equatable, Sendable {
    let candidate: AppUpdateCandidate
    let directory: URL
    let dmgURL: URL
    var stagedAppURL: URL?
}

/// Every file-system and process side effect of the updater, replaceable in tests.
protocol AppUpdateOperations: Sendable {
    func discoverCandidates(location: AppUpdateLocation, cloudStorage: URL) async -> (folders: [URL], candidates: [AppUpdateCandidate])
    func copyToTemporary(_ candidate: AppUpdateCandidate) async throws -> AppUpdateWorkspace
    func extractApp(_ workspace: AppUpdateWorkspace) async throws -> AppUpdateWorkspace
    func inspect(appAt url: URL) async -> AppBundleFacts
    func canReplaceBundle(at url: URL) -> Bool
    func fileExists(at url: URL) -> Bool
    func install(_ workspace: AppUpdateWorkspace, replacing bundle: URL) async throws
    func discard(_ workspace: AppUpdateWorkspace)
    @MainActor func relaunch(bundle: URL) throws
    @MainActor func revealInFinder(_ url: URL)
}

@MainActor
final class AppUpdater {
    struct Configuration: Equatable {
        var location: AppUpdateLocation
        var currentVersion: AppVersion
        var teamID: String
        var bundleIdentifier: String
        var bundleURL: URL
        var cloudStorageURL: URL
    }

    enum Status: Equatable {
        case idle
        case disabled(String)
        case checking
        case upToDate
        case preparing(AppVersion)
        case waitingForIdle(AppVersion)
        case installing(AppVersion)
        case requiresAdministrator(AppVersion, pkg: URL?)
        case failed(String)
        case updated(String)

        var menuTitle: String? {
            switch self {
            case .idle, .upToDate, .disabled:
                nil
            case .checking:
                "アップデートを確認中…"
            case .preparing(let version):
                "\(version) を準備中…"
            case .waitingForIdle(let version):
                "\(version) を操作の終了後に入れます"
            case .installing(let version):
                "\(version) に更新中…"
            case .requiresAdministrator(let version, let pkg):
                pkg == nil
                    ? "\(version) の更新には管理者権限が必要です"
                    : "\(version) の更新には管理者権限が必要です — PKG を表示"
            case .failed:
                "アップデートに失敗しました（ログを確認）"
            case .updated(let version):
                "\(version) に更新しました"
            }
        }
    }

    static let initialDelay: TimeInterval = 60
    static let checkInterval: TimeInterval = 6 * 60 * 60
    static let busyRetryDelay: TimeInterval = 15

    private let configuration: Result<Configuration, AppUpdateDisabledReason>
    private let operations: any AppUpdateOperations
    private let isBusy: () -> Bool
    private let scheduleRetry: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private let log: (String) -> Void
    private var pending: AppUpdateWorkspace?
    private var isChecking = false
    private var retryScheduled = false
    private var loggedWaitingVersion: AppVersion?
    private var notifiedAdministratorVersion: AppVersion?
    private var scheduleTask: Task<Void, Never>?

    private(set) var status: Status = .idle {
        didSet {
            if status != oldValue { onStatusChange?(status) }
        }
    }

    var onStatusChange: ((Status) -> Void)?
    var onNotice: ((HUDMessage) -> Void)?

    init(
        configuration: Result<Configuration, AppUpdateDisabledReason>,
        operations: any AppUpdateOperations,
        isBusy: @escaping () -> Bool,
        scheduleRetry: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, action in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                action()
            }
        },
        log: @escaping (String) -> Void = { AppLog.write($0) }
    ) {
        self.configuration = configuration
        self.operations = operations
        self.isBusy = isBusy
        self.scheduleRetry = scheduleRetry
        self.log = log
        if case .failure(let reason) = configuration {
            status = .disabled(reason.description)
        }
    }

    static func configuration(
        infoDictionary: [String: Any]?,
        bundleURL: URL,
        signingIdentity: CodeSigningIdentity,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Result<Configuration, AppUpdateDisabledReason> {
        let location: AppUpdateLocation
        switch AppUpdateLocation.resolve(infoDictionary: infoDictionary) {
        case .success(let value): location = value
        case .failure(let reason): return .failure(reason)
        }
        let versionString = infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        guard let currentVersion = AppVersion(versionString) else {
            return .failure(.invalidCurrentVersion(versionString))
        }
        guard bundleURL.pathExtension == "app",
              let bundleIdentifier = infoDictionary?["CFBundleIdentifier"] as? String else {
            return .failure(.notAppBundle)
        }
        guard !signingIdentity.isAdHoc, let teamID = signingIdentity.teamID, !teamID.isEmpty else {
            return .failure(.currentAppNotTeamSigned)
        }
        return .success(Configuration(
            location: location,
            currentVersion: currentVersion,
            teamID: teamID,
            bundleIdentifier: bundleIdentifier,
            bundleURL: bundleURL,
            cloudStorageURL: homeDirectory
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("CloudStorage", isDirectory: true)
        ))
    }

    /// Logs the reason when disabled, otherwise checks after a minute and then every six hours.
    func start() {
        if case .failure(let reason) = configuration {
            log("auto update disabled: \(reason.description)")
            return
        }
        scheduleTask?.cancel()
        scheduleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.initialDelay))
            while !Task.isCancelled {
                await self?.checkNow(manual: false)
                try? await Task.sleep(for: .seconds(Self.checkInterval))
            }
        }
    }

    func stop() {
        scheduleTask?.cancel()
        scheduleTask = nil
    }

    /// Announces once that this launch runs a newer version than the previous one.
    func recordLaunch(version: String, defaults: UserDefaults) {
        guard let previous = AppUpdateLaunchRecord(defaults: defaults).recordLaunch(version: version) else {
            return
        }
        log("app updated from \(previous) to \(version)")
        status = .updated(version)
        onNotice?(HUDMessage(title: "\(version) に更新しました", tone: .success, duration: 3.0))
    }

    func checkNow(manual: Bool) async {
        let configuration: Configuration
        switch self.configuration {
        case .success(let value):
            configuration = value
        case .failure(let reason):
            log("update check skipped manual=\(manual): auto update disabled: \(reason.description)")
            if manual {
                onNotice?(HUDMessage(title: "自動アップデートは無効です", detail: reason.description, tone: .warning, duration: 3.0))
            }
            return
        }
        guard !isChecking else {
            log("update check skipped manual=\(manual): already running")
            return
        }
        if pending != nil {
            await attemptPendingInstall()
            return
        }
        isChecking = true
        defer { isChecking = false }

        status = .checking
        log("update check started manual=\(manual) current=\(configuration.currentVersion)")
        let discovery = await operations.discoverCandidates(
            location: configuration.location,
            cloudStorage: configuration.cloudStorageURL
        )
        let versions = discovery.candidates.map(\.version.description).joined(separator: ",")
        log("update check folders=\(discovery.folders.count) found=[\(versions)]")

        guard let candidate = AppUpdateScanner.select(from: discovery.candidates, newerThan: configuration.currentVersion) else {
            log("update check: no version newer than \(configuration.currentVersion)")
            status = .upToDate
            if manual {
                onNotice?(HUDMessage(title: "最新です", detail: "\(configuration.currentVersion)", tone: .success, duration: 2.5))
            }
            return
        }
        log("update selected version=\(candidate.version) file=\(candidate.dmgURL.lastPathComponent)")

        guard operations.canReplaceBundle(at: configuration.bundleURL) else {
            requireAdministrator(for: candidate, configuration: configuration)
            return
        }

        status = .preparing(candidate.version)
        if manual {
            onNotice?(HUDMessage(title: "\(candidate.version) を準備中", tone: .loading, duration: 2.5))
        }
        var workspace: AppUpdateWorkspace?
        do {
            log("update copying disk image version=\(candidate.version)")
            let copied = try await operations.copyToTemporary(candidate)
            workspace = copied
            log("update disk image copied; mounting")
            let extracted = try await operations.extractApp(copied)
            workspace = extracted
            guard let stagedAppURL = extracted.stagedAppURL else {
                throw AppUpdateError.appMissing
            }
            let facts = await operations.inspect(appAt: stagedAppURL)
            log("update inspected signatureValid=\(facts.signatureValid) team=\(facts.teamID ?? "none") adhoc=\(facts.isAdHoc) bundle=\(facts.bundleIdentifier ?? "none") version=\(facts.shortVersion ?? "none")")
            switch AppUpdateVerifier.verify(
                facts,
                candidate: candidate,
                expectedTeamID: configuration.teamID,
                expectedBundleIdentifier: configuration.bundleIdentifier,
                currentVersion: configuration.currentVersion
            ) {
            case .success:
                log("update verified version=\(candidate.version)")
            case .failure(let failure):
                throw AppUpdateError.verification(failure)
            }
            pending = extracted
        } catch {
            log("update preparation failed version=\(candidate.version): \(error.localizedDescription)")
            if let workspace { operations.discard(workspace) }
            status = .failed(error.localizedDescription)
            if manual {
                onNotice?(HUDMessage(title: "アップデートに失敗しました", detail: error.localizedDescription, tone: .error, duration: 3.5))
            }
            return
        }
        await attemptPendingInstall()
    }

    func attemptPendingInstall() async {
        retryScheduled = false
        guard let workspace = pending, case .success(let configuration) = configuration else {
            return
        }
        let version = workspace.candidate.version
        switch AppUpdateInstallPolicy.decide(
            isBusy: isBusy(),
            canReplaceBundle: operations.canReplaceBundle(at: configuration.bundleURL)
        ) {
        case .requiresAdministrator:
            pending = nil
            operations.discard(workspace)
            requireAdministrator(for: workspace.candidate, configuration: configuration)
        case .waitUntilIdle:
            if loggedWaitingVersion != version {
                loggedWaitingVersion = version
                log("update waiting version=\(version): recording, dictation or a shortcut is in progress")
            }
            status = .waitingForIdle(version)
            scheduleRetryIfNeeded()
        case .install:
            status = .installing(version)
            log("update installing version=\(version) into \(configuration.bundleURL.lastPathComponent)")
            do {
                try await operations.install(workspace, replacing: configuration.bundleURL)
            } catch {
                pending = nil
                operations.discard(workspace)
                log("update install failed version=\(version): \(error.localizedDescription)")
                status = .failed(error.localizedDescription)
                return
            }
            pending = nil
            operations.discard(workspace)
            log("update installed version=\(version)")
            relaunchWhenIdle(version: version, bundleURL: configuration.bundleURL)
        }
    }

    /// The new bundle is already in place; only the restart waits for running work.
    private func relaunchWhenIdle(version: AppVersion, bundleURL: URL) {
        guard !isBusy() else {
            log("update relaunch waiting version=\(version): operation in progress")
            scheduleRetry(Self.busyRetryDelay) { [weak self] in
                self?.relaunchWhenIdle(version: version, bundleURL: bundleURL)
            }
            return
        }
        log("update relaunching into version=\(version)")
        AppLog.flushSync()
        do {
            try operations.relaunch(bundle: bundleURL)
        } catch {
            log("update relaunch failed version=\(version): \(error.localizedDescription)")
            status = .failed(error.localizedDescription)
        }
    }

    private func scheduleRetryIfNeeded() {
        guard !retryScheduled else { return }
        retryScheduled = true
        scheduleRetry(Self.busyRetryDelay) { [weak self] in
            guard let self else { return }
            Task { @MainActor in await self.attemptPendingInstall() }
        }
    }

    private func requireAdministrator(for candidate: AppUpdateCandidate, configuration: Configuration) {
        let pkg = operations.fileExists(at: candidate.pkgURL) ? candidate.pkgURL : nil
        log("update requires administrator version=\(candidate.version): \(configuration.bundleURL.lastPathComponent) is not writable pkgAvailable=\(pkg != nil)")
        status = .requiresAdministrator(candidate.version, pkg: pkg)
        guard notifiedAdministratorVersion != candidate.version else { return }
        notifiedAdministratorVersion = candidate.version
        onNotice?(HUDMessage(
            title: "\(candidate.version) の更新には管理者権限が必要です",
            detail: pkg == nil ? "PKG で入れ直してください" : "メニューから PKG を表示して入れてください",
            tone: .warning,
            duration: 4.0
        ))
    }

    func revealAdministratorPackage() {
        guard case .requiresAdministrator(let version, let pkg?) = status else { return }
        log("update revealing pkg version=\(version)")
        operations.revealInFinder(pkg)
    }
}

enum AppUpdateError: LocalizedError {
    case appMissing
    case verification(AppUpdateVerificationFailure)
    case process(String, Int32, String)

    var errorDescription: String? {
        switch self {
        case .appMissing:
            "ResponseAi.app was not found in the disk image"
        case .verification(let failure):
            "verification failed: \(failure.description)"
        case .process(let tool, let status, let output):
            "\(tool) exited \(status): \(output)"
        }
    }
}

struct LiveAppUpdateOperations: AppUpdateOperations {
    static let appBundleName = "\(AppUpdateScanner.artifactBaseName).app"

    func discoverCandidates(location: AppUpdateLocation, cloudStorage: URL) async -> (folders: [URL], candidates: [AppUpdateCandidate]) {
        await Task.detached(priority: .utility) {
            let folders = AppUpdateScanner.updateFolders(cloudStorage: cloudStorage, location: location)
            return (folders, AppUpdateScanner.candidates(in: folders))
        }.value
    }

    func copyToTemporary(_ candidate: AppUpdateCandidate) async throws -> AppUpdateWorkspace {
        try await Task.detached(priority: .utility) {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ResponseAiUpdate-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let local = directory.appendingPathComponent(candidate.dmgURL.lastPathComponent)
            do {
                // Reading an online-only Drive file downloads it, so this may take a while.
                try FileManager.default.copyItem(at: candidate.dmgURL, to: local)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
            return AppUpdateWorkspace(candidate: candidate, directory: directory, dmgURL: local)
        }.value
    }

    func extractApp(_ workspace: AppUpdateWorkspace) async throws -> AppUpdateWorkspace {
        try await Task.detached(priority: .utility) {
            let mountPoint = workspace.directory.appendingPathComponent("mount", isDirectory: true)
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
            try Self.run("/usr/bin/hdiutil", [
                "attach", "-nobrowse", "-readonly", "-noautoopen",
                "-mountpoint", mountPoint.path, workspace.dmgURL.path
            ])
            defer {
                _ = try? Self.run("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force"])
            }
            let source = mountPoint.appendingPathComponent(Self.appBundleName, isDirectory: true)
            guard FileManager.default.fileExists(atPath: source.path) else {
                throw AppUpdateError.appMissing
            }
            let staged = workspace.directory
                .appendingPathComponent("staged", isDirectory: true)
                .appendingPathComponent(Self.appBundleName, isDirectory: true)
            try Self.run("/usr/bin/ditto", [source.path, staged.path])
            var result = workspace
            result.stagedAppURL = staged
            return result
        }.value
    }

    func inspect(appAt url: URL) async -> AppBundleFacts {
        await Task.detached(priority: .utility) {
            let signatureValid = (try? Self.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", url.path])) != nil
            let identity = CodeSigningIdentity.ofBundle(at: url)
            let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
            return AppBundleFacts(
                signatureValid: signatureValid,
                teamID: identity.teamID,
                isAdHoc: identity.isAdHoc,
                bundleIdentifier: info?["CFBundleIdentifier"] as? String,
                shortVersion: info?["CFBundleShortVersionString"] as? String
            )
        }.value
    }

    /// Replacing needs the parent folder and every folder inside the bundle to be
    /// writable; a PKG install owned by root fails this.
    func canReplaceBundle(at url: URL) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.isWritableFile(atPath: url.deletingLastPathComponent().path),
              fileManager.isWritableFile(atPath: url.path) else {
            return false
        }
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        ) else {
            return false
        }
        for case let item as URL in enumerator {
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true else { continue }
            if !fileManager.isWritableFile(atPath: item.path) {
                return false
            }
        }
        return true
    }

    func fileExists(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// Copies under a temporary name next to the bundle, then swaps by rename and
    /// puts the old bundle back if the swap fails.
    func install(_ workspace: AppUpdateWorkspace, replacing bundle: URL) async throws {
        guard let staged = workspace.stagedAppURL else {
            throw AppUpdateError.appMissing
        }
        try await Task.detached(priority: .userInitiated) {
            let fileManager = FileManager.default
            let parent = bundle.deletingLastPathComponent()
            let token = UUID().uuidString
            let incoming = parent.appendingPathComponent(".\(AppUpdateScanner.artifactBaseName)-update-\(token).app", isDirectory: true)
            let backup = parent.appendingPathComponent(".\(AppUpdateScanner.artifactBaseName)-previous-\(token).app", isDirectory: true)
            do {
                try Self.run("/usr/bin/ditto", [staged.path, incoming.path])
                // The signature was verified above; a quarantine flag would make
                // macOS translocate the renamed bundle on first launch.
                _ = try? Self.run("/usr/bin/xattr", ["-r", "-d", "com.apple.quarantine", incoming.path])
                try fileManager.moveItem(at: bundle, to: backup)
            } catch {
                try? fileManager.removeItem(at: incoming)
                throw error
            }
            do {
                try fileManager.moveItem(at: incoming, to: bundle)
            } catch {
                try? fileManager.moveItem(at: backup, to: bundle)
                try? fileManager.removeItem(at: incoming)
                throw error
            }
            try? fileManager.removeItem(at: backup)
        }.value
    }

    func discard(_ workspace: AppUpdateWorkspace) {
        try? FileManager.default.removeItem(at: workspace.directory)
    }

    @MainActor
    func relaunch(bundle: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$2\"",
            "sh",
            "\(ProcessInfo.processInfo.processIdentifier)",
            bundle.path
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        NSApp.terminate(nil)
    }

    @MainActor
    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @discardableResult
    private static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw AppUpdateError.process(URL(fileURLWithPath: tool).lastPathComponent, process.terminationStatus, String(text.prefix(300)))
        }
        return text
    }
}
