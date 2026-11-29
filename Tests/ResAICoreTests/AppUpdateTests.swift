import XCTest
@testable import ResAICore

final class AppUpdateTests: XCTestCase {
    private let current = AppVersion(major: 0, minor: 4, patch: 8)

    func testVersionParsingAndNumericComparison() {
        XCTAssertEqual(AppVersion("0.4.10"), AppVersion(major: 0, minor: 4, patch: 10))
        XCTAssertGreaterThan(AppVersion("0.4.10")!, AppVersion("0.4.9")!)
        XCTAssertGreaterThan(AppVersion("1.0.0")!, AppVersion("0.99.99")!)
        XCTAssertEqual(AppVersion("0.4.8"), current)
        for invalid in ["", "0.4", "0.4.8.1", "0.4.x", "0..8", "v0.4.8", "0.4.8 ", "-1.4.8", "0.4.+8"] {
            XCTAssertNil(AppVersion(invalid), invalid)
        }
    }

    func testDMGNameParsing() {
        XCTAssertEqual(AppUpdateScanner.version(fromDMGName: "ResponseAi-0.4.10.dmg"), AppVersion("0.4.10"))
        XCTAssertNil(AppUpdateScanner.version(fromDMGName: "ResponseAi-0.4.10.pkg"))
        XCTAssertNil(AppUpdateScanner.version(fromDMGName: "ResponseAi-0.4.dmg"))
        XCTAssertNil(AppUpdateScanner.version(fromDMGName: "ResponseAi-0.4.10 (1).dmg"))
        XCTAssertNil(AppUpdateScanner.version(fromDMGName: "ResAI-0.4.10.dmg"))
        XCTAssertNil(AppUpdateScanner.version(fromDMGName: "ResponseAi-.dmg"))
        XCTAssertNil(AppUpdateScanner.version(fromDMGName: "xResponseAi-0.4.10.dmg"))
    }

    func testLocationRequiresBothInfoValues() {
        XCTAssertEqual(
            AppUpdateLocation.resolve(infoDictionary: nil),
            .failure(.missingInfoValue(AppUpdateLocation.prefixKey))
        )
        XCTAssertEqual(
            AppUpdateLocation.resolve(infoDictionary: [AppUpdateLocation.prefixKey: "Sync"]),
            .failure(.missingInfoValue(AppUpdateLocation.relativePathKey))
        )
        XCTAssertEqual(
            AppUpdateLocation.resolve(infoDictionary: [AppUpdateLocation.prefixKey: " ", AppUpdateLocation.relativePathKey: "a"]),
            .failure(.missingInfoValue(AppUpdateLocation.prefixKey))
        )
        XCTAssertEqual(
            AppUpdateLocation.resolve(infoDictionary: [AppUpdateLocation.prefixKey: "Sync", AppUpdateLocation.relativePathKey: "a/../b"]),
            .failure(.invalidInfoValue)
        )
        XCTAssertEqual(
            AppUpdateLocation.resolve(infoDictionary: [AppUpdateLocation.prefixKey: "Sync", AppUpdateLocation.relativePathKey: "/Team/Builds/"]),
            .success(AppUpdateLocation(cloudStoragePrefix: "Sync", relativePath: "Team/Builds"))
        )
    }

    func testCandidatesAcrossSyncRootsWithOldAndInvalidNames() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppUpdateTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let location = AppUpdateLocation(cloudStoragePrefix: "SyncRoot-", relativePath: "Team/Builds")
        let first = root.appendingPathComponent("SyncRoot-a/Team/Builds", isDirectory: true)
        let second = root.appendingPathComponent("SyncRoot-b/Team/Builds", isDirectory: true)
        let unrelated = root.appendingPathComponent("OtherRoot/Team/Builds", isDirectory: true)
        let empty = root.appendingPathComponent("SyncRoot-c", isDirectory: true)
        for folder in [first, second, unrelated, empty] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for name in ["ResponseAi-0.4.7.dmg", "ResponseAi-0.4.8.dmg", "ResponseAi-0.4.9.dmg", "ResponseAi-0.4.9.pkg", "notes.txt"] {
            try Data().write(to: first.appendingPathComponent(name))
        }
        for name in ["ResponseAi-0.4.10.dmg", "ResponseAi-0.5.dmg", "ResponseAi-0.4.11 (1).dmg"] {
            try Data().write(to: second.appendingPathComponent(name))
        }
        try Data().write(to: unrelated.appendingPathComponent("ResponseAi-9.9.9.dmg"))

        let folders = AppUpdateScanner.updateFolders(cloudStorage: root, location: location)
        XCTAssertEqual(folders.map { $0.pathComponents.suffix(3).joined(separator: "/") }, [
            "SyncRoot-a/Team/Builds", "SyncRoot-b/Team/Builds", "SyncRoot-c/Team/Builds"
        ])

