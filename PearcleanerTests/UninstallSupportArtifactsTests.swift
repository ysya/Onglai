import XCTest
@testable import Pearcleaner

final class UninstallSupportArtifactsTests: XCTestCase {
    private let manager = FileManager.default
    private let identifier = "com.example.Example"

    func testFindsOnlyExactPerUserSupportPaths() throws {
        let root = temporaryRoot()
        defer { try? manager.removeItem(at: root) }
        let userLibrary = root.appendingPathComponent("User/Library")
        let localLibrary = root.appendingPathComponent("Library")
        let sharedRoots = [
            "WebKit/com.apple.WebKit.WebContent",
            "Caches/com.plausiblelabs.crashreporter.data",
            "Caches/com.crashlytics.data",
            "Application Support/com.bugsnag.Bugsnag"
        ]
        var expected: [URL] = []
        for path in sharedRoots {
            let parent = userLibrary.appendingPathComponent(path)
            let owned = parent.appendingPathComponent(identifier)
            try manager.createDirectory(at: owned, withIntermediateDirectories: true)
            try manager.createDirectory(at: parent.appendingPathComponent(identifier + ".helper"), withIntermediateDirectories: true)
            try manager.createDirectory(
                at: localLibrary.appendingPathComponent(path).appendingPathComponent(identifier), withIntermediateDirectories: true
            )
            expected.append(owned)
        }
        let prefs = try write("", to: "SyncedPreferences/\(identifier).plist", in: userLibrary)
        _ = try write("", to: "SyncedPreferences/\(identifier).helper.plist", in: userLibrary)
        _ = try write("", to: "SyncedPreferences/\(identifier).plist", in: localLibrary)

        XCTAssertEqual(ownedPaths(in: userLibrary, localLibrary: localLibrary), Set((expected + [prefs]).map(\.path)))
        XCTAssertTrue(ownedPaths(in: userLibrary, for: "subdirectory/../" + identifier).isEmpty)
    }

    func testRejectsSymlinkedPathsWrongTypesAndCaseOnlySiblings() throws {
        let root = temporaryRoot()
        defer { try? manager.removeItem(at: root) }
        let library = root.appendingPathComponent("Library")
        let external = root.appendingPathComponent("External")
        try manager.createDirectory(at: external.appendingPathComponent(identifier), withIntermediateDirectories: true)
        try manager.createDirectory(at: library.appendingPathComponent("Caches"), withIntermediateDirectories: true)
        try manager.createSymbolicLink(
            at: library.appendingPathComponent("Caches/com.plausiblelabs.crashreporter.data"),
            withDestinationURL: external
        )
        let webKit = library.appendingPathComponent("WebKit/com.apple.WebKit.WebContent")
        try manager.createDirectory(at: webKit, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: webKit.appendingPathComponent(identifier), withDestinationURL: external)
        _ = try write("", to: "Caches/com.crashlytics.data/\(identifier)", in: library)
        try manager.createDirectory(
            at: library.appendingPathComponent("SyncedPreferences/\(identifier).plist"), withIntermediateDirectories: true
        )
        try manager.createDirectory(
            at: library.appendingPathComponent("Application Support/com.bugsnag.Bugsnag/\(identifier.lowercased())"),
            withIntermediateDirectories: true
        )

        XCTAssertTrue(ownedPaths(in: library).isEmpty)
    }

    func testFindsLegacyCrashAndRetiredReportsByExecutableOwnership() throws {
        let root = temporaryRoot()
        defer { try? manager.removeItem(at: root) }
        let app = root.appendingPathComponent("Example.app")
        let executable = try makeBundle(app, executable: "Example", identifier: identifier)
        let helper = app.appendingPathComponent("Contents/Frameworks/Example Helper.app")
        let helperID = "org.vendor.Helper"
        let helperExecutable = try makeBundle(helper, executable: "Example Helper", identifier: helperID)
        let library = root.appendingPathComponent("User/Library")
        let localLibrary = root.appendingPathComponent("Library")
        let userReports = library.appendingPathComponent("Logs/DiagnosticReports")
        let localReports = localLibrary.appendingPathComponent("Logs/DiagnosticReports")
        let crash = legacyReport(path: executable.path, identifier: identifier)
        let diagnostic = """
        Date/Time: 2025-01-01 00:00:00 +0000
        Path: \(helperExecutable.path)
        Identifier: \(helperID)
        Event: disk writes
        """
        let ips = """
        {"bug_type":"309","bundleID":"\(identifier)"}
        {"procPath":"\(executable.path)","bundleInfo":{"CFBundleIdentifier":"\(identifier)"}}
        """
        let expected = [
            try write(crash, to: "App.crash", in: userReports),
            try write(crash, to: "App.crash", in: localReports),
            try write(legacyReport(path: helperExecutable.path, identifier: helperID), to: "Retired/Helper.crash", in: localReports),
            try write(diagnostic, to: "Retired/Helper.diag", in: userReports),
            try write(ips, to: "Retired/App.ips", in: userReports)
        ]
        _ = try write(diagnostic, to: "Helper.diag", in: userReports)
        _ = try write(ips, to: "App.ips", in: localReports)
        _ = try write(crash, to: "Retired/Subdirectory/App.crash", in: localReports)

        XCTAssertEqual(ownedPaths(in: library, localLibrary: localLibrary, appBundle: app), Set(expected.map(\.path)))
        XCTAssertTrue(ownedPaths(in: library, localLibrary: localLibrary, appBundle: app, for: "com.example.Foreign").isEmpty)
    }

