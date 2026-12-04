import Foundation
import Security

enum UninstallSupportArtifacts {
    static func runtimePaths(
        bundleIdentifier: String,
        appBundle: URL?,
        darwinCacheDirectory: URL?,
        darwinTempDirectory: URL?,
        installedApps: [URL],
        signingIdentity: (URL, URL) -> (identifier: String, team: String)? = runtimeSigningIdentity,
        onReadError: (Error, String) -> Void
    ) -> Set<URL> {
        guard DeletionSafetyPolicy.isValidPreferenceIdentifier(bundleIdentifier) else { return [] }
        var result = Set<URL>()
        var checkingCompetingApps = false
        var competingReadFailed = false

        func report(_ error: Error, _ path: String) {
            guard !DeletionSafetyPolicy.isMissingFileError(error) else { return }
            if checkingCompetingApps {
                competingReadFailed = true
            } else {
                onReadError(error, path)
            }
        }

        if let darwinTempDirectory {
            let state = darwinTempDirectory.appendingPathComponent(bundleIdentifier + ".savedState")
            if isExpectedItem(state, directory: true, onReadError: report) {
                result.insert(state.standardizedFileURL)
            }
        }
        guard let app = appBundle?.standardizedFileURL, app.pathExtension == "app",
              let cache = darwinCacheDirectory,
              isExpectedItem(app, directory: true, onReadError: report) else { return result }

        let manager = FileManager.default
        func contents(of directory: URL) -> [URL] {
            guard isExpectedItem(directory, directory: true, onReadError: report) else { return [] }
            do {
                return try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                    .map { directory.appendingPathComponent($0.lastPathComponent) }
            } catch {
                report(error, directory.path)
                return []
            }
        }

        func helpers(in bundle: URL) -> [URL] {
            let frameworks = contents(of: bundle.appendingPathComponent("Contents/Frameworks"))
            var entries = frameworks
            for location in ["Contents/Helpers", "Contents/Applications", "Contents/Library/LoginItems"] {
                entries += contents(of: bundle.appendingPathComponent(location))
            }
            for framework in frameworks where framework.pathExtension == "framework" {
                guard isExpectedItem(framework, directory: true, onReadError: report) else { continue }
                entries += contents(of: framework.appendingPathComponent("Helpers"))
                // Read physical framework versions directly, without following the Helpers or Current links.
                for version in contents(of: framework.appendingPathComponent("Versions")) {
                    guard version.lastPathComponent != "Current",
                          isExpectedItem(version, directory: true, onReadError: report) else { continue }
                    entries += contents(of: version.appendingPathComponent("Helpers"))
                }
            }
            return entries.filter { $0.pathExtension == "app" && isExpectedItem($0, directory: true, onReadError: report) }
        }

        func metadata(in bundle: URL) -> [String: Any]? {
            let plist = bundle.appendingPathComponent("Contents/Info.plist")
            guard isExpectedItem(plist, directory: false, onReadError: report) else { return nil }
            do {
                let file = try FileHandle(forReadingFrom: plist)
                defer { try? file.close() }
                let limit = 1024 * 1024
                guard let data = try file.read(upToCount: limit + 1) else { return nil }
                guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
                return try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            } catch {
                report(error, plist.path)
                return nil
            }
        }

        func signedTeam(of bundle: URL, info: [String: Any], identifier: String) -> String? {
            guard info["CFBundlePackageType"] as? String == "APPL",
                  let name = info["CFBundleExecutable"] as? String, !name.isEmpty,
                  name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) else { return nil }
            let executable = bundle.appendingPathComponent("Contents/MacOS").appendingPathComponent(name)
            guard isExpectedItem(executable, directory: false, onReadError: report),
                  manager.isExecutableFile(atPath: executable.path),
                  let identity = signingIdentity(bundle, executable),
                  identity.identifier == identifier, !identity.team.isEmpty else { return nil }
            return identity.team
        }

        guard let appInfo = metadata(in: app), appInfo["CFBundleIdentifier"] as? String == bundleIdentifier else { return result }
        var candidates: [String: URL] = [:]
        var appTeam: String?
        for helper in helpers(in: app) {
            guard let info = metadata(in: helper), let identifier = info["CFBundleIdentifier"] as? String,
                  identifier.hasPrefix(bundleIdentifier + "."), DeletionSafetyPolicy.isValidPreferenceIdentifier(identifier) else { continue }
            let leaf = cache.appendingPathComponent(identifier)
            guard isExpectedItem(leaf, directory: true, onReadError: report) else { continue }
            if appTeam == nil { appTeam = signedTeam(of: app, info: appInfo, identifier: bundleIdentifier) }
            guard let appTeam else { return result }
            guard signedTeam(of: helper, info: info, identifier: identifier) == appTeam else { continue }
            candidates[identifier.lowercased()] = leaf.standardizedFileURL
        }
        guard !candidates.isEmpty else { return result }