        let candidates = AppUpdateScanner.candidates(in: folders)
        XCTAssertEqual(candidates.map(\.version.description), ["0.4.7", "0.4.8", "0.4.9", "0.4.10"])

        let selected = AppUpdateScanner.select(from: candidates, newerThan: current)
        XCTAssertEqual(selected?.version, AppVersion("0.4.10"))
        XCTAssertEqual(selected?.dmgURL.deletingLastPathComponent().standardizedFileURL, second.standardizedFileURL)
        XCTAssertEqual(selected?.pkgURL.lastPathComponent, "ResponseAi-0.4.10.pkg")
    }

    func testSelectIgnoresSameAndOlderVersionsAndPrefersFirstRootOnTie() {
        let a = URL(fileURLWithPath: "/tmp/a/ResponseAi-0.4.9.dmg")
        let b = URL(fileURLWithPath: "/tmp/b/ResponseAi-0.4.9.dmg")
        XCTAssertNil(AppUpdateScanner.select(from: [
            AppUpdateCandidate(version: current, dmgURL: a),
            AppUpdateCandidate(version: AppVersion("0.4.7")!, dmgURL: a)
        ], newerThan: current))
        XCTAssertNil(AppUpdateScanner.select(from: [], newerThan: current))
        let tie = AppUpdateScanner.select(from: [
            AppUpdateCandidate(version: AppVersion("0.4.9")!, dmgURL: a),
            AppUpdateCandidate(version: AppVersion("0.4.9")!, dmgURL: b)
        ], newerThan: current)
        XCTAssertEqual(tie?.dmgURL, a)
    }

    func testVerification() {
        let candidate = AppUpdateCandidate(version: AppVersion("0.4.9")!, dmgURL: URL(fileURLWithPath: "/tmp/ResponseAi-0.4.9.dmg"))
        let good = AppBundleFacts(signatureValid: true, teamID: "TEAM", isAdHoc: false, bundleIdentifier: "ai.res.resai", shortVersion: "0.4.9")
        func verify(_ facts: AppBundleFacts, candidate: AppUpdateCandidate = candidate) -> Result<Void, AppUpdateVerificationFailure> {
            AppUpdateVerifier.verify(facts, candidate: candidate, expectedTeamID: "TEAM", expectedBundleIdentifier: "ai.res.resai", currentVersion: current)
        }
        XCTAssertNoThrow(try verify(good).get())

        var facts = good
        facts.signatureValid = false
        XCTAssertEqual(failure(verify(facts)), .invalidSignature)
        facts = good
        facts.isAdHoc = true
        XCTAssertEqual(failure(verify(facts)), .adHocSignature)
        facts = good
        facts.teamID = "OTHER"
        XCTAssertEqual(failure(verify(facts)), .teamMismatch(found: "OTHER"))
        facts.teamID = nil
        XCTAssertEqual(failure(verify(facts)), .teamMismatch(found: nil))
        facts = good
        facts.bundleIdentifier = "com.example"
        XCTAssertEqual(failure(verify(facts)), .bundleIdentifierMismatch(found: "com.example"))
        facts = good
        facts.shortVersion = "0.4.10"
        XCTAssertEqual(failure(verify(facts)), .versionMismatch(found: "0.4.10"))

        let sameVersion = AppUpdateCandidate(version: current, dmgURL: candidate.dmgURL)
        facts = good
        facts.shortVersion = "0.4.8"
        XCTAssertEqual(failure(verify(facts, candidate: sameVersion)), .notNewer(found: current))
    }

    func testInstallPolicy() {
        XCTAssertEqual(AppUpdateInstallPolicy.decide(isBusy: false, canReplaceBundle: true), .install)
        XCTAssertEqual(AppUpdateInstallPolicy.decide(isBusy: true, canReplaceBundle: true), .waitUntilIdle)
        XCTAssertEqual(AppUpdateInstallPolicy.decide(isBusy: false, canReplaceBundle: false), .requiresAdministrator)
        XCTAssertEqual(AppUpdateInstallPolicy.decide(isBusy: true, canReplaceBundle: false), .requiresAdministrator)
    }

    func testLaunchRecordReportsOnlyUpgrades() throws {
        let suite = "AppUpdateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let record = AppUpdateLaunchRecord(defaults: defaults)
        XCTAssertNil(record.recordLaunch(version: "0.4.8"))
        XCTAssertNil(record.recordLaunch(version: "0.4.8"))
        XCTAssertEqual(record.recordLaunch(version: "0.4.10"), "0.4.8")
        XCTAssertNil(record.recordLaunch(version: "0.4.10"))
        XCTAssertNil(record.recordLaunch(version: "0.4.9"))
    }

    private func failure(_ result: Result<Void, AppUpdateVerificationFailure>) -> AppUpdateVerificationFailure? {
        if case .failure(let failure) = result { return failure }
        return nil
    }
}