    func testRejectsUnverifiedLegacyCrashReportsAndAliasedReportDirectories() throws {
        let root = temporaryRoot()
        defer { try? manager.removeItem(at: root) }
        let app = root.appendingPathComponent("Example.app")
        let executable = try makeBundle(app, executable: "Example", identifier: identifier)
        let otherApp = root.appendingPathComponent("Other/Example.app")
        let otherExecutable = try makeBundle(otherApp, executable: "Example", identifier: identifier)
        let library = root.appendingPathComponent("Library")
        let reports = library.appendingPathComponent("Logs/DiagnosticReports")
        let crash = legacyReport(path: executable.path, identifier: identifier)
        _ = try write(legacyReport(path: otherExecutable.path, identifier: identifier), to: "OtherCopy.crash", in: reports)
        _ = try write(legacyReport(path: executable.path, identifier: "com.example.Foreign"), to: "WrongIdentifier.crash", in: reports)
        _ = try write(legacyReport(path: executable.path + "-missing", identifier: identifier), to: "MissingExecutable.crash", in: reports)
        _ = try write(legacyReport(path: executable.path + "\nPath: /different/path", identifier: identifier), to: "Ambiguous.crash", in: reports)
        _ = try write("Process: Example [100]\nPath: \(executable.path)\nIdentifier: \(identifier)\n", to: "Truncated.crash", in: reports)
        _ = try write(legacyReport(path: executable.path, identifier: identifier + String(repeating: " ", count: 32 * 1024)),
                      to: "OversizedHeader.crash", in: reports)
        let external = root.appendingPathComponent("External")
        let externalReport = try write(crash, to: "App.crash", in: external)
        try manager.createSymbolicLink(at: reports.appendingPathComponent("Linked.crash"), withDestinationURL: externalReport)
        try manager.createSymbolicLink(at: reports.appendingPathComponent("Retired"), withDestinationURL: external)

        XCTAssertTrue(ownedPaths(in: library, appBundle: app).isEmpty)
    }

    private func ownedPaths(in library: URL, localLibrary: URL? = nil, appBundle: URL? = nil, for owner: String? = nil) -> Set<String> {
        let paths = UninstallSupportArtifacts.ownedPaths(
            bundleIdentifier: owner ?? identifier, userLibrary: library, localLibrary: localLibrary, appBundle: appBundle
        ) { error, path in
            XCTFail("Unexpected error reading \(path): \(error)")
        }
        return Set(paths.map(\.path))
    }

    private func temporaryRoot() -> URL {
        manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    }

    private func write(_ text: String, to path: String, in directory: URL) throws -> URL {
        let file = directory.appendingPathComponent(path)
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    private func makeBundle(_ app: URL, executable: String, identifier: String) throws -> URL {
        let file = try write("", to: "Contents/MacOS/\(executable)", in: app)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleExecutable": executable, "CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL"],
            format: .binary, options: 0
        )
        try plist.write(to: app.appendingPathComponent("Contents/Info.plist"))
        return file
    }

    private func legacyReport(path: String, identifier: String) -> String {
        """
        Process: Example [100]
        Path: \(path)
        Identifier: \(identifier)
        Code Type: ARM-64 (Native)

        Date/Time: 2025-01-01 00:00:00 +0000
        OS Version: macOS 11.7.10 (20G1427)
        Report Version: 12

        Crashed Thread: 0

        Exception Type: EXC_BREAKPOINT (SIGTRAP)
        Exception Codes: 0x0000000000000001, 0x0000000000000000
        """
    }
}
