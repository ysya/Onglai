import Foundation
import Security

struct UninstallPreviewSnapshot {
    struct Review {
        let newPaths: Set<String>
        let changedPaths: Set<String>
    }

    enum Recheck {
        case ready(remaining: Set<URL>, alreadyMissing: Set<URL>)
        case needsReview(Review)
    }

    let verifiedPaths: Set<String>
    let optionalPaths: Set<String>

    init(verified: Set<URL>, optional: Set<URL> = []) {
        verifiedPaths = Set(verified.map { $0.standardizedFileURL.path })
        optionalPaths = Set(optional.map { $0.standardizedFileURL.path })
    }

    func selectionStillApproved(_ selected: Set<URL>, current: Self) -> Set<URL> {
        selected.filter { url in
            let path = url.standardizedFileURL.path
            return verifiedPaths.contains(path) && current.verifiedPaths.contains(path)
                && (!current.optionalPaths.contains(path) || optionalPaths.contains(path))
        }
    }

    func recheck(
        selected: Set<URL>, current: Self, appBundle: URL, status: (URL) -> FileSystemItemStatus = fileSystemItemStatus(at:)
    ) -> Recheck {
        let bundlePath = appBundle.standardizedFileURL.path
        var changedPaths = Set<String>()
        if verifiedPaths.contains(bundlePath),
           !current.verifiedPaths.contains(bundlePath) || status(appBundle) != .present {
            changedPaths.insert(bundlePath)
        }
        let approved = selectionStillApproved(selected, current: current)
        var remaining = Set<URL>()
        var alreadyMissing = Set<URL>()
        for url in selected {
            let path = url.standardizedFileURL.path
            guard verifiedPaths.contains(path) else {
                changedPaths.insert(path)
                continue
            }
            switch status(url) {
            case .missing:
                alreadyMissing.insert(url)
            case .present where approved.contains(url):
                remaining.insert(url)
            case .present, .unreadable:
                changedPaths.insert(path)
            }
        }

        // Leaving new app-owned data behind matters when removing the app itself.
        let newPaths: Set<String> = remaining.contains { $0.standardizedFileURL.path == bundlePath }
            ? current.verifiedPaths.subtracting(verifiedPaths).subtracting(current.optionalPaths).filter {
                status(URL(fileURLWithPath: $0)) != .missing
            }
            : []
        if !changedPaths.isEmpty || !newPaths.isEmpty {
            return .needsReview(Review(newPaths: newPaths, changedPaths: changedPaths))
        }
        return .ready(remaining: remaining, alreadyMissing: alreadyMissing)
    }
}

enum DeletionSafetyPolicy {
    static func isInTrash(_ url: URL) -> Bool {
        url.pathComponents.contains(".Trash") || url.pathComponents.contains(".Trashes")
    }

    static func isSystemApp(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path.lowercased()
        return path.hasPrefix("/system/") || path == "/applications/safari.app"
    }

    static func uninstallCandidates(
        _ candidates: [URL], appBundle: URL, ownedFiles: Set<URL> = [], relatedFiles: Set<URL> = []
    ) -> [URL] {
        let bundlePath = appBundle.standardizedFileURL.path
        let ownedPaths = Set(ownedFiles.map { $0.standardizedFileURL.path })
        let relatedPaths = Set(relatedFiles.map { $0.standardizedFileURL.path })
        let sorted = candidates.map(\.standardizedFileURL).sorted { $0.path < $1.path }
        var result: [URL] = []
        for url in sorted {
            let path = url.path
            guard !isInTrash(url), !bundlePath.hasPrefix(path + "/"),
                  path == bundlePath || !relatedPaths.contains(where: { $0 == path || $0.hasPrefix(path + "/") }),
                  ownedPaths.contains(path) || !ownedPaths.contains(where: { $0.hasPrefix(path + "/") }),
                  !result.contains(where: { path == $0.path || path.hasPrefix($0.path + "/") }) else {
                continue
            }
            result.append(url)
        }
        return result
    }

