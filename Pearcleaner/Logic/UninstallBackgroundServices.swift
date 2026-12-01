import AppKit
import Darwin
import Security

enum UninstallBackgroundServices {
    private enum LaunchKind: String, CaseIterable {
        case agent = "LaunchAgents"
        case daemon = "LaunchDaemons"

        var domain: String { self == .daemon ? "system" : "gui/\(getuid())" }

        func description(embedded: Bool) -> String {
            switch (self, embedded) {
            case (.agent, true): String(localized: "Embedded Launch Agent")
            case (.daemon, true): String(localized: "Embedded Launch Daemon")
            case (.agent, false): String(localized: "Launch Agent")
            case (.daemon, false): String(localized: "Launch Daemon")
            }
        }
    }

    private enum State {
        case running, loaded, unknown

        func description(for kind: String) -> String {
            switch self {
            case .running: String(localized: "\(kind) · Running")
            case .loaded: String(localized: "\(kind) · Loaded")
            case .unknown: String(localized: "\(kind) · Status unknown")
            }
        }
    }

    static func relatedItems(
        appBundle: URL, userLibrary: URL, localLibrary: URL?, onReadError: (Error, String) -> Void
    ) -> [URL: String] {
        let app = appBundle.standardizedFileURL
        guard DeletionSafetyPolicy.isUnaliased(app) else { return [:] }

        let manager = FileManager.default
        var result: [URL: String] = [:]
        var runtimeDeadline: TimeInterval?

        func report(_ error: Error, at url: URL) {
            if !DeletionSafetyPolicy.isMissingFileError(error) { onReadError(error, url.path) }
        }

        func contents(of directory: URL) -> [URL] {
            guard DeletionSafetyPolicy.isUnaliased(directory) else { return [] }
            do {
                return try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                    .map(\.standardizedFileURL)
                    .sorted { $0.path < $1.path }
            } catch {
                report(error, at: directory)
                return []
            }
        }

        func readPlist(at url: URL) -> [String: Any]? {
            guard DeletionSafetyPolicy.isUnaliased(url) else { return nil }
            do {
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                let limit = 1024 * 1024
                guard let data = try file.read(upToCount: limit + 1), data.count <= limit else { return nil }
                return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
            } catch {
                report(error, at: url)
                return nil
            }
        }

        func executable(at path: String, inside bundle: URL? = nil) -> URL? {
            guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
            if let bundle, !path.hasPrefix(bundle.path + "/Contents/") { return nil }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard url.path == path else { return nil }
            do {
                let resolved = url.resolvingSymlinksInPath()
                if resolved.path != path {
                    // The filesystem can also canonicalize capitalization without following a symlink.
                    guard let bundle, resolved.path.hasPrefix(bundle.path + "/Contents/") else { return nil }
                    var component = url
                    while component.path != bundle.path {
                        guard try component.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { return nil }
                        component = component.deletingLastPathComponent()
                    }
                }
                guard try resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                      manager.isExecutableFile(atPath: resolved.path) else { return nil }
                return resolved
            } catch {
                report(error, at: url)
                return nil
            }
        }

        func launchState(_ kind: LaunchKind, label: String, plist: URL, program: URL,
                         embedded: (identifier: String, bundleProgram: String)? = nil) -> State {
            let now = ProcessInfo.processInfo.systemUptime
            let deadline = runtimeDeadline ?? now + 1
            runtimeDeadline = deadline
            let timeout = min(0.25, deadline - now)
            guard timeout > 0 else { return .unknown }
            return runtimeState(domain: kind.domain, label: label, plist: plist, program: program,
                                embedded: embedded, timeout: timeout)
        }

        let embeddedLibrary = app.appendingPathComponent("Contents/Library", isDirectory: true)
        let info = readPlist(at: app.appendingPathComponent("Contents/Info.plist"))
        let identifier = info?["CFBundleIdentifier"] as? String
        for kind in LaunchKind.allCases {
            let directory = embeddedLibrary.appendingPathComponent(kind.rawValue, isDirectory: true)
            for plist in contents(of: directory) where plist.pathExtension == "plist" {
                guard let values = readPlist(at: plist), let label = values["Label"] as? String, isPathComponent(label),
                      values["Program"] == nil, let relativePath = values["BundleProgram"] as? String,
                      relativePath.hasPrefix("Contents/"),
                      let program = executable(at: app.path + "/" + relativePath, inside: app) else { continue }
                let state = identifier.map {
                    launchState(kind, label: label, plist: plist, program: program, embedded: ($0, relativePath))
                } ?? .unknown
                result[plist.standardizedFileURL] = state.description(for: kind.description(embedded: true))
            }
        }

        let loginItems = embeddedLibrary.appendingPathComponent("LoginItems", isDirectory: true)
        for item in contents(of: loginItems) where item.pathExtension == "app" {
            guard let properties = readPlist(at: item.appendingPathComponent("Contents/Info.plist")),
                  properties["CFBundlePackageType"] as? String == "APPL",
                  let identifier = properties["CFBundleIdentifier"] as? String, isPathComponent(identifier),
                  let name = properties["CFBundleExecutable"] as? String, isPathComponent(name),
                  let program = executable(at: item.path + "/Contents/MacOS/" + name, inside: item) else { continue }
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains {
                $0.executableURL?.standardizedFileURL.path == program.path
            }
            let state: State = running ? .running : .unknown
            result[item.standardizedFileURL] = state.description(for: String(localized: "Embedded Login Item"))
        }

        var externalDirectories = [(userLibrary, LaunchKind.agent)]
        var privilegedHelpers: [String: URL] = [:]
        if let localLibrary {
            externalDirectories += LaunchKind.allCases.map { (localLibrary, $0) }
            if let declarations = info?["SMPrivilegedExecutables"] as? [String: String], !declarations.isEmpty {
                let helperDirectory = localLibrary.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
                let embeddedDirectory = embeddedLibrary.appendingPathComponent("LaunchServices", isDirectory: true)
                for (label, expression) in declarations where isPathComponent(label) {
                    guard let installed = executable(at: helperDirectory.path + "/" + label),
                          let embedded = executable(at: embeddedDirectory.path + "/" + label, inside: app),
                          matchesSignedHelper(installed, embedded: embedded, app: app, requirement: expression) else { continue }
                    privilegedHelpers[label] = installed
                    result[installed] = State.unknown.description(for: String(localized: "Legacy Privileged Helper"))
                }
            }
        }

        for (library, kind) in externalDirectories {
            let directory = library.appendingPathComponent(kind.rawValue, isDirectory: true)
            for plist in contents(of: directory) where plist.pathExtension == "plist" {
                guard let values = readPlist(at: plist), let label = values["Label"] as? String, isPathComponent(label),
                      values["BundleProgram"] == nil else { continue }
                let effectiveProgram: String?
                if let program = values["Program"] {
                    effectiveProgram = program as? String
                } else {
                    effectiveProgram = (values["ProgramArguments"] as? [String])?.first
                }
                guard let path = effectiveProgram else { continue }
                if kind == .daemon, let helper = privilegedHelpers[label], path == helper.path {
                    let state = launchState(kind, label: label, plist: plist, program: helper)
                    result[helper] = state.description(for: String(localized: "Legacy Privileged Helper"))
                    result[plist.standardizedFileURL] = state.description(for: String(localized: "Legacy Helper Launch Daemon"))
                } else if let program = executable(at: path, inside: app) {
                    let state = launchState(kind, label: label, plist: plist, program: program)
                    result[plist.standardizedFileURL] = state.description(for: kind.description(embedded: false))
                }
            }
        }
        return result
    }

