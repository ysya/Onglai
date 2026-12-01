import XCTest
@testable import Pearcleaner

final class UninstallBackgroundServicesTests: XCTestCase {
    func testExternalLaunchPlistsRequireTheEffectiveExecutableInTheExactApp() throws {
        let fixture = try Fixture()
        let program = try fixture.executable(in: fixture.app, at: "Contents/MacOS/Tool")
        let other = try fixture.executable(in: fixture.app.deletingLastPathComponent(), at: "Editor.app.backup/Contents/MacOS/Tool")
        let escapedProgram = fixture.app.appendingPathComponent("Contents/MacOS/Escaped")
        try FileManager.default.createSymbolicLink(at: escapedProgram, withDestinationURL: other)

        let exactAgent = try fixture.launchPlist(in: fixture.userLibrary, at: "LaunchAgents/renamed.plist", [
            "Label": "com.example.fixture.exact-agent", "Program": program.path, "ProgramArguments": [other.path]
        ])
        let exactDaemon = try fixture.launchPlist(in: fixture.localLibrary, at: "LaunchDaemons/other-filename.plist", [
            "Label": "com.example.fixture.exact-daemon", "ProgramArguments": [program.path, "--serve"]
        ])
        _ = try fixture.launchPlist(in: fixture.localLibrary, at: "LaunchAgents/com.example.editor.agent.plist", [
            "Label": "com.example.editor.agent", "Program": other.path, "ProgramArguments": [program.path]
        ])
        _ = try fixture.launchPlist(in: fixture.userLibrary, at: "LaunchAgents/argument-only.plist", [
            "Label": "com.example.fixture.argument-only", "ProgramArguments": [other.path, program.path]
        ])
        _ = try fixture.launchPlist(in: fixture.userLibrary, at: "LaunchAgents/escaped.plist", [
            "Label": "com.example.fixture.escaped", "Program": escapedProgram.path
        ])
        _ = try fixture.launchPlist(in: fixture.userLibrary, at: "LaunchAgents/modern.plist", [
            "Label": "com.example.fixture.modern", "BundleProgram": "Contents/MacOS/Tool"
        ])
        let linkedPlist = fixture.userLibrary.appendingPathComponent("LaunchAgents/link.plist")
        try FileManager.default.createSymbolicLink(at: linkedPlist, withDestinationURL: exactDaemon)

        XCTAssertEqual(Set(fixture.results().keys), [exactAgent, exactDaemon])
    }

    func testEmbeddedServicesUseBundleRelativeExecutablesAndActualLabels() throws {
        let fixture = try Fixture()
        let agentPath = "Contents/Resources/Editor Menubar.app/Contents/MacOS/Editor Menubar"
        _ = try fixture.executable(in: fixture.app, at: agentPath)
        let differentlyCasedPath = "Contents/Resources/Editor Menubar.app/Contents/MacOS/Editor menubar"
        let declaredPath = FileManager.default.fileExists(atPath: fixture.app.appendingPathComponent(differentlyCasedPath).path)
            ? differentlyCasedPath : agentPath
        let daemonPath = "Contents/Resources/com.example.editor.daemon"
        let daemonProgram = try fixture.executable(in: fixture.app, at: daemonPath)
        let agent = try fixture.launchPlist(in: fixture.app, at: "Contents/Library/LaunchAgents/registered-name.plist", [
            "Label": "com.example.editor.menubar.sm", "BundleProgram": declaredPath,
            "MachServices": ["com.example.editor.menubar": true], "AssociatedBundleIdentifiers": ["com.example.editor"]
        ])
        let daemon = try fixture.launchPlist(in: fixture.app, at: "Contents/Library/LaunchDaemons/com.example.editor.daemon.sm.plist", [
            "Label": "com.example.editor.daemon.sm", "BundleProgram": daemonPath
        ])
        let other = try fixture.executable(in: fixture.app.deletingLastPathComponent(), at: "Other.app/Contents/MacOS/Other")
        try FileManager.default.createSymbolicLink(at: fixture.app.appendingPathComponent("Contents/Resources/linked"), withDestinationURL: other)
        try FileManager.default.createSymbolicLink(at: fixture.app.appendingPathComponent("Contents/Resources/internal-link"), withDestinationURL: daemonProgram)
        for (name, program) in [("absolute", daemonProgram.path), ("linked", "Contents/Resources/linked"),
                                ("internal-link", "Contents/Resources/internal-link"),
                                ("traversal", "Contents/Resources/../../Contents/Resources/com.example.editor.daemon"),
                                ("missing", "Contents/Resources/missing")] {
            _ = try fixture.launchPlist(in: fixture.app, at: "Contents/Library/LaunchAgents/\(name).plist", [
                "Label": "com.example.editor.\(name)", "BundleProgram": program
            ])
        }
        _ = try fixture.launchPlist(in: fixture.app, at: "Contents/Library/LaunchDaemons/no-label.plist", ["BundleProgram": daemonPath])
        _ = try fixture.launchPlist(in: fixture.app, at: "Contents/Library/LaunchDaemons/conflicting.plist", [
            "Label": "com.example.editor.conflicting", "BundleProgram": daemonPath, "Program": other.path
        ])

        XCTAssertEqual(Set(fixture.results().keys), [agent, daemon])
    }

