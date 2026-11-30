import XCTest
@testable import ResAICore
@testable import ResponseAi

private final class FakeUpdateOperations: AppUpdateOperations, @unchecked Sendable {
    var candidates: [AppUpdateCandidate] = []
    var facts = AppBundleFacts(signatureValid: true, teamID: "TEAM", isAdHoc: false, bundleIdentifier: "ai.res.resai", shortVersion: "0.4.9")
    var canReplace = true
    var existingFiles: Set<URL> = []
    var calls: [String] = []
    var revealed: [URL] = []

    func discoverCandidates(location: AppUpdateLocation, cloudStorage: URL) async -> (folders: [URL], candidates: [AppUpdateCandidate]) {
        calls.append("discover")
        return ([cloudStorage], candidates)
    }

    func copyToTemporary(_ candidate: AppUpdateCandidate) async throws -> AppUpdateWorkspace {
        calls.append("copy \(candidate.version)")
        return AppUpdateWorkspace(candidate: candidate, directory: URL(fileURLWithPath: "/tmp/work"), dmgURL: URL(fileURLWithPath: "/tmp/work/a.dmg"))
    }

    func extractApp(_ workspace: AppUpdateWorkspace) async throws -> AppUpdateWorkspace {
        calls.append("extract")
        var result = workspace
        result.stagedAppURL = URL(fileURLWithPath: "/tmp/work/staged/ResponseAi.app")
        return result
    }

    func inspect(appAt url: URL) async -> AppBundleFacts {
        calls.append("inspect")
        return facts
    }

    func canReplaceBundle(at url: URL) -> Bool { canReplace }

    func fileExists(at url: URL) -> Bool { existingFiles.contains(url) }

    func install(_ workspace: AppUpdateWorkspace, replacing bundle: URL) async throws {
        calls.append("install \(workspace.candidate.version)")
    }

    func discard(_ workspace: AppUpdateWorkspace) {
        calls.append("discard")
    }

    @MainActor func relaunch(bundle: URL) throws {
        calls.append("relaunch")
    }

    @MainActor func revealInFinder(_ url: URL) {
        revealed.append(url)
    }
}

@MainActor
final class AppUpdaterTests: XCTestCase {
    private let bundleURL = URL(fileURLWithPath: "/Applications/ResponseAi.app")
    private let candidate = AppUpdateCandidate(
        version: AppVersion("0.4.9")!,
        dmgURL: URL(fileURLWithPath: "/tmp/builds/ResponseAi-0.4.9.dmg")
    )
    private let info: [String: Any] = [
        AppUpdateLocation.prefixKey: "SyncRoot-",
        AppUpdateLocation.relativePathKey: "Team/Builds",
        "CFBundleShortVersionString": "0.4.8",
        "CFBundleIdentifier": "ai.res.resai"
    ]
    private let teamSigned = CodeSigningIdentity(teamID: "TEAM", signerName: "Developer ID Application", isAdHoc: false)

    private var retries: [@MainActor () -> Void] = []
    private var logs: [String] = []
    private var notices: [HUDMessage] = []
    private var busy = false

    private func makeUpdater(
        operations: FakeUpdateOperations,
        info: [String: Any]? = nil,
        isBusy: (() -> Bool)? = nil
    ) -> AppUpdater {
        let updater = AppUpdater(
            configuration: AppUpdater.configuration(
                infoDictionary: info ?? self.info,
                bundleURL: bundleURL,
                signingIdentity: teamSigned,
                homeDirectory: URL(fileURLWithPath: "/tmp/home")
            ),
            operations: operations,
            isBusy: isBusy ?? { [unowned self] in self.busy },
            scheduleRetry: { [unowned self] _, action in self.retries.append(action) },
            log: { [unowned self] in self.logs.append($0) }
        )
        updater.onNotice = { [unowned self] in self.notices.append($0) }
        return updater
    }

    func testMissingInfoValuesDisableUpdates() async {
        var info = self.info
        info.removeValue(forKey: AppUpdateLocation.relativePathKey)
        let operations = FakeUpdateOperations()
        let updater = makeUpdater(operations: operations, info: info)

        updater.start()
        await updater.checkNow(manual: true)

        XCTAssertEqual(updater.status, .disabled(AppUpdateDisabledReason.missingInfoValue(AppUpdateLocation.relativePathKey).description))
        XCTAssertTrue(operations.calls.isEmpty)
        XCTAssertTrue(logs.contains { $0.hasPrefix("auto update disabled:") })
        XCTAssertEqual(notices.first?.title, "自動アップデートは無効です")
    }

    func testConfigurationRejectsAdHocAndNonBundleRuns() {
        let adHoc = CodeSigningIdentity(teamID: nil, signerName: nil, isAdHoc: true)
        XCTAssertEqual(
            AppUpdater.configuration(infoDictionary: info, bundleURL: bundleURL, signingIdentity: adHoc),
            .failure(.currentAppNotTeamSigned)
        )
        XCTAssertEqual(
            AppUpdater.configuration(infoDictionary: info, bundleURL: URL(fileURLWithPath: "/tmp/debug"), signingIdentity: teamSigned),
            .failure(.notAppBundle)
        )
        var info = self.info
        info["CFBundleShortVersionString"] = "dev"
        XCTAssertEqual(
            AppUpdater.configuration(infoDictionary: info, bundleURL: bundleURL, signingIdentity: teamSigned),
            .failure(.invalidCurrentVersion("dev"))
        )
    }