    private static func isPathComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/")
            && value.utf8.count <= NAME_MAX && value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func matchesSignedHelper(_ installed: URL, embedded: URL, app: URL, requirement: String) -> Bool {
        func staticCode(at url: URL) -> SecStaticCode? {
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess else { return nil }
            return code
        }

        let allArchitectures = SecCSFlags(rawValue: kSecCSCheckAllArchitectures)
        let bundleFlags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSDoNotValidateResources)
        var declared: SecRequirement?
        var designated: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &declared) == errSecSuccess, let declared,
              let appCode = staticCode(at: app), SecStaticCodeCheckValidity(appCode, bundleFlags, nil) == errSecSuccess,
              let embeddedCode = staticCode(at: embedded),
              SecStaticCodeCheckValidity(embeddedCode, allArchitectures, declared) == errSecSuccess,
              SecCodeCopyDesignatedRequirement(embeddedCode, [], &designated) == errSecSuccess, let designated,
              let installedCode = staticCode(at: installed),
              SecStaticCodeCheckValidity(installedCode, allArchitectures, designated) == errSecSuccess else { return false }
        return SecStaticCodeCheckValidity(installedCode, allArchitectures, declared) == errSecSuccess
    }

    private static func runtimeState(domain: String, label: String, plist: URL, program: URL,
                                     embedded: (identifier: String, bundleProgram: String)?, timeout: TimeInterval) -> State {
        guard let output = try? NativeSystemTool.run("/bin/launchctl", ["print", "\(domain)/\(label)"], timeout: timeout) else {
            return .unknown
        }
        let lines = String(decoding: output, as: UTF8.self).split(separator: "\n")
        func field(_ key: String) -> String? {
            let prefix = "\t\(key) = "
            return lines.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        }

        guard let state = field("state") else { return .unknown }
        if let embedded {
            guard state == "running", field("managed_by") == "com.apple.xpc.ServiceManagement",
                  field("parent bundle identifier") == embedded.identifier,
                  field("program identifier")?.hasPrefix(embedded.bundleProgram + " (mode: ") == true,
                  let pid = field("pid").flatMap({ pid_t($0) }), pid > 0 else { return .unknown }
            var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0, String(cString: path) == program.path else { return .unknown }
        } else {
            guard field("path") == plist.path, field("program") == program.path else { return .unknown }
        }
        return state == "running" ? .running : .loaded
    }
}
