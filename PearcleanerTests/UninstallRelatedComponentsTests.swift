import XCTest
@testable import Pearcleaner

final class UninstallRelatedComponentsTests: XCTestCase {
    func testAcceptsOnlyWellFormedDeclaredGroupIdentifiers() {
        XCTAssertEqual(UninstallRelatedComponents.groupIdentifiers([
            "group.com.example.editor", "ABC1234567.editor.shared", "OTHER12345.editor.shared",
            "com.example.editor", "group...editor", "group.com/example", "group.com.example "
        ], teamIdentifier: "ABC1234567"), ["group.com.example.editor", "ABC1234567.editor.shared"])
    }

    func testAppGroupsUseExactContainersAndIdentifyOtherInstalledApps() throws {
        try withFixture { root in
            let library = root.appendingPathComponent("Library")
            let containers = library.appendingPathComponent("Group Containers")
            let app = root.appendingPathComponent("Applications/Editor.app")
            let other = root.appendingPathComponent("Applications/Viewer.app")
            let alias = root.appendingPathComponent("Applications/Editor Alias.app")
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: app)

            let shared = try makeDirectory("group.com.example.shared", in: containers)
            let unknown = try makeDirectory("ABC1234567.editor", in: containers)
            let mismatched = try makeDirectory("group.com.example.mismatch", in: containers)
            _ = try makeDirectory("group.com.example.Editor", in: containers)
            let linked = containers.appendingPathComponent("group.com.example.linked")
            try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: shared)
            let metadata = mismatched.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")
            try PropertyListSerialization.data(fromPropertyList: ["MCMMetadataIdentifier": "group.com.example.other"],
                                               format: .binary, options: 0).write(to: metadata)