    func testNoNewerVersionLeavesAppAlone() async {
        let operations = FakeUpdateOperations()
        operations.candidates = [AppUpdateCandidate(version: AppVersion("0.4.8")!, dmgURL: candidate.dmgURL)]
        let updater = makeUpdater(operations: operations)

        await updater.checkNow(manual: true)

        XCTAssertEqual(updater.status, .upToDate)
        XCTAssertEqual(operations.calls, ["discover"])
        XCTAssertEqual(notices.last?.title, "最新です")
    }

    func testInstallsAndRelaunchesWhenIdle() async {
        let operations = FakeUpdateOperations()
        operations.candidates = [candidate]
        let updater = makeUpdater(operations: operations)

        await updater.checkNow(manual: false)

        XCTAssertEqual(operations.calls, ["discover", "copy 0.4.9", "extract", "inspect", "install 0.4.9", "discard", "relaunch"])
        XCTAssertTrue(logs.contains("update verified version=0.4.9"))
        XCTAssertTrue(logs.contains("update installed version=0.4.9"))
    }

    func testWaitsWhileBusyAndInstallsAfterwards() async {
        let operations = FakeUpdateOperations()
        operations.candidates = [candidate]
        let updater = makeUpdater(operations: operations)
        busy = true

        await updater.checkNow(manual: false)

        XCTAssertEqual(updater.status, .waitingForIdle(AppVersion("0.4.9")!))
        XCTAssertFalse(operations.calls.contains { $0.hasPrefix("install") })
        XCTAssertEqual(retries.count, 1)

        await updater.attemptPendingInstall()
        XCTAssertFalse(operations.calls.contains { $0.hasPrefix("install") })
        XCTAssertEqual(retries.count, 2)

        busy = false
        await updater.attemptPendingInstall()
        XCTAssertEqual(operations.calls.suffix(3), ["install 0.4.9", "discard", "relaunch"])
    }

    func testRelaunchWaitsWhenWorkStartsDuringInstall() async {
        let operations = FakeUpdateOperations()
        operations.candidates = [candidate]
        var recordingStartedDuringInstall = true
        let updater = makeUpdater(operations: operations, isBusy: {
            recordingStartedDuringInstall && operations.calls.contains("install 0.4.9")
        })

        await updater.checkNow(manual: false)

        XCTAssertTrue(operations.calls.contains("install 0.4.9"))
        XCTAssertFalse(operations.calls.contains("relaunch"))
        XCTAssertEqual(retries.count, 1)

        recordingStartedDuringInstall = false
        retries.last?()
        XCTAssertEqual(operations.calls.last, "relaunch")
    }

    func testUnwritableBundleShowsPackageInsteadOfReplacing() async {
        let operations = FakeUpdateOperations()
        operations.candidates = [candidate]
        operations.canReplace = false
        operations.existingFiles = [candidate.pkgURL]
        let updater = makeUpdater(operations: operations)

        await updater.checkNow(manual: false)

        XCTAssertEqual(updater.status, .requiresAdministrator(AppVersion("0.4.9")!, pkg: candidate.pkgURL))
        XCTAssertEqual(operations.calls, ["discover"])
        XCTAssertEqual(notices.count, 1)
        XCTAssertNotNil(updater.status.menuTitle)

        updater.revealAdministratorPackage()
        XCTAssertEqual(operations.revealed, [candidate.pkgURL])

        await updater.checkNow(manual: false)
        XCTAssertEqual(notices.count, 1, "the administrator notice is shown once per version")
    }

    func testBundleBecomingUnwritableBeforeInstallFallsBackToPackage() async {
        let operations = FakeUpdateOperations()
        operations.candidates = [candidate]
        let updater = makeUpdater(operations: operations)
        busy = true
        await updater.checkNow(manual: false)

        operations.canReplace = false
        busy = false
        await updater.attemptPendingInstall()

        XCTAssertEqual(updater.status, .requiresAdministrator(AppVersion("0.4.9")!, pkg: nil))
        XCTAssertFalse(operations.calls.contains { $0.hasPrefix("install") })
        XCTAssertEqual(operations.calls.last, "discard")
    }

    func testVerificationFailureDoesNotInstall() async {
        let operations = FakeUpdateOperations()
        operations.candidates = [candidate]
        operations.facts.teamID = "OTHER"
        let updater = makeUpdater(operations: operations)

        await updater.checkNow(manual: false)

        guard case .failed = updater.status else {
            return XCTFail("expected failure, got \(updater.status)")
        }
        XCTAssertEqual(operations.calls, ["discover", "copy 0.4.9", "extract", "inspect", "discard"])
    }

    func testLaunchAfterUpgradeIsAnnouncedOnce() throws {
        let suite = "AppUpdaterTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let updater = makeUpdater(operations: FakeUpdateOperations())

        updater.recordLaunch(version: "0.4.8", defaults: defaults)
        XCTAssertTrue(notices.isEmpty)
        updater.recordLaunch(version: "0.4.9", defaults: defaults)
        XCTAssertEqual(notices.map(\.title), ["0.4.9 に更新しました"])
        XCTAssertEqual(updater.status, .updated("0.4.9"))
        XCTAssertTrue(logs.contains("app updated from 0.4.8 to 0.4.9"))
        updater.recordLaunch(version: "0.4.9", defaults: defaults)
        XCTAssertEqual(notices.count, 1)
    }
}