    func testEmbeddedLoginItemRequiresItsOwnExecutableAndRejectsLinks() throws {
        let fixture = try Fixture()
        let directory = fixture.app.appendingPathComponent("Contents/Library/LoginItems", isDirectory: true)
        let loginItem = directory.appendingPathComponent("Editor Login.app", isDirectory: true)
        try fixture.makeApp(loginItem, identifier: "com.example.editor.login-item", executable: "Editor Login")

        let missingExecutable = directory.appendingPathComponent("MissingExecutable.app", isDirectory: true)
        try fixture.makeApp(missingExecutable, identifier: "com.example.editor.missing", executable: "Missing", writeExecutable: false)

        let external = fixture.app.deletingLastPathComponent().appendingPathComponent("Related.app", isDirectory: true)
        try fixture.makeApp(external, identifier: "com.example.editor.reused-id", executable: "Other")
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("Linked.app"), withDestinationURL: external)

        XCTAssertEqual(Set(fixture.results().keys), [loginItem])
    }

    func testUnsignedLegacyHelperAndSameNamedDaemonDoNotProveOwnership() throws {
        let fixture = try Fixture()
        let label = "com.example.editor.fixture-privileged"
        try fixture.makeApp(fixture.app, identifier: "com.example.editor", executable: "Editor", extraInfo: [
            "SMPrivilegedExecutables": [label: "identifier \"\(label)\""]
        ])
        _ = try fixture.executable(in: fixture.app, at: "Contents/Library/LaunchServices/\(label)")
        let installed = try fixture.executable(in: fixture.localLibrary, at: "PrivilegedHelperTools/\(label)")
        _ = try fixture.launchPlist(in: fixture.localLibrary, at: "LaunchDaemons/\(label).plist", [
            "Label": label, "Program": installed.path
        ])

        XCTAssertTrue(fixture.results().isEmpty)
    }

    func testLegacyHelperRequiresTheEmbeddedSigningIdentity() throws {
        let fixture = try Fixture()
        let label = "com.example.editor.signed-privileged-fixture"
        let binary = try Data(contentsOf: URL(fileURLWithPath: "/usr/bin/true"))
        try fixture.makeApp(fixture.app, identifier: "com.example.editor", executable: "Editor", extraInfo: [
            "SMPrivilegedExecutables": [label: "identifier \"\(label)\""]
        ], writeExecutable: false)
        _ = try fixture.executable(in: fixture.app, at: "Contents/MacOS/Editor", contents: binary)
        let embedded = try fixture.executable(in: fixture.app, at: "Contents/Library/LaunchServices/\(label)", contents: binary)
        try sign(embedded, identifier: label)
        try sign(fixture.app, identifier: "com.example.editor")

        let helperPath = "PrivilegedHelperTools/\(label)"
        let installed = try fixture.executable(in: fixture.localLibrary, at: helperPath, contents: Data(contentsOf: embedded))
        let plist = try fixture.launchPlist(in: fixture.localLibrary, at: "LaunchDaemons/\(label).plist", [
            "Label": label, "Program": installed.path
        ])
        XCTAssertEqual(Set(fixture.results().keys), [installed, plist])

        let differentBinary = try Data(contentsOf: URL(fileURLWithPath: "/usr/bin/false"))
        _ = try fixture.executable(in: fixture.localLibrary, at: helperPath, contents: differentBinary)
        try sign(installed, identifier: label)
        XCTAssertTrue(fixture.results().isEmpty)
    }

    private func sign(_ executable: URL, identifier: String) throws {
        _ = try NativeSystemTool.run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", identifier, executable.path])
    }

    private final class Fixture {
        let root: URL
        let app: URL
        let userLibrary: URL
        let localLibrary: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("onglai-background-services-tests-\(UUID().uuidString)", isDirectory: true)
            app = root.appendingPathComponent("Editor.app", isDirectory: true)
            userLibrary = root.appendingPathComponent("Home/Library", isDirectory: true)
            localLibrary = root.appendingPathComponent("Library", isDirectory: true)
            try makeApp(app, identifier: "com.example.editor", executable: "Editor")
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func makeApp(_ bundle: URL, identifier: String, executable: String,
                     extraInfo: [String: Any] = [:], writeExecutable: Bool = true) throws {
            let info: [String: Any] = [
                "CFBundleIdentifier": identifier, "CFBundleExecutable": executable, "CFBundlePackageType": "APPL"
            ]
            _ = try launchPlist(in: bundle, at: "Contents/Info.plist", info.merging(extraInfo) { _, new in new })
            if writeExecutable { _ = try self.executable(in: bundle, at: "Contents/MacOS/\(executable)") }
        }

        func executable(in base: URL, at path: String, contents: Data = Data("#!/bin/sh\nexit 0\n".utf8)) throws -> URL {
            let url = base.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }

        func launchPlist(in base: URL, at path: String, _ values: [String: Any]) throws -> URL {
            let url = base.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0).write(to: url)
            return url
        }

        func results() -> [URL: String] {
            UninstallBackgroundServices.relatedItems(appBundle: app, userLibrary: userLibrary, localLibrary: localLibrary) { error, path in
                XCTFail("Unexpected read error at \(path): \(error)")
            }
        }
    }
}
