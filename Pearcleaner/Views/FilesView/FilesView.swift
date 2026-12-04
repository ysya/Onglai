//
//  FilesView.swift
//  Pearcleaner
//
//  Created by Alin Lupascu on 11/1/23.
//

import AlinFoundation
import Foundation
import SwiftUI

struct FilesView: View {
    private enum UninstallAttempt {
        case moved(TrashResult, alreadyMissing: Set<URL>)
        case couldNotQuit
        case needsReview(UninstallPreviewSnapshot.Review)
    }

    @EnvironmentObject var appState: AppState
    @EnvironmentObject var fsm: FolderSettingsManager
    @EnvironmentObject var locations: Locations
    @State private var showPop: Bool = false
    @State private var windowController = WindowManager()
    @AppStorage("settings.sentinel.enable") private var sentinel: Bool = false
    @AppStorage("settings.general.brew") private var brew: Bool = false
    //    @AppStorage("settings.general.selectedSort") var selectedSortAlpha: Bool = true
    @AppStorage("settings.general.selectedSort") var selectedSort: SortOptionList = .name
    @AppStorage("settings.interface.fileListViewMode") private var viewMode: FileListViewMode = .simple
    @AppStorage("settings.general.filesWarning") private var warning: Bool = false
    @AppStorage("settings.interface.animationEnabled") private var animationEnabled: Bool = true
    @AppStorage("settings.general.confirmAlert") private var confirmAlert: Bool = false
    @AppStorage("settings.interface.details") private var detailsEnabled: Bool = true
    @AppStorage("settings.general.oneshot") private var oneShotMode: Bool = false
    @AppStorage("settings.interface.scrollIndicators") private var scrollIndicators: Bool = false
    @AppStorage("settings.files.showSidebarOnLoad") private var showSidebarOnLoad: Bool = false
    @State private var showAlert = false
    @Environment(\.colorScheme) var colorScheme
    @State private var sortedFiles: [URL] = []
    @State private var infoSidebar: Bool = false
    @AppStorage("settings.general.searchSensitivity") private var globalSensitivityLevel: SearchSensitivityLevel = .strict
    @ObservedObject private var consoleManager = GlobalConsoleManager.shared
    @State private var permissionsSheetWindow: NSWindow?
    @State private var uninstallReview: UninstallPreviewSnapshot.Review?
    @ObservedObject private var permissionManager = PermissionManagerLocal.shared

