import XCTest

/// The rename to Sensen: an existing Blurt (or older Parakeet) data folder and
/// its settings come across once, intact, and nothing is ever overwritten.
final class AppPathsMigrationTests: XCTestCase {

    private var base: URL!
    private var destination: URL { base.appendingPathComponent("Sensen", isDirectory: true) }
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent("sensen-migration-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: base)
    }

    /// A legacy data folder as the old app left it: 0700 dirs, 0600 files.
    @discardableResult
    private func makeLegacyFolder(_ name: String, history: String) throws -> URL {
        let root = base.appendingPathComponent(name, isDirectory: true)
        let done = root.appendingPathComponent("recordings/done", isDirectory: true)
        try fm.createDirectory(at: done, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let historyFile = root.appendingPathComponent("history.json")
        try Data(history.utf8).write(to: historyFile)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: historyFile.path)
        try Data([1, 2, 3]).write(to: done.appendingPathComponent("take.wav"))
        return root
    }

    private func permissions(_ url: URL) throws -> Int {
        try (fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testBlurtFolderMovesToSensenWithContentsAndPermissions() throws {
        let old = try makeLegacyFolder("Blurt", history: "blurt-history")

        XCTAssertEqual(AppPaths.migrateLegacyData(in: base, to: destination, fm: fm)?.lastPathComponent, "Blurt")

        XCTAssertFalse(fm.fileExists(atPath: old.path))
        let history = destination.appendingPathComponent("history.json")
        XCTAssertEqual(try String(contentsOf: history, encoding: .utf8), "blurt-history")
        XCTAssertTrue(fm.fileExists(atPath: destination.appendingPathComponent("recordings/done/take.wav").path))
        XCTAssertEqual(try permissions(destination), 0o700)
        XCTAssertEqual(try permissions(history), 0o600)
    }

    func testParakeetFolderMovesWhenThereIsNoBlurtFolder() throws {
        try makeLegacyFolder("Parakeet", history: "parakeet-history")

        XCTAssertEqual(AppPaths.migrateLegacyData(in: base, to: destination, fm: fm)?.lastPathComponent, "Parakeet")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("history.json"), encoding: .utf8),
                       "parakeet-history")
    }

    func testNewestLegacyFolderWinsAndTheOlderOneIsLeftAlone() throws {
        try makeLegacyFolder("Blurt", history: "blurt-history")
        let parakeet = try makeLegacyFolder("Parakeet", history: "parakeet-history")

        AppPaths.migrateLegacyData(in: base, to: destination, fm: fm)

        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("history.json"), encoding: .utf8),
                       "blurt-history")
        XCTAssertTrue(fm.fileExists(atPath: parakeet.path))
    }

    func testExistingSensenFolderIsNeverOverwritten() throws {
        let old = try makeLegacyFolder("Blurt", history: "blurt-history")
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("sensen-history".utf8).write(to: destination.appendingPathComponent("history.json"))

        XCTAssertNil(AppPaths.migrateLegacyData(in: base, to: destination, fm: fm))

        XCTAssertTrue(fm.fileExists(atPath: old.path))
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("history.json"), encoding: .utf8),
                       "sensen-history")
    }

    func testNothingToMigrateIsANoOp() {
        XCTAssertNil(AppPaths.migrateLegacyData(in: base, to: destination, fm: fm))
        XCTAssertFalse(fm.fileExists(atPath: destination.path))
    }

    func testSettingsCarryOverOnceWithoutOverwritingNewOnes() throws {
        let suite = "sensen.tests.migration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("right-option", forKey: "hotkey")

        AppPaths.migrateLegacyDefaults(["hotkey": "fn", "autoPaste": true], to: defaults)
        XCTAssertEqual(defaults.string(forKey: "hotkey"), "right-option")
        XCTAssertEqual(defaults.object(forKey: "autoPaste") as? Bool, true)

        // Second launch: the old values are not copied again.
        defaults.removeObject(forKey: "autoPaste")
        AppPaths.migrateLegacyDefaults(["autoPaste": true], to: defaults)
        XCTAssertNil(defaults.object(forKey: "autoPaste"))
    }
}
