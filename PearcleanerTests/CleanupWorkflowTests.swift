import XCTest
@testable import Pearcleaner

final class CleanupWorkflowTests: XCTestCase {
    func testUninstallFindsExactAppDataByHostAndContainers() throws {
        let manager = FileManager.default
        let library = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: library) }
        let identifier = "com.example.Example"
        let uuid = UUID().uuidString
        let support = library.appendingPathComponent("Application Support/\(identifier)")
        let scripts = library.appendingPathComponent("Application Scripts/\(identifier)")
        let preferences = library.appendingPathComponent("Preferences/ByHost/\(identifier).\(uuid).plist")
        let container = library.appendingPathComponent("Containers/\(uuid)")
        let conflictingContainer = library.appendingPathComponent("Containers/\(identifier)")
        let misleadingPaths = [
            library.appendingPathComponent("Application Support/Example"),
            library.appendingPathComponent("Application Support/\(identifier)Beta"),
            library.appendingPathComponent("Group Containers/\(identifier)"),
            library.appendingPathComponent("Receipts/\(identifier)")
        ]
        for directory in [support, scripts, preferences.deletingLastPathComponent(), container, conflictingContainer] + misleadingPaths {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data().write(to: preferences)
        try Data().write(to: preferences.deletingLastPathComponent().appendingPathComponent("\(identifier).Beta.plist"))
        for (path, owner) in [(container, identifier), (conflictingContainer, "com.example.Other")] {
            let metadata = try PropertyListSerialization.data(
                fromPropertyList: ["MCMMetadataIdentifier": owner], format: .binary, options: 0
            )
            try metadata.write(to: path.appendingPathComponent(".com.apple.containermanagerd.metadata.plist"))
        }

        let found = DeletionSafetyPolicy.ownedLibraryFiles(
            bundleIdentifier: identifier, userLibrary: library, localLibrary: nil
        ) { _, _ in XCTFail("The fixture is readable") }

        XCTAssertEqual(Set(found.map(\.path)), Set([support, scripts, preferences, container].map(\.path)))
    }

    func testOnlyKnownContainerMetadataFailuresAffectTheUninstallWarning() throws {
        let manager = FileManager.default
        let library = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: library) }
        let identifier = "com.example.Browser"
        let known = library.appendingPathComponent("Containers/\(identifier)")
        let unknown = library.appendingPathComponent("Containers/\(UUID().uuidString)")
        let metadataName = ".com.apple.containermanagerd.metadata.plist"
        for directory in [known, unknown] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("<?xml version=\"1.0\"?><plist><dict>".utf8).write(to: directory.appendingPathComponent(metadataName))
        }
        var unreadable = Set<String>()
        let owned = DeletionSafetyPolicy.ownedLibraryFiles(bundleIdentifier: identifier, userLibrary: library, localLibrary: nil) {
            _, path in _ = unreadable.insert(URL(fileURLWithPath: path).standardizedFileURL.path)
        }

        XCTAssertTrue(owned.isEmpty)
        XCTAssertEqual(unreadable, [known.appendingPathComponent(metadataName).standardizedFileURL.path])
    }

    func testUninstallFindsOnlyTheSelectedAppsDarwinCaches() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let library = root.appendingPathComponent("Library")
        let cache = root.appendingPathComponent("C")
        let identifier = "com.example.Browser"
        let expected = [identifier, "com.apple.WebKit.WebContent+\(identifier)", "com.apple.WebKit.Networking+\(identifier)"]
        let shared = ["com.apple.WebKit.GPU", "com.apple.WebKit.Networking", "\(identifier).helper", "\(identifier).dev",
                      "com.apple.WebKit.Networking+\(identifier).dev", "com.apple.WebKit.Other+\(identifier)"]
        for name in expected + shared {
            try manager.createDirectory(at: cache.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try manager.createSymbolicLink(at: cache.appendingPathComponent("com.apple.WebKit.GPU+\(identifier)"),
                                       withDestinationURL: cache.appendingPathComponent("com.apple.WebKit.GPU"))
        try manager.createDirectory(at: root.appendingPathComponent("T/\(identifier)"), withIntermediateDirectories: true)

        let found = DeletionSafetyPolicy.ownedLibraryFiles(
            bundleIdentifier: identifier, userLibrary: library, localLibrary: nil, darwinCacheDirectory: cache
        ) { _, _ in XCTFail("The fixture is readable") }

        XCTAssertEqual(Set(found.map(\.path)), Set(expected.map { cache.appendingPathComponent($0).path }))
        XCTAssertTrue(found.allSatisfy { categorizeFile($0, darwinCacheDirectory: cache) == .caches })
    }

    func testChromiumProfileAndCacheUseTheDeclaredProductDirectory() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let library = root.appendingPathComponent("Library")
        let app = root.appendingPathComponent("Browser.app")
        let identifier = "com.example.Browser"
        let product = "Vendor/Browser Preview"
        try makeUninstallBundle(at: app, executable: "Browser", identifier: identifier, extraInfo: ["CrProductDirName": product])
        try manager.createDirectory(at: app.appendingPathComponent("Contents/Frameworks/Chromium Framework.framework/Helpers"), withIntermediateDirectories: true)
        let profile = library.appendingPathComponent("Application Support/\(product)")
        let cache = library.appendingPathComponent("Caches/\(product)")
        for directory in [profile, cache, library.appendingPathComponent("Caches/Vendor/Browser Release")] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data("{}".utf8).write(to: profile.appendingPathComponent("Local State"))
        try manager.createDirectory(at: cache.appendingPathComponent("Default/Code Cache"), withIntermediateDirectories: true)

        let discovery = DeletionSafetyPolicy.chromiumData(appBundle: app, userLibrary: library, installedApps: [])
        XCTAssertEqual(discovery?.profile?.path, profile.path)
        XCTAssertEqual(discovery?.cache?.path, cache.path)
        XCTAssertTrue(discovery?.canPreselectCache == true)
        XCTAssertTrue(discovery?.otherOwners.isEmpty == true)

        let otherApp = root.appendingPathComponent("Another Browser.app")
        try makeUninstallBundle(at: otherApp, executable: "Another Browser", identifier: "com.example.Other",
                               extraInfo: ["CrProductDirName": product.lowercased()])
        let shared = DeletionSafetyPolicy.chromiumData(appBundle: app, userLibrary: library, installedApps: [otherApp])
        XCTAssertEqual(shared?.otherOwners, ["Another Browser"])
        XCTAssertNil(DeletionSafetyPolicy.chromiumProductDirectory("Vendor/../Browser"))
        XCTAssertNil(DeletionSafetyPolicy.chromiumProductDirectory("/tmp/Browser"))

        try Data().write(to: cache.appendingPathComponent("Default/Bookmarks"))
        let mixedCache = DeletionSafetyPolicy.chromiumData(appBundle: app, userLibrary: library, installedApps: [])
        XCTAssertEqual(mixedCache?.cache?.path, cache.path)
        XCTAssertTrue(mixedCache?.canPreselectCache == false)
    }

    func testChromiumCacheContainerRequiresAllChildrenToBeVerified() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let container = root.appendingPathComponent("Crest")
        let cache = container.appendingPathComponent("Chromium")
        try manager.createDirectory(at: container, withIntermediateDirectories: true)
        XCTAssertEqual(DeletionSafetyPolicy.chromiumCacheContainer(container, verifiedCache: nil)?.path, container.path)

        try manager.createDirectory(at: cache, withIntermediateDirectories: false)
        XCTAssertNil(DeletionSafetyPolicy.chromiumCacheContainer(container, verifiedCache: nil))
        XCTAssertEqual(DeletionSafetyPolicy.chromiumCacheContainer(container, verifiedCache: cache)?.path, container.path)

        try Data().write(to: container.appendingPathComponent(".unknown"))
        XCTAssertNil(DeletionSafetyPolicy.chromiumCacheContainer(container, verifiedCache: cache))
    }

    func testChromiumCacheContainerDoesNotFollowSymlinks() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let external = root.appendingPathComponent("External")
        let container = root.appendingPathComponent("Crest")
        let cache = container.appendingPathComponent("Chromium")
        try manager.createDirectory(at: external, withIntermediateDirectories: true)
        try manager.createDirectory(at: container, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: cache, withDestinationURL: external)
        XCTAssertNil(DeletionSafetyPolicy.chromiumCacheContainer(container, verifiedCache: cache))

        let alias = root.appendingPathComponent("Alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: external)
        XCTAssertNil(DeletionSafetyPolicy.chromiumCacheContainer(alias, verifiedCache: nil))
    }

    func testBulkSelectionRequiresAnIndividualSelectionForPersonalData() {
        let profile = URL(fileURLWithPath: "/tmp/Profile")
        let cache = URL(fileURLWithPath: "/tmp/Cache")
        let selection = FileSelectionSummary(selected: [], visible: [profile, cache], optIn: [profile])

        XCTAssertEqual(selection.togglingVisibleSelection(), [cache])
        XCTAssertEqual(selection.selectingOnlyVisible(), [cache])
        let manuallySelected = FileSelectionSummary(selected: [profile], visible: [profile, cache], optIn: [profile])
        XCTAssertEqual(manuallySelected.selectingOnlyVisible(), [profile, cache])
        let allSelected = FileSelectionSummary(selected: [profile, cache], visible: [profile, cache], optIn: [profile])
        XCTAssertTrue(allSelected.togglingVisibleSelection().isEmpty)
    }

    func testRelatedComponentsBlockTheirExternalParentsButMoveWithTheAppBundle() {
        let app = URL(fileURLWithPath: "/Applications/Example.app")
        let embedded = app.appendingPathComponent("Contents/Library/LaunchAgents/example.plist")
        let externalDirectory = URL(fileURLWithPath: "/Library/Application Support/Example")
        let external = externalDirectory.appendingPathComponent("helper")

        let candidates = DeletionSafetyPolicy.uninstallCandidates(
            [app, embedded, externalDirectory, external], appBundle: app,
            ownedFiles: [app, externalDirectory], relatedFiles: [embedded, external]
        )
        XCTAssertEqual(candidates, [app])
    }

    func testUninstallDiscoversOnlyDeclaredEmbeddedExtensionContainers() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let library = root.appendingPathComponent("Library")
        let app = root.appendingPathComponent("Example.app")
        let owner = "com.example.Example"

        func createPlist(_ values: [String: Any], at file: URL) throws {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
            try data.write(to: file)
        }

        let extensionID = owner + ".Share"
        try createPlist(
            ["CFBundleIdentifier": extensionID, "NSExtension": ["NSExtensionPointIdentifier": "com.apple.share-services"]],
            at: app.appendingPathComponent("Contents/PlugIns/Share.appex/Contents/Info.plist")
        )
        let foreignID = "com.another.App.Share"
        try createPlist(
            ["CFBundleIdentifier": foreignID, "NSExtension": ["NSExtensionPointIdentifier": "com.apple.share-services"]],
            at: app.appendingPathComponent("Contents/PlugIns/Foreign.appex/Contents/Info.plist")
        )
        let undeclaredID = owner + ".Other"
        let containers = library.appendingPathComponent("Containers")
        for identifier in [extensionID, foreignID, undeclaredID] {
            let container = containers.appendingPathComponent(identifier)
            try createPlist(["MCMMetadataIdentifier": identifier],
                            at: container.appendingPathComponent(".com.apple.containermanagerd.metadata.plist"))
        }

        let found = DeletionSafetyPolicy.ownedLibraryFiles(
            bundleIdentifier: owner, userLibrary: library, localLibrary: nil, appBundle: app
        ) { _, path in XCTFail("Unexpected read error at \(path)") }

        XCTAssertEqual(found.map(\.path), [containers.appendingPathComponent(extensionID).path])
    }

    func testUninstallDoesNotClaimVendorDataForAnUnsignedBundle() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let library = root.appendingPathComponent("Library")
        let app = root.appendingPathComponent("Visual Studio Code.app")
        let info = app.appendingPathComponent("Contents/Info.plist")
        let paths = [info.deletingLastPathComponent(), library.appendingPathComponent("Application Support/Code"),
                     root.appendingPathComponent(".vscode"), root.appendingPathComponent(".vscode-shared")]
        for path in paths {
            try manager.createDirectory(at: path, withIntermediateDirectories: true)
        }
        let identifier = "com.microsoft.VSCode"
        let data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": identifier], format: .binary, options: 0)
        try data.write(to: info)

        let found = DeletionSafetyPolicy.ownedLibraryFiles(
            bundleIdentifier: identifier, userLibrary: library, localLibrary: nil, appBundle: app
        ) { _, path in XCTFail("Unexpected read error at \(path)") }

        XCTAssertTrue(found.isEmpty)
    }

    func testUninstallFindsOnlyTheDeclaredNamespacedSparklePreferences() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let library = root.appendingPathComponent("Library")
        let preferences = library.appendingPathComponent("Preferences")
        let identifier = "com.example.Preview"
        let domain = identifier + ".updates"
        let updaterPreferences = preferences.appendingPathComponent(domain + ".plist")
        try manager.createDirectory(at: preferences, withIntermediateDirectories: true)
        for candidate in [domain, domain + ".backup", "com.example.updates"] {
            try Data().write(to: preferences.appendingPathComponent(candidate + ".plist"))
        }
        let app = root.appendingPathComponent("Preview.app")
        try makeUninstallBundle(at: app, executable: "Preview", identifier: identifier, extraInfo: ["SUDefaultsDomain": domain])
        let sparkle = app.appendingPathComponent("Contents/Frameworks/Sparkle.framework")
        try manager.createDirectory(at: sparkle, withIntermediateDirectories: true)

        let found = DeletionSafetyPolicy.ownedLibraryFiles(
            bundleIdentifier: identifier, userLibrary: library, localLibrary: nil, appBundle: app
        ) { _, _ in XCTFail("The fixture is readable") }

        XCTAssertEqual(Set(found.map(\.path)), [updaterPreferences.path])

        let foreignApp = root.appendingPathComponent("Foreign.app")
        try makeUninstallBundle(at: foreignApp, executable: "Foreign", identifier: "org.example.foreign", extraInfo: ["SUDefaultsDomain": domain])
        let foreignSparkle = foreignApp.appendingPathComponent("Contents/Frameworks/Sparkle.framework")
        try manager.createDirectory(at: foreignSparkle, withIntermediateDirectories: true)
        let foreign = DeletionSafetyPolicy.ownedLibraryFiles(
            bundleIdentifier: "org.example.foreign", userLibrary: library, localLibrary: nil, appBundle: foreignApp
        ) { _, _ in XCTFail("The fixture is readable") }
        XCTAssertTrue(foreign.isEmpty)
    }

    func testUninstallMatchesAperitifReportsToTheExactEmbeddedExecutableAndIdentifier() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let app = root.appendingPathComponent("Preview.app")
        let identifier = "com.example.Preview"
        let helperID = "org.chromium.Chromium.helper"
        let name = "Chromium Helper (Aperitif)"
        let helper = app.appendingPathComponent("Contents/Frameworks/Chromium Framework.framework/Versions/158/Helpers/\(name).app")
        try makeUninstallBundle(at: app, executable: "Preview", identifier: identifier)
        try makeUninstallBundle(at: helper, executable: name, identifier: helperID)
        let executable = helper.appendingPathComponent("Contents/MacOS/\(name)").path
        let userLibrary = root.appendingPathComponent("User/Library")
        let localLibrary = root.appendingPathComponent("Library")
        let userReports = userLibrary.appendingPathComponent("Logs/DiagnosticReports")
        let localReports = localLibrary.appendingPathComponent("Logs/DiagnosticReports")
        for directory in [userReports, localReports] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        func writeReport(_ name: String, in directory: URL, executable: String, identifier: String) throws -> URL {
            let file = directory.appendingPathComponent(name + ".diag")
            let report = """
            Date/Time:        2026-01-01 00:00:00.000 +0000
            Report Version:   67

            Command:          Chromium Helper (Aperitif)
            Path:             \(executable)
            Identifier:       \(identifier)

            Event:            disk writes
            """
            try report.write(to: file, atomically: true, encoding: .utf8)
            return file
        }

        let userReport = try writeReport("\(name)_user", in: userReports, executable: executable, identifier: helperID)
        let localReport = try writeReport("\(name)_local", in: localReports, executable: executable, identifier: helperID)
        _ = try writeReport("\(name)_other-app", in: localReports,
                            executable: executable.replacingOccurrences(of: "/Preview.app/", with: "/Other.app/"), identifier: helperID)
        _ = try writeReport("\(name)_other-identifier", in: localReports, executable: executable, identifier: "org.other.helper")
        _ = try writeReport("\(name)_old-version", in: localReports,
                            executable: executable.replacingOccurrences(of: "/Versions/158/", with: "/Versions/157/"), identifier: helperID)
        _ = try writeReport("\(name)_wrong-executable", in: localReports, executable: executable + "-backup", identifier: helperID)
        try manager.createSymbolicLink(at: userReports.appendingPathComponent("\(name)_link.diag"), withDestinationURL: localReport)

        let found = DeletionSafetyPolicy.ownedLibraryFiles(
            bundleIdentifier: identifier, userLibrary: userLibrary, localLibrary: localLibrary, appBundle: app
        ) { _, _ in XCTFail("The fixture is readable") }

        XCTAssertEqual(Set(found.map(\.path)), Set([userReport.path, localReport.path]))
    }

    func testUninstallMatchesCrashReportsUsingBothIPSObjects() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let app = root.appendingPathComponent("Example.app")
        let identifier = "com.example.Example"
        try makeUninstallBundle(at: app, executable: "Example", identifier: identifier)
        let library = root.appendingPathComponent("Library")
        let reports = library.appendingPathComponent("Logs/DiagnosticReports")
        try manager.createDirectory(at: reports, withIntermediateDirectories: true)
        let executable = app.appendingPathComponent("Contents/MacOS/Example").path

        func writeReport(_ name: String, type: String = "309", path: String, owner: String) throws -> URL {
            let metadata = try JSONSerialization.data(withJSONObject: ["bug_type": type, "bundleID": identifier])
            let body = try JSONSerialization.data(withJSONObject: [
                "procPath": path, "bundleInfo": ["CFBundleIdentifier": owner]
            ], options: .prettyPrinted)
            let url = reports.appendingPathComponent(name + ".ips")
            try (metadata + Data([0x0a]) + body).write(to: url)
            return url
        }

        let crash = try writeReport("Crash", path: executable, owner: identifier)
        _ = try writeReport("Stackshot", type: "288", path: executable, owner: identifier)
        _ = try writeReport("ConflictingIdentifier", path: executable, owner: "com.example.Other")
        _ = try writeReport("OtherCopy", path: executable.replacingOccurrences(of: "/Example.app/", with: "/Other.app/"), owner: identifier)
        try Data("{\"bug_type\":\"309\",\"bundleID\":\"\(identifier)\"}\n{".utf8)
            .write(to: reports.appendingPathComponent("Truncated.ips"))
        try manager.createSymbolicLink(at: reports.appendingPathComponent("Linked.ips"), withDestinationURL: crash)

        let found = DeletionSafetyPolicy.ownedLibraryFiles(
            bundleIdentifier: identifier, userLibrary: library, localLibrary: nil, appBundle: app
        ) { _, _ in XCTFail("The fixture is readable") }

        XCTAssertEqual(Set(found.map(\.path)), [crash.path])
    }

    func testUninstallFindsShipItCacheOnlyWithAnEmbeddedShipItExecutable() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let identifier = "com.example.Example"
        let app = root.appendingPathComponent("Example.app")
        try makeUninstallBundle(at: app, executable: "Example", identifier: identifier)
        let library = root.appendingPathComponent("Library")
        let cache = library.appendingPathComponent("Caches/\(identifier).ShipIt")
        for directory in [cache, library.appendingPathComponent("Caches/\(identifier).ShipIt.backup")] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let framework = app.appendingPathComponent("Contents/Frameworks/Squirrel.framework")
        let resources = framework.appendingPathComponent("Versions/A/Resources")
        try manager.createDirectory(at: resources, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: framework.appendingPathComponent("Resources"), withDestinationURL: resources)

        func findPaths() -> Set<String> {
            let found = DeletionSafetyPolicy.ownedLibraryFiles(
                bundleIdentifier: identifier, userLibrary: library, localLibrary: nil, appBundle: app
            ) { _, _ in XCTFail("The fixture is readable") }
            return Set(found.map(\.path))
        }

        let helper = resources.appendingPathComponent("ShipIt")
        let outside = root.appendingPathComponent("OtherShipIt")
        try Data().write(to: outside)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outside.path)
        try manager.createSymbolicLink(at: helper, withDestinationURL: outside)
        XCTAssertTrue(findPaths().isEmpty)

        try manager.removeItem(at: helper)
        try Data().write(to: helper)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        XCTAssertEqual(findPaths(), [cache.path])
    }

    func testUninstallDoesNotClaimPublishedBrowserDirectoriesForAnUnsignedBundle() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let library = root.appendingPathComponent("Library")
        let browsers = [
            ("com.google.Chrome", "Google/Chrome", "Google/Chrome"),
            ("com.brave.Browser", "BraveSoftware/Brave-Browser", "BraveSoftware/Brave-Browser"),
            ("com.pauldavis.crest", "Crest", "Crest/Chromium")
        ]
        for (identifier, profile, cache) in browsers {
            let app = root.appendingPathComponent("\(identifier).app")
            try makeUninstallBundle(at: app, executable: "Browser", identifier: identifier)
            for location in ["Application Support/\(profile)", "Caches/\(cache)"] {
                try manager.createDirectory(at: library.appendingPathComponent(location), withIntermediateDirectories: true)
            }
            XCTAssertNil(DeletionSafetyPolicy.chromiumData(appBundle: app, userLibrary: library, installedApps: []))
        }
    }

    func testSignedContainerIdentifiersExcludeTheRuntimeExecutableName() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let app = root.appendingPathComponent("Browser.app")
        try makeUninstallBundle(at: app, executable: "Chromium", identifier: "com.example.Browser")
        let executable = app.appendingPathComponent("Contents/MacOS/Chromium")
        try Data(contentsOf: URL(fileURLWithPath: "/usr/bin/true")).write(to: executable)
        let file = root.appendingPathComponent("Entitlements.plist")
        let groups = ["group.com.example.Browser"]
        let entitlements = try PropertyListSerialization.data(
            fromPropertyList: ["com.apple.security.application-groups": groups], format: .xml, options: 0
        )
        try entitlements.write(to: file)
        _ = try NativeSystemTool.run("/usr/bin/codesign", ["--force", "--sign", "-", "--entitlements", file.path, app.path])

        XCTAssertEqual(getSignedContainerIdentifiers(for: app.path), groups)
    }

    private func makeUninstallBundle(at bundle: URL, executable: String, identifier: String, extraInfo: [String: Any] = [:]) throws {
        let executableURL = bundle.appendingPathComponent("Contents/MacOS/\(executable)")
        try FileManager.default.createDirectory(at: executableURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: executableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
        var info = extraInfo
        info["CFBundleExecutable"] = executable
        info["CFBundleIdentifier"] = identifier
        info["CFBundlePackageType"] = "APPL"
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        try plist.write(to: bundle.appendingPathComponent("Contents/Info.plist"))
    }

    func testUninstallRecheckSkipsASelectedCacheThatDisappearedAfterQuit() {
        let app = URL(fileURLWithPath: "/Applications/Example.app")
        let cache = URL(fileURLWithPath: "/tmp/a-cache")
        let preferences = URL(fileURLWithPath: "/tmp/preferences")
        let other = URL(fileURLWithPath: "/tmp/unselected")
        let preview = UninstallPreviewSnapshot(verified: [app, preferences, cache, other])
        let current = UninstallPreviewSnapshot(verified: [app, preferences])

        let recheck = preview.recheck(selected: [app, preferences, cache], current: current, appBundle: app) {
            $0 == cache ? .missing : .present
        }
        guard case let .ready(remaining, alreadyMissing) = recheck else { return XCTFail("Expected a move plan") }
        XCTAssertEqual(alreadyMissing, [cache])
        XCTAssertEqual(remaining, [app, preferences])
    }

    func testUninstallRecheckRequiresReviewForNewPathsAndUnsafeSelectedPaths() {
        let app = URL(fileURLWithPath: "/Applications/Example.app")
        let prefs = URL(fileURLWithPath: "/tmp/preferences")
        let cache = URL(fileURLWithPath: "/tmp/a-cache")
        let preview = UninstallPreviewSnapshot(verified: [app, prefs])

        let withNewCache = UninstallPreviewSnapshot(verified: [app, prefs, cache])
        guard case let .needsReview(addition) = preview.recheck(
            selected: [app, prefs], current: withNewCache, appBundle: app, status: { _ in .present }
        ) else { return XCTFail("Expected a review for the new cache") }
        XCTAssertEqual(addition.newPaths, [cache.path])
        XCTAssertTrue(addition.changedPaths.isEmpty)

        for (current, changedPath) in [
            (UninstallPreviewSnapshot(verified: [app]), prefs),
            (UninstallPreviewSnapshot(verified: [app, prefs], optional: [prefs]), prefs),
            (UninstallPreviewSnapshot(verified: [prefs]), app)
        ] {
            guard case let .needsReview(review) = preview.recheck(
                selected: [app, prefs], current: current, appBundle: app, status: { _ in .present }
            ) else { return XCTFail("Expected a review for the changed item") }
            XCTAssertEqual(review.changedPaths, [changedPath.path])
            XCTAssertTrue(review.newPaths.isEmpty)
        }
        let unreadable = preview.recheck(selected: [app, prefs], current: preview, appBundle: app) {
            $0 == prefs ? .unreadable : .present
        }
        guard case let .needsReview(review) = unreadable else { return XCTFail("Expected a review for the unreadable item") }
        XCTAssertEqual(review.changedPaths, [prefs.path])
    }

    func testUninstallRecheckIgnoresNewOptInData() {
        let app = URL(fileURLWithPath: "/Applications/Example.app")
        let cache = URL(fileURLWithPath: "/tmp/cache")
        let profile = URL(fileURLWithPath: "/tmp/profile")
        let preview = UninstallPreviewSnapshot(verified: [app, cache])
        let current = UninstallPreviewSnapshot(verified: [app, cache, profile], optional: [profile])

        let recheck = preview.recheck(selected: [app, cache], current: current, appBundle: app) { _ in .present }
        guard case let .ready(remaining, _) = recheck else { return XCTFail("Expected a move plan") }
        XCTAssertEqual(remaining, [app, cache])
    }

    func testUninstallRecheckIgnoresNewFilesOutsideADataOnlySelection() {
        let app = URL(fileURLWithPath: "/Applications/Example.app")
        let cache = URL(fileURLWithPath: "/tmp/cache")
        let log = URL(fileURLWithPath: "/tmp/log")
        let preview = UninstallPreviewSnapshot(verified: [app, cache])
        let current = UninstallPreviewSnapshot(verified: [app, cache, log])

        let recheck = preview.recheck(selected: [cache], current: current, appBundle: app) { _ in .present }
        guard case let .ready(remaining, _) = recheck else { return XCTFail("Expected a move plan") }
        XCTAssertEqual(remaining, [cache])
    }

    func testUninstallRecheckIgnoresNewFilesThatAlreadyDisappeared() {
        let app = URL(fileURLWithPath: "/Applications/Example.app")
        let temporaryFile = URL(fileURLWithPath: "/tmp/transient")
        let preview = UninstallPreviewSnapshot(verified: [app])
        let current = UninstallPreviewSnapshot(verified: [app, temporaryFile])

        let recheck = preview.recheck(selected: [app], current: current, appBundle: app) {
            $0 == temporaryFile ? .missing : .present
        }
        guard case let .ready(remaining, alreadyMissing) = recheck else { return XCTFail("Expected a move plan") }
        XCTAssertEqual(remaining, [app])
        XCTAssertTrue(alreadyMissing.isEmpty)
    }

    func testUninstallRefreshPreservesPriorSelectionWithoutSelectingNewFiles() {
        let app = URL(fileURLWithPath: "/Applications/Example.app")
        let profile = URL(fileURLWithPath: "/tmp/profile")
        let cache = URL(fileURLWithPath: "/tmp/cache")
        let newFile = URL(fileURLWithPath: "/tmp/new")
        let preview = UninstallPreviewSnapshot(verified: [app, profile, cache], optional: [profile])
        let current = UninstallPreviewSnapshot(verified: [app, profile, cache, newFile], optional: [profile, cache])

        XCTAssertEqual(preview.selectionStillApproved([app, profile, cache], current: current), [app, profile])
    }

    func testUninstallSupplementalSearchSkipsTheSharedTemporaryDirectory() {
        let locations = Locations()
        let sharedTemp = URL(fileURLWithPath: "/private/tmp").standardizedFileURL

        XCTAssertFalse(locations.apps.paths.contains { URL(fileURLWithPath: $0).standardizedFileURL.path == sharedTemp.path })
        XCTAssertTrue(locations.isProtectedFromDeletion(sharedTemp))
    }

    func testUninstallMovesTheAppAfterAllSelectedData() {
        let app = URL(fileURLWithPath: "/Applications/Example.app")
        let cache = URL(fileURLWithPath: "/tmp/example-cache")
        let preferences = URL(fileURLWithPath: "/tmp/example-preferences")

        let complete = FileManagerUndo.uninstallMoveOrder([app, cache, preferences], requestedCount: 3, appBundle: app)
        XCTAssertEqual(complete.urls, [cache, preferences, app])
        XCTAssertTrue(complete.stopOnFailure)

        let missing = FileManagerUndo.uninstallMoveOrder([app, cache], requestedCount: 3, appBundle: app)
        XCTAssertEqual(missing.urls, [cache])
        XCTAssertFalse(missing.stopOnFailure)
    }

    func testUninstallKeepsVerifiedChildrenAndSkipsTrash() {
        let parent = URL(fileURLWithPath: "/Applications/Vendor")
        let app = parent.appendingPathComponent("Example.app")
        let resource = app.appendingPathComponent("Contents/Resources")
        let trashedCopy = URL(fileURLWithPath: "/Volumes/External/.Trashes/501/Example.app")
        let appData = URL(fileURLWithPath: "/tmp/data")
        let similarlyNamedData = URL(fileURLWithPath: "/tmp/data-backup")
        let nestedData = appData.appendingPathComponent("nested")

        let candidates = DeletionSafetyPolicy.uninstallCandidates(
            [parent, app, resource, app, trashedCopy, nestedData, similarlyNamedData, appData],
            appBundle: app,
            ownedFiles: [nestedData]
        )

        XCTAssertEqual(Set(candidates), [app, similarlyNamedData, nestedData])
        XCTAssertEqual(candidates.count, 3)
    }

    func testUninstallDoesNotFollowASymlinkToSharedData() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let caches = root.appendingPathComponent("Library/Caches")
        let shared = root.appendingPathComponent("Shared")
        try manager.createDirectory(at: caches, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: shared, withIntermediateDirectories: true)
        let symlink = caches.appendingPathComponent("com.example.Example")
        try manager.createSymbolicLink(at: symlink, withDestinationURL: shared)

        let found = DeletionSafetyPolicy.ownedLibraryFiles(
            bundleIdentifier: "com.example.Example", userLibrary: caches.deletingLastPathComponent(), localLibrary: nil
        ) { _, _ in XCTFail("The fixture is readable") }

        XCTAssertTrue(found.isEmpty)
    }

    func testAutomaticCaskCleanupRequiresAnExactSingleAppReceipt() {
        let receipt: [String: Any] = [
            "uninstall_flight_blocks": false,
            "uninstall_artifacts": [["app": ["Example.app"]], ["zap": ["trash": ["~/Library/Shared"]]]]
        ]
        let config = ["default": ["appdir": "/Applications"], "explicit": ["appdir": "/Install.Apps"]]
        let app = URL(fileURLWithPath: "/Install.Apps/Example.app")

        XCTAssertTrue(HomebrewUninstaller.simpleReceiptMatches(receipt, config: config, appBundle: app))
        XCTAssertFalse(HomebrewUninstaller.simpleReceiptMatches(
            receipt, config: config, appBundle: URL(fileURLWithPath: "/Applications/Example.app")
        ))
        var complexReceipt = receipt
        complexReceipt["uninstall_artifacts"] = [["app": ["Example.app"]], ["app": ["Other.app"]]]
        XCTAssertFalse(HomebrewUninstaller.simpleReceiptMatches(complexReceipt, config: config, appBundle: app))
        complexReceipt["uninstall_artifacts"] = [["app": ["Example.app"]], ["uninstall": ["script": "cleanup"]]]
        XCTAssertFalse(HomebrewUninstaller.simpleReceiptMatches(complexReceipt, config: config, appBundle: app))
    }

    func testUnreadableOriginalLocationCannotBeConfirmedAsRemoved() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let protected = root.appendingPathComponent("protected")
        try manager.createDirectory(at: protected, withIntermediateDirectories: true)
        defer {
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: protected.path)
            try? manager.removeItem(at: root)
        }
        let original = protected.appendingPathComponent("original")
        let trashed = root.appendingPathComponent("old-trash-entry")
        try Data().write(to: original)
        try Data().write(to: trashed)
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: protected.path)

        XCTAssertTrue(fileSystemItemMayExist(at: original))

        let result = TrashResult.confirmed(requested: [original], filePairs: [(trashed, original)])

        XCTAssertTrue(result.moved.isEmpty)
        XCTAssertEqual(result.failed, [original])
    }

    func testLegacyRetryWithNoRemainingSourcesCompletesWithoutAnotherMove() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertTrue(FileManagerUndo.shared.deleteFiles(at: [missing]))
    }

    func testMovedRelativeSymbolicLinkIsRecordedEvenWhenItsTargetIsNowMissing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original-link")
        let trashed = root.appendingPathComponent("trashed-link")
        try FileManager.default.createSymbolicLink(atPath: trashed.path, withDestinationPath: "missing-relative-target")

        let result = TrashResult.confirmed(requested: [original], filePairs: [(trashed, original)])

        XCTAssertEqual(result.moved, [original])
        XCTAssertTrue(result.failed.isEmpty)
        XCTAssertTrue(result.succeeded)
    }

    func testOnlyConfirmsFilesThatReachedTrashAndLeftTheirOriginalLocation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let moved = root.appendingPathComponent("moved")
        let failed = root.appendingPathComponent("failed")
        let duplicate = root.appendingPathComponent("duplicate")
        let movedTrash = root.appendingPathComponent("moved-trash")
        let failedTrash = root.appendingPathComponent("failed-trash")
        let duplicateTrash = root.appendingPathComponent("duplicate-trash")
        for url in [movedTrash, failed, duplicate, duplicateTrash] {
            try Data().write(to: url)
        }

        let result = TrashResult.confirmed(
            requested: [moved, failed, duplicate],
            filePairs: [(movedTrash, moved), (failedTrash, failed), (duplicateTrash, duplicate)]
        )

        XCTAssertEqual(result.moved, [moved])
        XCTAssertEqual(result.failed, [failed, duplicate])
        XCTAssertFalse(result.succeeded)
    }

    @MainActor
    func testFailedDeletionRetainsAppFilesAndSelectionForRetry() {
        let state = AppState()
        var app = AppInfo.empty
        let file = URL(fileURLWithPath: "/tmp/example-cache")
        app.fileSize = [file: 128]
        state.appInfo = app
        state.sortedApps = [app]
        state.selectedItems = [file]

        let removed = state.applyTrashResult(TrashResult(moved: [], failed: [file]))

        XCTAssertFalse(removed)
        XCTAssertEqual(state.sortedApps.count, 1)
        XCTAssertEqual(state.appInfo.fileSize, [file: 128])
        XCTAssertEqual(state.selectedItems, [file])
    }

    @MainActor
    func testPartialDeletionRetainsOnlyFailedFiles() {
        let state = AppState()
        var app = AppInfo.empty
        let moved = URL(fileURLWithPath: "/tmp/example-cache")
        let failed = URL(fileURLWithPath: "/tmp/example-preferences")
        app.fileSize = [moved: 128, failed: 256]
        state.appInfo = app
        state.selectedItems = [moved, failed]

        XCTAssertFalse(state.applyTrashResult(TrashResult(moved: [moved], failed: [failed])))
        XCTAssertEqual(state.appInfo.fileSize, [failed: 256])
        XCTAssertEqual(state.selectedItems, [failed])
    }

    func testFilteringReportsHiddenSelection() {
        let cache = URL(fileURLWithPath: "/tmp/cache")
        let preferences = URL(fileURLWithPath: "/tmp/preferences")
        let summary = FileSelectionSummary(selected: [cache, preferences], visible: [cache])

        XCTAssertEqual(summary.visibleSelectedCount, 1)
        XCTAssertEqual(summary.hiddenSelectedCount, 1)
        XCTAssertTrue(summary.allVisibleSelected)
        XCTAssertEqual(summary.togglingVisibleSelection(), [preferences])
    }

    func testSelectingVisibleItemsPreservesHiddenSelection() {
        let cache = URL(fileURLWithPath: "/tmp/cache")
        let preferences = URL(fileURLWithPath: "/tmp/preferences")
        let summary = FileSelectionSummary(selected: [preferences], visible: [cache])

        XCTAssertFalse(summary.allVisibleSelected)
        XCTAssertEqual(summary.togglingVisibleSelection(), [cache, preferences])
        XCTAssertEqual(summary.selectingOnlyVisible(), [cache])
    }

    func testEmptySearchResultsCannotToggleHiddenSelection() {
        let cache = URL(fileURLWithPath: "/tmp/cache")
        let summary = FileSelectionSummary(selected: [cache], visible: [])

        XCTAssertFalse(summary.allVisibleSelected)
        XCTAssertEqual(summary.togglingVisibleSelection(), [cache])
        XCTAssertEqual(summary.hiddenSelectedCount, 1)
    }

    func testReplacingScanRejectsOldCompletionAndCancellationRejectsCurrentCompletion() {
        let coordinator = AppScanCoordinator()
        let first = coordinator.start()
        let second = coordinator.start()

        XCTAssertFalse(coordinator.isCurrent(first))
        XCTAssertTrue(coordinator.isCurrent(second))
        XCTAssertFalse(coordinator.finish(first))
        coordinator.cancel()
        XCTAssertFalse(coordinator.isCurrent(second))
        XCTAssertFalse(coordinator.finish(second))
    }

    func testCompletedScanCannotPublishAgain() {
        let coordinator = AppScanCoordinator()
        let scan = coordinator.start()

        XCTAssertTrue(coordinator.finish(scan))
        XCTAssertFalse(coordinator.finish(scan))
        XCTAssertFalse(coordinator.isCurrent(scan))
    }
}
