import Foundation
import Security

/// Read-only associations for the uninstall report. These paths do not establish deletion ownership.
enum UninstallRelatedComponents {
    static func relatedItems(
        appBundle: URL, userLibrary: URL, installedApps: [URL], onReadError: (Error, String) -> Void
    ) -> [URL: String] {
        let bundle = appBundle.standardizedFileURL
        guard !DeletionSafetyPolicy.isSystemApp(bundle), DeletionSafetyPolicy.isUnaliased(bundle) else { return [:] }
        var result = groupItems(appBundle: bundle, userLibrary: userLibrary, installedApps: installedApps,
                                declaredGroups: declaredGroups(in:), onReadError: onReadError)
        result.merge(installerItems(appBundle: bundle, onReadError: onReadError)) { group, _ in group }
        return result
    }

    static func groupIdentifiers(_ identifiers: [String], teamIdentifier: String?) -> Set<String> {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        return Set(identifiers.filter { identifier in
            let parts = identifier.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(allowed.contains) }) else {
                return false
            }
            return parts[0] == "group" || teamIdentifier.map { parts[0] == $0 } == true
        })
    }

    static func groupItems(
        appBundle: URL, userLibrary: URL, installedApps: [URL], declaredGroups: (URL) -> Set<String>,
        onReadError: (Error, String) -> Void
    ) -> [URL: String] {
        let groups = declaredGroups(appBundle)
        guard !groups.isEmpty else { return [:] }
        let root = userLibrary.appendingPathComponent("Group Containers")
        guard DeletionSafetyPolicy.isUnaliased(root) else { return [:] }
        let manager = FileManager.default
        let containers: [URL]
        do {
            containers = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
        } catch {
            if !DeletionSafetyPolicy.isMissingFileError(error) { onReadError(error, root.path) }
            return [:]
        }

        var found: [URL: String] = [:]
        for container in containers where groups.contains(container.lastPathComponent) {
            guard DeletionSafetyPolicy.isUnaliased(container) else { continue }
            let metadata = container.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")
            guard DeletionSafetyPolicy.isUnaliased(metadata) else { continue }
            do {
                guard try container.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { continue }
            } catch {
                if !DeletionSafetyPolicy.isMissingFileError(error) { onReadError(error, container.path) }
                continue
            }
            do {
                let data = try Data(contentsOf: metadata)
                let contents = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                guard contents?["MCMMetadataIdentifier"] as? String == container.lastPathComponent else { continue }
            } catch {
                if !DeletionSafetyPolicy.isMissingFileError(error) {
                    onReadError(error, metadata.path)
                    let underlying = error as NSError
                    guard underlying.domain == NSCocoaErrorDomain && underlying.code == NSFileReadNoPermissionError else {
                        continue
                    }
                }
            }
            found[container.standardizedFileURL] = container.lastPathComponent
        }
        guard !found.isEmpty else { return [:] }

        let targetPath = appBundle.resolvingSymlinksInPath().path
        var seen: Set<String> = [targetPath]
        var otherUsers: [String: Set<String>] = [:]
        let foundGroups = Set(found.values)
        for candidate in installedApps {
            let bundle = candidate.resolvingSymlinksInPath().standardizedFileURL
            guard seen.insert(bundle.path).inserted, !bundle.path.hasPrefix(targetPath + "/"),
                  !DeletionSafetyPolicy.isInTrash(bundle) else { continue }
            for group in declaredGroups(bundle).intersection(foundGroups) {
                otherUsers[group, default: []].insert(bundle.deletingPathExtension().lastPathComponent)
            }
        }

        return found.mapValues { group in
            if let users = otherUsers[group], !users.isEmpty {
                let names = users.sorted().formatted(.list(type: .and))
                return String(localized: "App Group declared by this app and also used by \(names)")
            }
            return String(localized: "App Group declared by this app. Other users are unknown.")
        }
    }

    private static func declaredGroups(in bundle: URL) -> Set<String> {
        var codePaths = [bundle]
        let embeddedLocations: [(String, String)] = [
            ("Contents/PlugIns", "appex"),
            ("Contents/XPCServices", "xpc"),
            ("Contents/Applications", "app"),
            ("Contents/Library/LoginItems", "app"),
            ("Contents/Library/SystemExtensions", "systemextension")
        ]
        for (location, suffix) in embeddedLocations {
            let directory = bundle.appendingPathComponent(location)
            guard DeletionSafetyPolicy.isUnaliased(directory),
                  let contents = try? FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
                  ) else { continue }
            codePaths.append(contentsOf: contents.filter {
                $0.pathExtension == suffix && DeletionSafetyPolicy.isUnaliased($0)
            })
        }

        return codePaths.reduce(into: Set<String>()) { groups, path in
            var code: SecStaticCode?
            var information: CFDictionary?
            let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation)
            guard SecStaticCodeCreateWithPath(path as CFURL, [], &code) == errSecSuccess, let code,
                  SecCodeCopySigningInformation(code, infoFlags, &information) == errSecSuccess,
                  let info = information as? [String: Any],
                  let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
                  let identifiers = entitlements["com.apple.security.application-groups"] as? [String],
                  SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSBasicValidateOnly), nil) == errSecSuccess
            else { return }
            groups.formUnion(groupIdentifiers(identifiers, teamIdentifier: info[kSecCodeInfoTeamIdentifier as String] as? String))
        }
    }

    private static func installerItems(appBundle: URL, onReadError: (Error, String) -> Void) -> [URL: String] {
        // The receipt scan is scoped to the boot volume, where root-relative installer payload paths are meaningful.
        guard appBundle.pathExtension == "app", !appBundle.path.hasPrefix("/Volumes/"),
              !appBundle.path.hasPrefix("/Network/"), !DeletionSafetyPolicy.isInTrash(appBundle) else { return [:] }
        let volume = URL(fileURLWithPath: "/", isDirectory: true)
        let appPath = appBundle.path
        let executable = Bundle(url: appBundle)?.executableURL.flatMap { url in
            url.path.hasPrefix(appPath + "/") && DeletionSafetyPolicy.isUnaliased(url) ? url : nil
        }
        var queriedOwners = Set<String>()
        for anchor in [appBundle, executable].compactMap({ $0 }) {
            if let data = try? NativeSystemTool.run("/usr/sbin/pkgutil", ["--file-info-plist", anchor.path], timeout: 1),
               !data.isEmpty, let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) {
                let records = (plist as? [[String: Any]]) ?? [plist as? [String: Any] ?? [:]]
                queriedOwners.formUnion(records.compactMap { $0["pkgid"] as? String })
            }
        }

        // Some Installer databases return no owner for a precise path. Require the exact path in the BOM
        // even for a queried owner, and bound the fallback search to compatible, non-system receipts.
        let receipts = PKGManager.getAllPackages().compactMap { receipt -> (id: String, prefix: String, bom: URL)? in
            guard let id = receipt.packageIdentifier() as? String, !id.isEmpty, !id.lowercased().hasPrefix("com.apple."),
                  let prefix = receipt.installPrefixPath() as? String,
                  let installRoot = installRoot(volume: volume, prefix: prefix),
                  installRoot.path == "/" || appPath == installRoot.path || appPath.hasPrefix(installRoot.path + "/"),
                  let path = (receipt.receiptStoragePaths() as? [String])?.compactMap(receiptBOMURL).first
            else { return nil }
            return (id, prefix, path)
        }.sorted { first, second in
            let firstIsOwner = queriedOwners.contains(first.id)
            let secondIsOwner = queriedOwners.contains(second.id)
            if firstIsOwner != secondIsOwner { return firstIsOwner }
            return first.id < second.id
        }

        let deadline = Date().addingTimeInterval(2)
        var result: [URL: String] = [:]
        for receipt in receipts.prefix(48) {
            let timeRemaining = deadline.timeIntervalSinceNow
            guard timeRemaining > 0 else { break }
            guard let size = try? receipt.bom.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 8 * 1024 * 1024,
                  let data = try? NativeSystemTool.run("/usr/bin/lsbom", ["-p", "Mf", receipt.bom.path],
                                                      timeout: min(1, timeRemaining)),
                  data.count <= 2 * 1024 * 1024, let bom = String(data: data, encoding: .utf8),
                  let payload = packagePayload(appBundle: appBundle, executable: executable, volume: volume,
                                               installPrefix: receipt.prefix, bom: bom, onReadError: onReadError)
            else { continue }
            let reason = String(localized: "Payload listed in installer receipt \(receipt.id)")
            for path in payload where result[path] == nil { result[path] = reason }
        }
        return result
    }

    static func receiptBOMURL(_ storage: String) -> URL? {
        guard storage.hasPrefix("/"), storage.hasSuffix(".bom") else { return nil }
        let path = URL(fileURLWithPath: storage).resolvingSymlinksInPath().standardizedFileURL
        let receiptRoots = ["/var/db/receipts/", "/private/var/db/receipts/", "/Library/Receipts/"]
        return path.pathExtension == "bom" && receiptRoots.contains(where: { path.path.hasPrefix($0) }) ? path : nil
    }

    static func packagePayload(
        appBundle: URL, executable: URL?, volume: URL, installPrefix: String, bom: String,
        onReadError: (Error, String) -> Void
    ) -> Set<URL>? {
        guard let root = installRoot(volume: volume, prefix: installPrefix) else { return nil }
        let appPath = appBundle.standardizedFileURL.path
        let executablePath = executable?.standardizedFileURL.path
        var ownsApp = false
        var leaves: [URL] = []
        for line in bom.split(whereSeparator: \.isNewline) {
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard columns.count == 2, let kind = columns[0].first, kind == "d" || kind == "-" else { continue }
            let relative = columns[1].hasPrefix("./") ? columns[1].dropFirst(2) : columns[1][...]
            guard relative == "." || isSafeRelativePath(relative) else { continue }
            let url = relative == "." ? root : root.appendingPathComponent(String(relative)).standardizedFileURL
            if (kind == "d" && url.path == appPath) || (kind == "-" && url.path == executablePath) {
                ownsApp = true
            }
            guard kind == "-", !url.path.hasPrefix(appPath + "/"), isConventionalPayload(url, volume: volume) else {
                continue
            }
            leaves.append(url)
        }
        guard ownsApp else { return nil }

        return Set(leaves.filter { url in
            guard DeletionSafetyPolicy.isUnaliased(url) else { return false }
            do {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isAliasFileKey])
                return values.isRegularFile == true && values.isAliasFile != true
            } catch {
                if !DeletionSafetyPolicy.isMissingFileError(error) { onReadError(error, url.path) }
                return false
            }
        })
    }

    private static func installRoot(volume: URL, prefix: String) -> URL? {
        let relative = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if relative.isEmpty || relative == "." { return volume.standardizedFileURL }
        guard isSafeRelativePath(relative[...]) else { return nil }
        return volume.appendingPathComponent(relative).standardizedFileURL
    }

    private static func isSafeRelativePath(_ path: Substring) -> Bool {
        !path.contains("\0") && !path.contains("\t") && !path.contains(where: \.isNewline)
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".." && !$0.hasPrefix("._")
            }
    }

    private static func isConventionalPayload(_ url: URL, volume: URL) -> Bool {
        let parts = url.pathComponents.dropFirst(volume.standardizedFileURL.pathComponents.count)
        guard !parts.contains(where: { $0.lowercased().hasSuffix(".app") }) else { return false }
        let localLibraryRoots: Set<String> = [
            "Application Support", "Audio", "Extensions", "Frameworks", "Internet Plug-Ins", "LaunchAgents",
            "LaunchDaemons", "PreferencePanes", "Preferences", "PrivilegedHelperTools", "SystemExtensions"
        ]
        let localCommandRoots: Set<String> = ["bin", "etc", "lib", "libexec", "sbin", "share"]
        if parts.count >= 3 && parts.first == "Library" {
            return localLibraryRoots.contains(parts[parts.startIndex + 1])
        }
        if parts.count >= 4 && parts.starts(with: ["usr", "local"]) {
            return localCommandRoots.contains(parts[parts.startIndex + 2])
        }
        return false
    }
}
