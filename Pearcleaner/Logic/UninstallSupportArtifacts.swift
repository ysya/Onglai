import Foundation

enum UninstallSupportArtifacts {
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

        func isExpectedItem(_ url: URL, directory: Bool) -> Bool {
            guard DeletionSafetyPolicy.isUnaliased(url) else { return false }
            do {
                let values = try url.resourceValues(forKeys: [.nameKey, .isAliasFileKey, .isDirectoryKey, .isRegularFileKey])
                let hasExpectedType = directory ? values.isDirectory == true : values.isRegularFile == true
                return hasExpectedType && values.name == url.lastPathComponent && values.isAliasFile != true
            } catch {
                reportReadError(error, at: url)
                return false
            }
        }

        for path in [
            "WebKit/com.apple.WebKit.WebContent",
            "Caches/com.plausiblelabs.crashreporter.data",
            "Caches/com.crashlytics.data",
            "Application Support/com.bugsnag.Bugsnag"
        ] {
            let owned = userLibrary.appendingPathComponent(path).appendingPathComponent(bundleIdentifier)
            if isExpectedItem(owned, directory: true) { result.insert(owned.standardizedFileURL) }
        }
        let preferences = userLibrary.appendingPathComponent("SyncedPreferences/\(bundleIdentifier).plist")
        if isExpectedItem(preferences, directory: false) { result.insert(preferences.standardizedFileURL) }

        guard let appBundle, DeletionSafetyPolicy.isUnaliased(appBundle),
              Bundle(url: appBundle)?.bundleIdentifier == bundleIdentifier else { return result }

        func addReports(in directory: URL, extensions: Set<String>) {
            guard isExpectedItem(directory, directory: true) else { return }
            let reports: [URL]
            do {
                reports = try FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
                )
            } catch {
                reportReadError(error, at: directory)
                return
            }
            for report in reports where extensions.contains(report.pathExtension) && isExpectedItem(report, directory: false) {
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