    /// Discovers conventional app-specific files independently of the name search.
    static func ownedLibraryFiles(
        bundleIdentifier: String,
        userLibrary: URL,
        localLibrary: URL?,
        appBundle: URL? = nil,
        darwinCacheDirectory: URL? = nil,
        onReadError: (Error, String) -> Void
    ) -> Set<URL> {
        let identifier = bundleIdentifier
        guard isValidPreferenceIdentifier(identifier) else { return [] }

        let manager = FileManager.default
        var result = Set<URL>()

        func reportReadError(_ error: Error, at url: URL) {
            if !isMissingFileError(error) { onReadError(error, url.path) }
        }

        func add(_ url: URL, directory: Bool) {
            do {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                let hasExpectedType = directory ? values.isDirectory == true : values.isRegularFile == true
                if hasExpectedType && isUnaliased(url) {
                    result.insert(url.standardizedFileURL)
                }
            } catch {
                reportReadError(error, at: url)
            }
        }

        func contents(of directory: URL) -> [URL] {
            guard isUnaliased(directory) else { return [] }
            do {
                return try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            } catch {
                reportReadError(error, at: directory)
                return []
            }
        }

        let libraries = [userLibrary, localLibrary].compactMap { $0 }
        for library in libraries {
            for directory in ["Application Support", "Caches", "Logs"] {
                add(library.appendingPathComponent("\(directory)/\(identifier)"), directory: true)
            }
            add(library.appendingPathComponent("Preferences/\(identifier).plist"), directory: false)
        }
        if let darwinCacheDirectory {
            add(darwinCacheDirectory.appendingPathComponent(identifier), directory: true)
            // Only the per-client WebKit caches belong to the app. The service caches are shared.
            for process in ["GPU", "Networking", "WebContent"] {
                add(darwinCacheDirectory.appendingPathComponent("com.apple.WebKit.\(process)+\(identifier)"), directory: true)
            }
        }
        for directory in ["Application Scripts", "HTTPStorages", "WebKit"] {
            add(userLibrary.appendingPathComponent("\(directory)/\(identifier)"), directory: true)
        }
        add(userLibrary.appendingPathComponent("Saved Application State/\(identifier).savedState"), directory: true)
        add(userLibrary.appendingPathComponent("Cookies/\(identifier).binarycookies"), directory: false)
        add(userLibrary.appendingPathComponent("HTTPStorages/\(identifier).binarycookies"), directory: false)

        var containerOwners: Set<String> = [identifier]
        var byHostOwners: Set<String> = [identifier]
        if let appBundle {
            if let bundle = Bundle(url: appBundle), bundle.bundleIdentifier == identifier {
                let sparkle = appBundle.appendingPathComponent("Contents/Frameworks/Sparkle.framework")
                if let domain = bundle.infoDictionary?["SUDefaultsDomain"] as? String,
                   domain.hasPrefix(identifier + "."), isValidPreferenceIdentifier(domain),
                   isUnaliased(sparkle), (try? sparkle.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                    add(userLibrary.appendingPathComponent("Preferences/\(domain).plist"), directory: false)
                }
                if hasEmbeddedShipIt(in: appBundle) {
                    add(userLibrary.appendingPathComponent("Caches/\(identifier).ShipIt"), directory: true)
                }

                for library in libraries {
                    let reports = library.appendingPathComponent("Logs/DiagnosticReports")
                    for report in contents(of: reports) where ["diag", "ips"].contains(report.pathExtension) && isUnaliased(report) {
                        do {
                            guard try report.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                                  try diagnosticReportBelongsToBundle(report, appBundle: appBundle) else { continue }
                            add(report, directory: false)
                        } catch {
                            reportReadError(error, at: report)
                        }
                    }
                }
            }

            let plugins = appBundle.appendingPathComponent("Contents/PlugIns")
            for plugin in contents(of: plugins) where plugin.pathExtension == "appex" {
                let info = plugin.appendingPathComponent("Contents/Info.plist")
                guard isUnaliased(info) else { continue }
                do {
                    let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil)
                    if let values = plist as? [String: Any],
                       let extensionID = values["CFBundleIdentifier"] as? String,
                       extensionID.hasPrefix(identifier + "."), extensionID.count > identifier.count + 1,
                       let extensionInfo = values["NSExtension"] as? [String: Any],
                       let point = extensionInfo["NSExtensionPointIdentifier"] as? String, !point.isEmpty {
                        containerOwners.insert(extensionID)
                    }
                } catch {
                    reportReadError(error, at: info)
                }
            }

            if let rule = publishedDataPaths[identifier],
               matchesPublisher(appBundle, identifier: identifier, team: rule.team) {
                let home = userLibrary.deletingLastPathComponent()
                for path in rule.directories {
                    add(home.appendingPathComponent(path), directory: true)
                }
                for path in rule.files {
                    add(home.appendingPathComponent(path), directory: false)
                }
                byHostOwners.formUnion(rule.byHostOwners)
            }
        }