        checkingCompetingApps = true
        let appPath = app.resolvingSymlinksInPath().standardizedFileURL.path
        var seen: Set<String> = [appPath]
        for location in installedApps where location.isFileURL {
            let other = location.resolvingSymlinksInPath().standardizedFileURL
            guard seen.insert(other.path).inserted, !other.path.hasPrefix(appPath + "/"),
                  other.pathExtension == "app", !DeletionSafetyPolicy.isInTrash(other),
                  isExpectedItem(other, directory: true, onReadError: report) else { continue }
            // An installed app can ship the same helper identifier even if its own identifier differs.
            for bundle in [other] + helpers(in: other) {
                if let identifier = metadata(in: bundle)?["CFBundleIdentifier"] as? String {
                    candidates.removeValue(forKey: identifier.lowercased())
                }
            }
            if candidates.isEmpty || competingReadFailed { return result }
        }
        if !competingReadFailed { result.formUnion(candidates.values) }
        return result
    }

    private static func runtimeSigningIdentity(_ bundle: URL, _ executable: URL) -> (identifier: String, team: String)? {
        var code: SecStaticCode?
        var information: CFDictionary?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let info = information as? [String: Any],
              (info[kSecCodeInfoMainExecutable as String] as? URL)?.resolvingSymlinksInPath().standardizedFileURL.path
                == executable.resolvingSymlinksInPath().standardizedFileURL.path,
              let identifier = info[kSecCodeInfoIdentifier as String] as? String,
              DeletionSafetyPolicy.isValidPreferenceIdentifier(identifier),
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty,
              team.allSatisfy("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".contains) else { return nil }

        let expression = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSDoNotValidateResources)
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { return nil }
        return (identifier, team)
    }

    private static func isExpectedItem(_ url: URL, directory: Bool, onReadError: (Error, String) -> Void) -> Bool {
        guard url.isFileURL, DeletionSafetyPolicy.isUnaliased(url) else { return false }
        do {
            let values = try url.resourceValues(forKeys: [.nameKey, .isAliasFileKey, .isDirectoryKey, .isRegularFileKey])
            let hasExpectedType = directory ? values.isDirectory == true : values.isRegularFile == true
            return hasExpectedType && values.name == url.lastPathComponent && values.isAliasFile != true
        } catch {
            if !DeletionSafetyPolicy.isMissingFileError(error) { onReadError(error, url.path) }
            return false
        }
    }

    static func ownedPaths(
        bundleIdentifier: String,
        userLibrary: URL,
        localLibrary: URL?,
        appBundle: URL?,
        onReadError: (Error, String) -> Void
    ) -> Set<URL> {
        guard DeletionSafetyPolicy.isValidPreferenceIdentifier(bundleIdentifier) else { return [] }
        var result = Set<URL>()

        func reportReadError(_ error: Error, at url: URL) {
            if !DeletionSafetyPolicy.isMissingFileError(error) { onReadError(error, url.path) }
        }

        func exists(_ url: URL, directory: Bool) -> Bool {
            isExpectedItem(url, directory: directory, onReadError: onReadError)
        }

        for path in [
            "WebKit/com.apple.WebKit.WebContent",
            "Caches/com.plausiblelabs.crashreporter.data",
            "Caches/com.crashlytics.data",
            "Application Support/com.bugsnag.Bugsnag"
        ] {
            let owned = userLibrary.appendingPathComponent(path).appendingPathComponent(bundleIdentifier)
            if exists(owned, directory: true) { result.insert(owned.standardizedFileURL) }
        }
        let preferences = userLibrary.appendingPathComponent("SyncedPreferences/\(bundleIdentifier).plist")
        if exists(preferences, directory: false) { result.insert(preferences.standardizedFileURL) }

        guard let appBundle, DeletionSafetyPolicy.isUnaliased(appBundle),
              Bundle(url: appBundle)?.bundleIdentifier == bundleIdentifier else { return result }

        func addReports(in directory: URL, extensions: Set<String>) {
            guard exists(directory, directory: true) else { return }
            let reports: [URL]
            do {
                reports = try FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
                )
            } catch {
                reportReadError(error, at: directory)
                return
            }
            for report in reports where extensions.contains(report.pathExtension) && exists(report, directory: false) {
                do {
                    let belongsToBundle = try report.pathExtension == "crash"
                        ? legacyCrashBelongsToBundle(report, appBundle: appBundle)
                        : DeletionSafetyPolicy.diagnosticReportBelongsToBundle(report, appBundle: appBundle)
                    if belongsToBundle { result.insert(report.standardizedFileURL) }
                } catch {
                    reportReadError(error, at: report)
                }
            }
        }

        for library in [userLibrary, localLibrary].compactMap({ $0 }) {
            let directory = library.appendingPathComponent("Logs/DiagnosticReports")
            addReports(in: directory, extensions: ["crash"])
            addReports(in: directory.appendingPathComponent("Retired"), extensions: ["crash", "diag", "ips"])
        }
        return result
    }

    private static func legacyCrashBelongsToBundle(_ report: URL, appBundle: URL) throws -> Bool {
        let file = try FileHandle(forReadingFrom: report)
        defer { try? file.close() }
        // The process identity is in the header, before the exception details and backtrace.
        guard let prefix = try file.read(upToCount: 32 * 1024) else { return false }
        let lines = String(decoding: prefix, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard lines.first?.hasPrefix("Process:") == true,
              let exceptionIndex = lines.firstIndex(where: { $0.hasPrefix("Exception Type:") }) else { return false }
        let header = lines[..<exceptionIndex]
        let paths = header.filter { $0.hasPrefix("Path:") }
        let identifiers = header.filter { $0.hasPrefix("Identifier:") }
        guard paths.count == 1, identifiers.count == 1,
              header.contains(where: { $0.hasPrefix("Date/Time:") }) else { return false }
        let path = paths[0].dropFirst("Path:".count).trimmingCharacters(in: .whitespaces)
        let identifier = identifiers[0].dropFirst("Identifier:".count).trimmingCharacters(in: .whitespaces)
        return DeletionSafetyPolicy.diagnosticProcessBelongsToBundle(path: path, identifier: identifier, appBundle: appBundle)
    }
}