            let items = UninstallRelatedComponents.groupItems(
                appBundle: app, userLibrary: library, installedApps: [app, alias, other],
                declaredGroups: { bundle in
                    if bundle == other { return ["group.com.example.shared"] }
                    return ["group.com.example.shared", "ABC1234567.editor", "group.com.example.mismatch",
                            "group.com.example.editor", "group.com.example.linked"]
                },
                onReadError: { error, path in XCTFail("Unexpected error at \(path): \(error)") }
            )
            XCTAssertEqual(Set(items.keys.map(\.path)), [shared.path, unknown.path])
            XCTAssertTrue(items.first(where: { $0.key.path == shared.path })?.value.contains("Viewer") == true)
            XCTAssertFalse(items.first(where: { $0.key.path == unknown.path })?.value.contains("Editor Alias") == true)
        }
    }

    func testRequiresExactReceiptOwnershipOfAppOrMainExecutable() throws {
        try withFixture { root in
            let app = root.appendingPathComponent("Applications/Editor.app")
            let binary = app.appendingPathComponent("Contents/MacOS/Editor")
            let helper = "Library/LaunchAgents/com.example.editor.plist"
            _ = try makeFile(helper, in: root)
            XCTAssertNil(UninstallRelatedComponents.packagePayload(
                appBundle: app, executable: binary, volume: root, installPrefix: "/",
                bom: "-rwxr-xr-x \t./Applications/Editor Helper.app/Contents/MacOS/Editor\n-rw-r--r-- \t./\(helper)",
                onReadError: { _, _ in }
            ))
            let payload = UninstallRelatedComponents.packagePayload(
                appBundle: app, executable: binary, volume: root, installPrefix: "/",
                bom: "-rwxr-xr-x \t./Applications/Editor.app/Contents/MacOS/Editor\n-rw-r--r-- \t./\(helper)",
                onReadError: { _, _ in }
            )
            XCTAssertEqual(payload?.map(\.path), [root.appendingPathComponent(helper).path])
        }
    }

    func testReceiptReportsOnlyExistingUnaliasedRegularLeavesInAllowedLocations() throws {
        try withFixture { root in
            let app = root.appendingPathComponent("Applications/Editor.app")
            let helper = try makeFile("Library/LaunchAgents/com.example.editor.plist", in: root)
            let cli = try makeFile("usr/local/bin/editor", in: root)
            _ = try makeFile("Applications/Editor.app/Contents/MacOS/Editor", in: root)
            _ = try makeFile("Library/Receipts/com.example.editor.plist", in: root)
            _ = try makeFile("Library/Keychains/example", in: root)
            _ = try makeFile("Users/example/Documents/private.txt", in: root)
            _ = try makeFile("Library/Application Support/Other.app/Contents/MacOS/Other", in: root)
            _ = try makeDirectory("Library/LaunchDaemons/not-a-file", in: root)
            let linkedDir = root.appendingPathComponent("Library/PrivilegedHelperTools")
            try FileManager.default.createSymbolicLink(at: linkedDir, withDestinationURL: helper.deletingLastPathComponent())
            let linkedLeaf = root.appendingPathComponent("usr/local/bin/linked")
            try FileManager.default.createSymbolicLink(at: linkedLeaf, withDestinationURL: cli)

            let bom = """
            drwxr-xr-x \t./Applications/Editor.app
            -rw-r--r-- \t./Applications/Editor.app/Contents/MacOS/Editor
            drwxr-xr-x \t./Library/LaunchAgents
            -rw-r--r-- \t./Library/LaunchAgents/com.example.editor.plist
            -rw-r--r-- \t./Library/LaunchAgents/missing.plist
            -rw-r--r-- \t./Library/LaunchDaemons/not-a-file
            -rw-r--r-- \t./Library/PrivilegedHelperTools/com.example.editor.plist
            -rw-r--r-- \t./Library/Receipts/com.example.editor.plist
            -rw-r--r-- \t./Library/Keychains/example
            -rw-r--r-- \t./Library/Application Support/Other.app/Contents/MacOS/Other
            -rw-r--r-- \t./Users/example/Documents/private.txt
            -rw-r--r-- \t./usr/local/bin/../bin/editor
            -rw-r--r-- \t./usr/local/bin/editor
            lrwxr-xr-x \t./usr/local/bin/linked
            """
            let payload = UninstallRelatedComponents.packagePayload(
                appBundle: app, executable: nil, volume: root, installPrefix: "/",
                bom: bom, onReadError: { error, path in XCTFail("Unexpected error at \(path): \(error)") }
            )
            XCTAssertEqual(Set(payload?.map(\.path) ?? []), [helper.path, cli.path])
        }
    }

    func testReceiptInstallPrefixIsResolvedRelativeToVolume() throws {
        try withFixture { root in
            let app = root.appendingPathComponent("Library/Application Support/Vendor/Editor.app")
            let helper = try makeFile("Library/Application Support/Vendor/helper", in: root)
            let payload = UninstallRelatedComponents.packagePayload(
                appBundle: app, executable: nil, volume: root, installPrefix: "Library/Application Support/Vendor/",
                bom: "drwxr-xr-x \t./Editor.app\n-rw-r--r-- \t./helper",
                onReadError: { _, _ in }
            )
            XCTAssertEqual(payload?.map(\.path), [helper.path])
        }
    }

    func testReceiptBOMAcceptsTheBootVolumesVarAlias() {
        for root in ["/var/db/receipts/", "/private/var/db/receipts/"] {
            let bom = UninstallRelatedComponents.receiptBOMURL(root + "com.example.editor.bom")
            XCTAssertEqual(bom?.lastPathComponent, "com.example.editor.bom")
        }
        XCTAssertNil(UninstallRelatedComponents.receiptBOMURL("/Library/Receipts-or-other/com.example.editor.bom"))
    }

    private func withFixture(_ test: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try test(root)
    }

    private func makeDirectory(_ name: String, in root: URL) throws -> URL {
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeFile(_ path: String, in root: URL) throws -> URL {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: file)
        return file
    }
}