    var body: some View {

        var totalSelectedSize: String {
            var total: Int64 = 0
            for url in appState.selectedItems {
                let size = appState.appInfo.fileSize[url] ?? 0
                total += size
            }
            return formatByte(size: total).human
        }

        let displaySizeTotal = formatByte(size: appState.appInfo.totalSize).human

        VStack(alignment: .center) {
            appFilesHeader

            if appState.isScanningApp {
                UtilityPageStatus(title: LocalizedStringKey(appState.appScanStage),
                                  detail: "\(appState.appScanFoundCount) items found",
                                  action: ("Cancel Scan", appState.cancelAppScan))
            } else if appState.appScanCanceled {
                UtilityPageStatus(title: "Scan canceled", systemImage: "stop.circle",
                                  action: ("Scan Again", refreshFiles))
            } else {
                if permissionManager.shouldShowPermissionWarning || !appState.appScanUnreadablePaths.isEmpty {
                    scanCoverageNotice
                }
                if let uninstallReview {
                    uninstallReviewNotice(uninstallReview)
                }

                ZStack {

                    FileListView(
                        sortedFiles: $sortedFiles,
                        infoSidebar: $infoSidebar,
                        selectedSort: $selectedSort,
                        viewMode: $viewMode,
                        locations: locations,
                        windowController: windowController,
                        handleUninstallAction: handleUninstallAction,
                        displaySizeTotal: displaySizeTotal,
                        totalSelectedSize: totalSelectedSize,
                        updateSortedFiles: updateSortedFiles,
                        removeSingleZombieAssociation: removeSingleZombieAssociation,
                        removePath: removePath
                    )

                    SidebarView(infoSidebar: $infoSidebar, displaySizeTotal: displaySizeTotal)
                        .padding([.trailing, .bottom], 20)

                }
                .animation(
                    animationEnabled ? .spring(response: 0.35, dampingFraction: 0.8) : .none,
                    value: infoSidebar)

            }

        }
        .onChange(of: appState.isScanningApp) { isScanning in
            if isScanning { uninstallReview = nil }
        }
        .sheet(
            isPresented: $showAlert,
            content: {
                VStack(spacing: 10) {
                    Text("Important")
                        .font(.headline)
                    Divider()
                    Spacer()
                    Text(
                        "Always confirm the files marked for removal. In rare cases, unrelated files may be found when app names are too similar."
                    )
                    .font(.subheadline)
                    Spacer()
                    Button("Close") {
                        warning = true
                        showAlert = false
                    }
                    .buttonStyle(
                        SimpleButtonStyle(
                            icon: "x.circle.fill", label: String(localized: "Close"),
                            help: String(localized: "Dismiss")))  //                Spacer()
                }
                .padding(15)
                .frame(width: 400, height: 250)
                .background(GlassEffect(material: .hudWindow, blendingMode: .behindWindow))
            }
        )
        .onAppear {
            if !warning {
                showAlert = true
            }
            if showSidebarOnLoad {
                infoSidebar = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("FileSearchViewShouldRefresh"))) { _ in
            // Refresh current app's files
            if !appState.appInfo.bundleIdentifier.isEmpty {
                let currentAppInfo = appState.appInfo
                showAppInFiles(appInfo: currentAppInfo, appState: appState, locations: locations)
            }
        }
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar {

            ToolbarItem { Spacer() }

            TahoeToolbarItem(isGroup: true) {
                Group {
                Button {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                        consoleManager.showConsole.toggle()
                    }
                } label: {
                    Label("Console", systemImage: consoleManager.showConsole ? "terminal.fill" : "terminal")
                }
                .help("Toggle console output")

                Button {
                    showPermissionsSheet()
                } label: {
                    Label("Permissions", systemImage: "lock.shield")
                }
                .help("View TCC permissions for this app")

                Button {
                    viewMode = viewMode == .simple ? .categorized : .simple
                } label: {
                    Label("View", systemImage: viewMode == .simple ? "list.bullet" : "checklist")
                }
                .help(viewMode == .simple ? "Switch to categorized view" : "Switch to simple view")

                Button {
                    // Cycle through sort options
                    let allOptions = SortOptionList.allCases
                    if let currentIndex = allOptions.firstIndex(of: selectedSort) {
                        let nextIndex = (currentIndex + 1) % allOptions.count
                        selectedSort = allOptions[nextIndex]
                        updateSortedFiles()
                    }
                } label: {
                    Label(selectedSort.title, systemImage: selectedSort.systemImage)
                }
                .help("Sort by \(selectedSort.title). Click to cycle through options")


                Button {
                    GlobalConsoleManager.shared.appendOutput("Refreshing files for \(appState.appInfo.appName)...\n", source: CurrentPage.applications.title)
                    let currentAppInfo = appState.appInfo
                    updateOnMain {
                        appState.selectedItems = []
                    }
                    withAnimation(Animation.easeInOut(duration: animationEnabled ? 0.35 : 0)) {
                        showAppInFiles(
                            appInfo: currentAppInfo, appState: appState,
                            locations: locations)
                    }
                } label: {
                    Label("Refresh", systemImage: "arrow.counterclockwise")
                }

                Button {
                    if GlobalConsoleManager.shared.showConsole {
                        GlobalConsoleManager.shared.showConsole.toggle()
                    }
                    infoSidebar.toggle()
                } label: {
                    Label("Info", systemImage: "sidebar.trailing")
                }
                .help("See app details")

                Button {
                    appState.cancelAppScan()
                    appState.appInfo = .empty
                    appState.selectedItems = []
                    appState.currentView = .empty
                } label: {
                    Label("Close App Details", systemImage: "xmark")
                }
                .help("Close App Details")
                }
                .disabled(appState.isDeletingFiles)
            }


        }

    }

    private func refreshFiles() {
        showAppInFiles(appInfo: appState.appInfo, appState: appState, locations: locations)
    }

    @ViewBuilder
    private var appFilesHeader: some View {
        let app = appState.appInfo
        if !app.appName.isEmpty {
            HStack(spacing: 12) {
                if let icon = app.appIcon {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 36, height: 36)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: app.appName)
                        .font(.title3.weight(.semibold))
                    Text(verbatim: app.uninstallBundleURL.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(app.uninstallBundleURL.path)
                }
                Spacer(minLength: 0)
                if !app.appVersion.isEmpty {
                    Text(verbatim: app.appVersion)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
    }

    private var scanCoverageNotice: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Scan may be incomplete", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            Text(permissionManager.shouldShowPermissionWarning
                 ? "Some locations could not be read. Grant Full Disk Access, then scan again."
                 : "Some locations could not be read during this scan.")
                .font(.callout)
            HStack {
                if permissionManager.shouldShowPermissionWarning {
                    Button("Open Full Disk Access") { permissionManager.openFullDiskAccessSettings() }
                }
                Button("Scan Again") { refreshFiles() }
            }
            if !appState.appScanUnreadablePaths.isEmpty {
                DisclosureGroup("\(appState.appScanUnreadablePaths.count) unreadable locations") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(appState.appScanUnreadablePaths, id: \.self) { path in
                                Text(path).font(.caption).textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 100)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
        .padding(.horizontal, 20)
        .disabled(appState.isDeletingFiles)
    }

    private func uninstallReviewNotice(_ review: UninstallPreviewSnapshot.Review) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Review changes before moving to Trash", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            if !review.newPaths.isEmpty {
                reviewPaths(review.newPaths, label: "\(review.newPaths.count) new app files were left unchecked")
            }
            if !review.changedPaths.isEmpty {
                reviewPaths(review.changedPaths, label: "\(review.changedPaths.count) items could no longer be verified and were unchecked")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
        .padding(.horizontal, 20)
    }

    private func reviewPaths(_ paths: Set<String>, label: LocalizedStringKey) -> some View {
        DisclosureGroup(label) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(paths.sorted(), id: \.self) { path in
                        Text(path).font(.caption).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 100)
        }
        .font(.callout)
    }

    // Apply only confirmed moves, keeping failures selected for a retry.
    private func handleUninstallAction(hasHiddenSelection: Bool) {
        let selectedItems = appState.selectedItems.intersection(appState.verifiedUninstallItems)
        guard !appState.isDeletingFiles, !appState.isScanningApp, !selectedItems.isEmpty else { return }
        let app = appState.appInfo
        let reviewed = UninstallPreviewSnapshot(verified: appState.verifiedUninstallItems,
                                                optional: Set(appState.optionalUninstallItems.keys))
        let includesOptionalData = selectedItems.contains { reviewed.optionalPaths.contains($0.standardizedFileURL.path) }
        let bundle = app.uninstallBundleURL.standardizedFileURL
        let hasExternalComponents = appState.relatedUninstallItems.keys.contains { !$0.path.hasPrefix(bundle.path + "/") }
        let hasRetainedFiles = app.fileSize.keys.contains { !appState.verifiedUninstallItems.contains($0) }
        var message = hasHiddenSelection
            ? String(localized: "Move \(selectedItems.count) selected items to Trash? This includes selected items hidden by the search filter.")
            : String(localized: "Move \(selectedItems.count) selected items to Trash?")
        if hasRetainedFiles {
            message += "\n\n" + String(localized: "Shared files and files with unverified ownership are kept.")
        }
        if includesOptionalData {
            message += "\n\n" + String(localized: "Selected app data may contain browser history, bookmarks, or other personal content.")
        }
        if hasExternalComponents {
            message += "\n\n" + String(localized: "Review external items under Related Components for any additional cleanup.")
        }
        showCustomAlert(
            enabled: confirmAlert || hasHiddenSelection || hasRetainedFiles || includesOptionalData || hasExternalComponents
                || !appState.appScanUnreadablePaths.isEmpty,
            title: String(localized: "Move Selected Files to Trash"),
            message: message,
            okText: "Move to Trash",
            style: .warning,
            onOk: {
                appState.uninstallPhase = .quitting
                appState.deletionResult = nil
                uninstallReview = nil
                Task {
                    sendStopNotificationFW()
                    defer {
                        sendStartNotificationFW()
                        appState.uninstallPhase = nil
                    }
                    let finder = AppPathFinder(appInfo: app, locations: locations)
                    let attempt = await Task.detached(priority: .userInitiated) { () -> UninstallAttempt in
                        guard quitAppForUninstall(app) else { return .couldNotQuit }
                        await MainActor.run { appState.uninstallPhase = .checking }
                        let verified = finder.findPathsCLI(includeOptional: true)
                        let current = UninstallPreviewSnapshot(verified: verified, optional: Set(finder.optionalUninstallItems.keys))
                        switch reviewed.recheck(selected: selectedItems, current: current, appBundle: bundle) {
                        case .needsReview(let review):
                            return .needsReview(review)
                        case .ready(let remaining, let alreadyMissing):
                            guard !remaining.isEmpty else { return .moved(TrashResult(moved: [], failed: []), alreadyMissing: alreadyMissing) }
                            await MainActor.run { appState.uninstallPhase = .moving }
                            let result = FileManagerUndo.shared.deleteFilesWithResult(at: Array(remaining), bundleName: app.appName,
                                                                                      appBundleToMoveLast: bundle)
                            return .moved(result, alreadyMissing: alreadyMissing)
                        }
                    }.value
                    let result: TrashResult
                    let alreadyMissing: Set<URL>
                    switch attempt {
                    case .moved(let trashResult, let missing):
                        result = trashResult
                        alreadyMissing = missing
                    case .couldNotQuit:
                        showCustomAlert(
                            title: String(localized: "Could Not Uninstall"),
                            message: String(localized: "Check that the selected application is still at the same path and has quit, then try again."),
                            style: .warning
                        )
                        return
                    case .needsReview(let review):
                        appState.uninstallPhase = nil
                        showAppInFiles(appInfo: app, appState: appState, locations: locations) {
                            let refreshed = UninstallPreviewSnapshot(verified: appState.verifiedUninstallItems,
                                                                     optional: Set(appState.optionalUninstallItems.keys))
                            let approved = reviewed.selectionStillApproved(selectedItems, current: refreshed)
                            let approvedPaths = Set(approved.map { $0.standardizedFileURL.path }).subtracting(review.changedPaths)
                            appState.selectedItems = appState.verifiedUninstallItems.filter {
                                approvedPaths.contains($0.standardizedFileURL.path)
                            }
                            uninstallReview = review
                        }
                        return
                    }
                    let appWasRemoved = appState.applyTrashResult(result, alreadyMissing: alreadyMissing)
                    updateSortedFiles()
                    GlobalConsoleManager.shared.appendOutput(
                        "Moved \(result.moved.count) item(s) to Trash; \(result.failed.count) failed; \(alreadyMissing.count) already absent.\n",
                        source: CurrentPage.applications.title
                    )
                    guard result.failed.isEmpty else { return }
                    let appIsGone = appWasRemoved || !fileSystemItemMayExist(at: app.uninstallBundleURL)
                    processNextExternalApp(appWasRemoved: appIsGone)
                }
            })
    }

    // Helper function to process the next external app
    private func processNextExternalApp(appWasRemoved: Bool) {
        // Store the current app path before any removal
        let currentAppPath = appState.appInfo.path

        let appBundle = appState.appInfo.uninstallBundleURL
        if brew, appWasRemoved, let caskName = appState.appInfo.cask,
           !fileSystemItemMayExist(at: appBundle),
           HomebrewUninstaller.shared.hasSimpleReceipt(for: caskName, appBundle: appBundle) {
            // Set flag to show progress indicator
            updateOnMain {
                appState.isBrewCleanupInProgress = true
            }

            // Run Homebrew cleanup and WAIT for it to complete
            Task {
                do {
                    try await HomebrewUninstaller.shared.uninstallPackage(
                        name: caskName,
                        cask: true,
                        zap: false
                    )
                } catch {
                    printOS("Homebrew cleanup failed for \(caskName): \(error.localizedDescription)")
                }

                // Remove the CURRENT app from the queue (not necessarily the first)
                await MainActor.run {
                    if let index = appState.externalPaths.firstIndex(of: currentAppPath) {
                        appState.externalPaths.remove(at: index)
                    }
                }

                // Process remaining apps (transitions UI state)
                await processRemainingApps(appWasRemoved: appWasRemoved)

                // Clear progress flag AFTER UI has transitioned
                await MainActor.run {
                    appState.isBrewCleanupInProgress = false
                }
            }
            return
        }
        if brew, appWasRemoved, let caskName = appState.appInfo.cask {
            GlobalConsoleManager.shared.appendOutput(
                "Homebrew record kept for \(caskName). The receipt could not verify a single app uninstall.\n",
                source: CurrentPage.applications.title
            )
        }

        // Remove the CURRENT app from the queue (not necessarily the first)
        if let index = appState.externalPaths.firstIndex(of: currentAppPath) {
            appState.externalPaths.remove(at: index)
        }

        // Continue processing remaining apps
        Task {
            await processRemainingApps(appWasRemoved: appWasRemoved)
        }
    }

    // Helper function to process remaining apps after current app is done
    private func processRemainingApps(appWasRemoved: Bool) async {
        // Check if there are more paths to process
        if !appState.externalPaths.isEmpty {
            // Get the next path
            if let nextPath = appState.externalPaths.first {
                // Load the next app's info
                if let nextApp = AppInfoFetcher.getAppInfo(atPath: nextPath) {
                    updateOnMain {
                        appState.appInfo = nextApp
                    }
                    showAppInFiles(appInfo: nextApp, appState: appState, locations: locations)
                }
            }
        } else {
            // All external apps processed
            if appWasRemoved {
                updateOnMain {
                    appState.appInfo = .empty
                    withAnimation(Animation.easeInOut(duration: animationEnabled ? 0.35 : 0)) {
                        appState.currentView = .empty
                    }
                }
            }

            // Handle oneshot mode termination (only when launched externally for a single app)
            if oneShotMode && appState.externalMode && !appState.multiMode {
                updateOnMain {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    // Function to remove a path from externalPaths and update appInfo if necessary
    private func removePath(_ path: URL) {
        if let index = appState.externalPaths.firstIndex(of: path) {
            appState.externalPaths.remove(at: index)
            // Check if the removed path matches the current appInfo
            if appState.appInfo.path == path {
                // If there are more items in externalPaths, set appInfo to the next app
                if let nextPath = appState.externalPaths.first {
                    let nextApp = AppInfoFetcher.getAppInfo(atPath: nextPath)!
                    updateOnMain {
                        appState.appInfo = nextApp
                    }
                    showAppInFiles(appInfo: nextApp, appState: appState, locations: locations)
                } else {
                    // If no more items are left, set appInfo to .empty and change page to default view
                    updateOnMain {
                        appState.appInfo = .empty
                        withAnimation(Animation.easeInOut(duration: animationEnabled ? 0.35 : 0)) {
                            appState.currentView = .empty
                        }
                    }
                }
            }
        }
    }

    private func updateSortedFiles() {
        let sortedFilesSize = appState.appInfo.fileSize.keys.sorted(by: {
            appState.appInfo.fileSize[$0, default: 0] > appState.appInfo.fileSize[$1, default: 0]
        })

        let sortedFilesAlpha = appState.appInfo.fileSize.keys.sorted { firstURL, secondURL in
            let isFirstPathApp = firstURL.pathExtension == "app"
            let isSecondPathApp = secondURL.pathExtension == "app"
            if isFirstPathApp, !isSecondPathApp {
                return true
            } else if !isFirstPathApp, isSecondPathApp {
                return false
            } else {
                //                return firstURL.lastPathComponent.pearFormat() < secondURL.lastPathComponent.pearFormat()
                return showLocalized(url: firstURL).localizedCaseInsensitiveCompare(
                    showLocalized(url: secondURL)) == .orderedAscending
            }
        }

        let sortedFilesByPath = appState.appInfo.fileSize.keys.sorted { firstURL, secondURL in
            let isFirstPathApp = firstURL.pathExtension == "app"
            let isSecondPathApp = secondURL.pathExtension == "app"
            if isFirstPathApp, !isSecondPathApp {
                return true
            } else if !isFirstPathApp, isSecondPathApp {
                return false
            } else {
                return firstURL.path.localizedCaseInsensitiveCompare(secondURL.path)
                    == .orderedAscending
            }
        }

        switch selectedSort {
        case .size:
            sortedFiles = sortedFilesSize
        case .name:
            sortedFiles = sortedFilesAlpha
        case .path:
            sortedFiles = sortedFilesByPath
        }
        //        sortedFiles = selectedSortAlpha ? sortedFilesAlpha : sortedFilesSize
    }

    private func removeZombieAssociations() {
        updateOnMain {
            let associatedFiles = ZombieFileStorage.shared.getAssociatedFiles(
                for: appState.appInfo.path)

            // Remove associated files from appInfo storage
            appState.appInfo.fileSize = appState.appInfo.fileSize.filter {
                !associatedFiles.contains($0.key)
            }
            appState.appInfo.fileIcon = appState.appInfo.fileIcon.filter {
                !associatedFiles.contains($0.key)
            }

            // Remove from sorted list
            sortedFiles.removeAll { associatedFiles.contains($0) }

            // Remove from selected items
            appState.selectedItems = appState.selectedItems.filter { !associatedFiles.contains($0) }

            // Clear stored associations
            ZombieFileStorage.shared.clearAssociations(for: appState.appInfo.path)
            updateSortedFiles()
        }
    }

    private func removeSingleZombieAssociation(_ path: URL) {
        updateOnMain {
            var associatedFiles = ZombieFileStorage.shared.getAssociatedFiles(
                for: appState.appInfo.path)

            // Remove only the specified path
            associatedFiles.removeAll { $0 == path }

            // Update app info storage
            appState.appInfo.fileSize.removeValue(forKey: path)
            appState.appInfo.fileIcon.removeValue(forKey: path)

            // Update sorted list
            sortedFiles.removeAll { $0 == path }

            // Update selected items
            appState.selectedItems.remove(path)

            // Update stored associations
            if associatedFiles.isEmpty {
                ZombieFileStorage.shared.clearAssociations(for: appState.appInfo.path)
            } else {
                ZombieFileStorage.shared.associatedFiles[appState.appInfo.path] = associatedFiles
            }

            // Remove from exclusion list
            fsm.removePathZ(path.path)

            // Final update
            updateSortedFiles()
        }
    }

    // MARK: - Show Permissions Sheet

    private func showPermissionsSheet() {
        guard let parentWindow = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }) else {
            return
        }

        let contentView = TCCPermissionViewer(
            bundleIdentifier: appState.appInfo.bundleIdentifier,
            appName: appState.appInfo.appName,
            onClose: {
                if let sheetWindow = self.permissionsSheetWindow {
                    parentWindow.endSheet(sheetWindow)
                }
                self.permissionsSheetWindow = nil
            }
        )

        let hostingController = NSHostingController(rootView: contentView)

        let sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        sheetWindow.title = "TCC Permissions"
        sheetWindow.contentViewController = hostingController
        sheetWindow.isReleasedWhenClosed = false

        parentWindow.beginSheet(sheetWindow)
        self.permissionsSheetWindow = sheetWindow
    }

}

// Define the DeleteType enum
enum DeleteType {
    case fullDelete
    case semiDelete
}

struct FileDetailsItem: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.colorScheme) var colorScheme
    @State private var isHovered = false
    @AppStorage("settings.interface.animationEnabled") private var animationEnabled: Bool = true
    let path: URL
    let removeAssociation: (URL) -> Void
    @Binding var isSelected: Bool

    var body: some View {

        let size = appState.appInfo.fileSize[path] ?? 0
        let fileIcon = appState.appInfo.fileIcon[path]
        let iconImage = fileIcon.flatMap { $0.map(Image.init(nsImage:)) }
        let displaySize = formatByte(size: size).human
        let isVerified = appState.verifiedUninstallItems.contains(path)

        HStack(alignment: .center, spacing: 15) {
            Button(action: {
                isSelected.toggle()
            }) {
                EmptyView()
            }
            .buttonStyle(CircleCheckboxButtonStyle(isSelected: isSelected))
            .disabled(!isVerified)
            .help(isVerified ? "" : String(localized: "Kept because exclusive ownership could not be verified."))

            if let appIcon = iconImage {
                appIcon
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 30, height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center) {
                    Text(showLocalized(url: path))
                        .foregroundStyle(ThemeColors.shared(for: colorScheme).primaryText)
                        .font(.title3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(path.lastPathComponent)
                        .overlay {
                            if isHovered {
                                VStack {
                                    Spacer()
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(
                                            ThemeColors.shared(for: colorScheme).primaryText
                                                .opacity(0.5)
                                        )
                                        .frame(height: 1.5)
                                        .offset(y: 3)
                                }
                            }
                        }

                    if isNested(path: path) {
                        InfoButton(
                            text: String(
                                localized:
                                    "Application file is nested within subdirectories. To prevent deleting incorrect folders, Onglai will leave these alone. You may manually delete the remaining folders if required."
                            ))
                    }

                    if let imageView = folderImages(for: path.path) {
                        imageView
                    }

                    if ZombieFileStorage.shared.isPathAssociated(path) {
                        Image(systemName: "link")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 13)
                            .foregroundStyle(
                                ThemeColors.shared(for: colorScheme).primaryText.opacity(0.5))
                    }

                }

                path.path.pathWithArrows(
                    separatorColor: ThemeColors.shared(for: colorScheme).primaryText
                )
                .font(.footnote)
                .foregroundStyle(ThemeColors.shared(for: colorScheme).secondaryText)
                .help(path.path)

                if let reason = appState.optionalUninstallItems[path] {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

            }
            .onTapGesture {
                NSWorkspace.shared.selectFile(
                    path.path, inFileViewerRootedAtPath: path.deletingLastPathComponent().path)
            }
            .onHover { hovering in
                withAnimation(Animation.easeInOut(duration: animationEnabled ? 0.35 : 0)) {
                    self.isHovered = hovering
                }
            }

            Spacer()

            Text(verbatim: "\(displaySize)")
                .foregroundStyle(ThemeColors.shared(for: colorScheme).primaryText)

        }
        .padding(.vertical, 8)
        .contextMenu {
            if path.pathExtension == "app" {
                Button("Open \(path.deletingPathExtension().lastPathComponent)") {
                    NSWorkspace.shared.open(path)
                }
                Divider()
            }
            Button("Copy Path") {
                copyToClipboard(text: path.path)
            }
            Button("View in Finder") {
                NSWorkspace.shared.selectFile(
                    path.path, inFileViewerRootedAtPath: path.deletingLastPathComponent().path)
            }
            if ZombieFileStorage.shared.isPathAssociated(path) {
                Button("Unlink File") {
                    removeAssociation(path)
                }
            }
        }

    }
}