        let byHost = userLibrary.appendingPathComponent("Preferences/ByHost")
        for file in contents(of: byHost) where file.pathExtension == "plist" {
            let name = file.deletingPathExtension().lastPathComponent
            guard let separator = name.lastIndex(of: ".") else { continue }
            let owner = name[..<separator]
            let host = name[name.index(after: separator)...]
            if byHostOwners.contains(String(owner)), UUID(uuidString: String(host)) != nil {
                add(file, directory: false)
            }
        }

        let containers = userLibrary.appendingPathComponent("Containers")
        for directory in contents(of: containers) {
            let name = directory.lastPathComponent
            let isUUID = UUID(uuidString: name) != nil
            guard containerOwners.contains(name) || isUUID, isUnaliased(directory) else { continue }
            let metadata = directory.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")
            guard isUnaliased(metadata) else { continue }
            do {
                let contents = try PropertyListSerialization.propertyList(from: Data(contentsOf: metadata), format: nil)
                if let owner = (contents as? [String: Any])?["MCMMetadataIdentifier"] as? String,
                   containerOwners.contains(owner), isUUID || name == owner {
                    add(directory, directory: true)
                }
            } catch {
                if containerOwners.contains(name) { reportReadError(error, at: metadata) }
            }
        }
        result.formUnion(UninstallSupportArtifacts.ownedPaths(
            bundleIdentifier: identifier, userLibrary: userLibrary, localLibrary: localLibrary,
            appBundle: appBundle, onReadError: onReadError
        ))
        return result
    }

    static func isValidPreferenceIdentifier(_ identifier: String) -> Bool {
        let labels = identifier.split(separator: ".", omittingEmptySubsequences: false)
        let validCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        return labels.count >= 2 && labels.allSatisfy { !$0.isEmpty && $0.allSatisfy(validCharacters.contains) }
    }

    private static func hasEmbeddedShipIt(in appBundle: URL) -> Bool {
        let framework = appBundle.appendingPathComponent("Contents/Frameworks/Squirrel.framework").standardizedFileURL
        guard isUnaliased(framework) else { return false }
        // Frameworks normally link Resources into a versioned directory inside the framework.
        let executable = framework.appendingPathComponent("Resources/ShipIt").resolvingSymlinksInPath()
        return executable.path.hasPrefix(framework.path + "/")
            && (try? executable.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            && FileManager.default.isExecutableFile(atPath: executable.path)
    }

    private static func diagnosticProcess(in file: FileHandle) throws -> (path: String, identifier: String)? {
        // A macOS .diag header records the executable's path and identifier before the event details.
        guard let prefix = try file.read(upToCount: 32 * 1024) else { return nil }
        let lines = String(decoding: prefix, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard lines.first?.hasPrefix("Date/Time:") == true,
              let eventIndex = lines.firstIndex(where: { $0.hasPrefix("Event:") }) else { return nil }
        let header = lines[..<eventIndex]
        let paths = header.filter { $0.hasPrefix("Path:") }
        let identifiers = header.filter { $0.hasPrefix("Identifier:") }
        guard paths.count == 1, identifiers.count == 1 else { return nil }
        let path = paths[0].dropFirst("Path:".count).trimmingCharacters(in: .whitespaces)
        let identifier = identifiers[0].dropFirst("Identifier:".count).trimmingCharacters(in: .whitespaces)
        return (path, identifier)
    }

    private static func crashReportProcess(in file: FileHandle) throws -> (path: String, identifier: String)? {
        // IPS crash reports contain a metadata line followed by the report's JSON object.
        let maximumSize = 4 * 1024 * 1024
        guard let data = try file.read(upToCount: maximumSize + 1), data.count <= maximumSize,
              let newline = data.prefix(16 * 1024).firstIndex(of: 0x0a),
              let metadata = (try? JSONSerialization.jsonObject(with: data[..<newline])) as? [String: Any],
              metadata["bug_type"] as? String == "309", let identifier = metadata["bundleID"] as? String,
              let body = (try? JSONSerialization.jsonObject(with: data[(newline + 1)...])) as? [String: Any],
              let bundleInfo = body["bundleInfo"] as? [String: Any],
              bundleInfo["CFBundleIdentifier"] as? String == identifier,
              let path = body["procPath"] as? String else { return nil }
        return (path, identifier)
    }

    static func diagnosticReportBelongsToBundle(_ report: URL, appBundle: URL) throws -> Bool {
        let file = try FileHandle(forReadingFrom: report)
        defer { try? file.close() }
        let process = try report.pathExtension == "ips" ? crashReportProcess(in: file) : diagnosticProcess(in: file)
        guard let (processPath, identifier) = process else { return false }
        return diagnosticProcessBelongsToBundle(path: processPath, identifier: identifier, appBundle: appBundle)
    }

    static func diagnosticProcessBelongsToBundle(path processPath: String, identifier: String, appBundle: URL) -> Bool {
        let appPath = appBundle.standardizedFileURL.path
        guard processPath.hasPrefix(appPath + "/Contents/"), !identifier.isEmpty else { return false }

        let executable = URL(fileURLWithPath: processPath).standardizedFileURL
        let macOS = executable.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let processBundle = contents.deletingLastPathComponent()
        guard executable.path == processPath, macOS.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents",
              processBundle.pathExtension == "app", isUnaliased(executable),
              (try? executable.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              FileManager.default.isExecutableFile(atPath: executable.path),
              let bundle = Bundle(url: processBundle), bundle.bundleIdentifier == identifier else { return false }
        return bundle.infoDictionary?["CFBundleExecutable"] as? String == executable.lastPathComponent
    }

    // Exact paths documented by publishers or cask manifests, scoped to the publisher's signed app.
    private static let publishedDataPaths: [String: (team: String, directories: [String], files: [String], byHostOwners: [String])] = [
        "com.microsoft.VSCode": (
            "UBF8T346G9", ["Library/Application Support/Code", ".vscode", "Library/Caches/com.microsoft.VSCode.ShipIt"],
            ["Library/Preferences/com.microsoft.VSCode.helper.plist"], ["com.microsoft.VSCode.ShipIt"]
        ),
        "com.microsoft.VSCodeInsiders": (
            "UBF8T346G9", ["Library/Application Support/Code - Insiders", ".vscode-insiders", "Library/Caches/com.microsoft.VSCodeInsiders.ShipIt"],
            ["Library/Preferences/com.microsoft.VSCodeInsiders.helper.plist"], ["com.microsoft.VSCodeInsiders.ShipIt"]
        ),
        "com.hnc.Discord": (
            "53Q6R32WPB", ["Library/Application Support/discord", "Library/Caches/com.hnc.Discord.ShipIt"],
            ["Library/Preferences/com.hnc.Discord.helper.plist"], []
        )
    ]

    struct ChromiumData {
        let profile: URL?
        let cache: URL?
        let cacheContainer: URL?
        let canPreselectCache: Bool
        let otherOwners: [String]
    }

    static func chromiumProductDirectory(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 512, !value.contains("\\"),
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count <= 2, components.allSatisfy({
            !$0.isEmpty && !$0.hasPrefix(".") && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }) else { return nil }
        return value
    }

    private static let publishedChromiumDirectories: [String: (team: String, profile: String, cache: String)] = [
        "com.google.Chrome": ("EQHXZ8M8AV", "Google/Chrome", "Google/Chrome"),
        "com.brave.Browser": ("KL8N8XSYF4", "BraveSoftware/Brave-Browser", "BraveSoftware/Brave-Browser"),
        // Crest stores its Chromium engine cache below its own product directory.
        "com.pauldavis.crest": ("3U2R97HLXF", "Crest", "Crest/Chromium")
    ]

    private static func chromiumDirectory(for bundle: Bundle) -> String? {
        chromiumProductDirectory(bundle.infoDictionary?["CrProductDirName"] as? String)
            ?? bundle.bundleIdentifier.flatMap { publishedChromiumDirectories[$0]?.profile }
    }

    static func chromiumData(
        appBundle: URL, userLibrary: URL, installedApps: [URL], onReadError: (Error, String) -> Void = { _, _ in }
    ) -> ChromiumData? {
        guard isUnaliased(appBundle), let app = Bundle(url: appBundle), let identifier = app.bundleIdentifier,
              let product = chromiumDirectory(for: app) else { return nil }
        let published = publishedChromiumDirectories[identifier]
        if let published {
            guard matchesPublisher(appBundle, identifier: identifier, team: published.team),
                  product == published.profile else { return nil }
        } else {
            let frameworks = appBundle.appendingPathComponent("Contents/Frameworks")
            let children = (try? FileManager.default.contentsOfDirectory(at: frameworks, includingPropertiesForKeys: nil)) ?? []
            // Chromium ships an embedded framework with its browser helper applications.
            guard children.contains(where: { framework in
                let root = framework.resolvingSymlinksInPath().standardizedFileURL
                let helpers = root.appendingPathComponent("Helpers").resolvingSymlinksInPath().standardizedFileURL
                return framework.lastPathComponent.hasSuffix(" Framework.framework") && isUnaliased(framework)
                    && helpers.path.hasPrefix(root.path + "/")
                    && (try? helpers.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            }) else { return nil }
        }

        func directory(in folder: String, product: String) -> URL? {
            let candidate = userLibrary.appendingPathComponent("\(folder)/\(product)").standardizedFileURL
            guard isUnaliased(candidate) else { return nil }
            do {
                let values = try candidate.resourceValues(forKeys: [.isDirectoryKey, .nameKey])
                return values.isDirectory == true && values.name == candidate.lastPathComponent ? candidate : nil
            } catch {
                if !isMissingFileError(error) { onReadError(error, candidate.path) }
                return nil
            }
        }
        let profile = directory(in: "Application Support", product: product)
        let cacheProduct = published?.cache ?? product
        let cache = directory(in: "Caches", product: cacheProduct)
        let cacheContainer = cacheProduct.hasPrefix(product + "/")
            ? directory(in: "Caches", product: product).flatMap {
                self.chromiumCacheContainer($0, verifiedCache: cache, onReadError: onReadError)
            }
            : nil
        guard profile != nil || cache != nil || cacheContainer != nil else { return nil }

        let appPath = appBundle.resolvingSymlinksInPath().path
        let normalizedProduct = product.lowercased()
        let otherOwners = Set(installedApps.compactMap { url -> String? in
            guard url.resolvingSymlinksInPath().path != appPath, !isInTrash(url), let bundle = Bundle(url: url),
                  let otherProduct = chromiumDirectory(for: bundle)?.lowercased(),
                  otherProduct == normalizedProduct || otherProduct.hasPrefix(normalizedProduct + "/")
                    || normalizedProduct.hasPrefix(otherProduct + "/") else { return nil }
            return url.deletingPathExtension().lastPathComponent
        }).sorted()
        let canPreselectCache = cache.map(hasChromiumCacheLayout) ?? (cacheContainer != nil)
        return ChromiumData(profile: profile, cache: cache, cacheContainer: cacheContainer,
                            canPreselectCache: canPreselectCache, otherOwners: otherOwners)
    }

    // A publisher-declared wrapper is removable only if every entry is already accounted for.
    static func chromiumCacheContainer(
        _ container: URL, verifiedCache: URL?, onReadError: (Error, String) -> Void = { _, _ in }
    ) -> URL? {
        guard isUnaliased(container) else { return nil }
        do {
            let children = try FileManager.default.contentsOfDirectory(at: container, includingPropertiesForKeys: nil)
            if children.isEmpty { return container }
            if let verifiedCache, children.count == 1, children[0].standardizedFileURL.path == verifiedCache.standardizedFileURL.path,
               isUnaliased(verifiedCache) {
                return container
            }
        } catch {
            if !isMissingFileError(error) { onReadError(error, container.path) }
        }
        return nil
    }

    private static func hasChromiumCacheLayout(_ directory: URL) -> Bool {
        let manager = FileManager.default
        let children = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        let sources = [directory] + children.filter { child in
            let name = child.lastPathComponent
            return ["Default", "System Profile", "Guest Profile"].contains(name) || name.hasPrefix("Profile ")
        }
        guard !sources.contains(where: { source in
            ["Local State", "Preferences", "History", "Bookmarks"].contains {
                manager.fileExists(atPath: source.appendingPathComponent($0).path)
            }
        }) else { return false }
        return sources.contains { source in
            ["Cache", "Code Cache", "GPUCache"].contains {
                let cache = source.appendingPathComponent($0)
                return isUnaliased(cache) && (try? cache.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            }
        }
    }

    private static func matchesPublisher(_ bundle: URL, identifier: String, team: String) -> Bool {
        let expression = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        var code: SecStaticCode?
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess,
              let code else { return false }

        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSDoNotValidateResources)
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    static func isUnaliased(_ url: URL) -> Bool {
        let url = url.standardizedFileURL
        return url.resolvingSymlinksInPath().path == url.path
    }

    static func isMissingFileError(_ error: Error) -> Bool {
        let error = error as NSError
        return (error.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code))
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
    }

    private static let sensitiveLibraryDirectories: Set<String> = [
        "application scripts",
        "application support",
        "caches",
        "containers",
        "group containers",
        "preferences",
        "saved application state"
    ]

    static func isProtected(
        _ url: URL,
        targetBundleIdentifier: String? = nil,
        entitlementIdentifiers: [String] = []
    ) -> Bool {
        guard let identifier = libraryIdentifier(for: url) else { return false }
        let normalizedIdentifier = identifier.lowercased()

        guard isSystemIdentifier(normalizedIdentifier) else { return false }

        let allowedIdentifiers = ([targetBundleIdentifier].compactMap { $0 } + entitlementIdentifiers)
            .map { $0.lowercased() }
            .filter { !$0.isEmpty && $0 != "-" }

        return !allowedIdentifiers.contains {
            normalizedIdentifier == $0 ||
            normalizedIdentifier.hasPrefix($0 + ".") ||
            normalizedIdentifier.hasPrefix($0 + "-")
        }
    }

    private static func libraryIdentifier(for url: URL) -> String? {
        let components = url.standardizedFileURL.pathComponents
        guard let libraryIndex = components.lastIndex(where: { $0.caseInsensitiveCompare("Library") == .orderedSame }),
              components.indices.contains(libraryIndex + 2) else {
            return nil
        }

        let directory = components[libraryIndex + 1].lowercased()
        guard sensitiveLibraryDirectories.contains(directory) else { return nil }

        let item = components[libraryIndex + 2]
        if directory == "preferences" {
            return URL(fileURLWithPath: item).deletingPathExtension().lastPathComponent
        }
        return item
    }

    private static func isSystemIdentifier(_ identifier: String) -> Bool {
        identifier == "com.apple" ||
        identifier.hasPrefix("com.apple.") ||
        identifier == "group.com.apple" ||
        identifier.hasPrefix("group.com.apple.") ||
        identifier == "group.is.workflow" ||
        identifier.hasPrefix("group.is.workflow.")
    }
}
