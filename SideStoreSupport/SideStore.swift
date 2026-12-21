//
//  SideStore.swift
//  SideStoreSupport
//
//  Created by s s on 2025/7/20.
//

import Foundation
import AppIntents
import UIKit
import UserNotifications

private func refreshLog(_ message: String) {
    NSLog("[LCRefresh] pid=%d isSideStore=%@ isLiveProcess=%@ %@",
          ProcessInfo.processInfo.processIdentifier,
          UserDefaults.isSideStore() ? "true" : "false",
          UserDefaults.isLiveProcess() ? "true" : "false",
          message)
}

private func refreshError(_ message: String) -> NSError {
    NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

/// Keeps the host process runnable for the duration of a refresh.
///
/// The intent's `perform()` executes in LiveContainer's main process, which a
/// classic guest may occupy and which iOS may suspend while it sits in the
/// app switcher. A background task assertion is the API-appropriate way to
/// ask iOS for completion time in that process. It is not taken in an app
/// extension process (LiveProcess/widget), where `UIApplication.shared`
/// background tasks are unavailable.
private final class RefreshBackgroundAssertion {
    private let lock = NSLock()
    private var taskID: UIBackgroundTaskIdentifier = .invalid

    func begin() {
        guard !UserDefaults.isLiveProcess(),
              Bundle.main.bundleURL.pathExtension != "appex" else {
            refreshLog("background assertion skipped (extension process)")
            return
        }
        let newID = UIApplication.shared.beginBackgroundTask(withName: "LiveContainerSideStoreRefresh") { [weak self] in
            refreshLog("background assertion expired")
            self?.end()
        }
        lock.lock()
        taskID = newID
        lock.unlock()
        refreshLog("background assertion began id=\(newID.rawValue)")
    }

    func end() {
        lock.lock()
        let id = taskID
        taskID = .invalid
        lock.unlock()
        if id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
            refreshLog("background assertion ended id=\(id.rawValue)")
        }
    }
}

@available(iOS 17.0, *)
func performIntentRefresh(identifier: String, mangledTypeName: String, intentProgress: Progress) async throws {
    intentProgress.totalUnitCount = 100
    refreshLog("performIntentRefresh identifier=\(identifier)")
    let assertion = RefreshBackgroundAssertion()
    assertion.begin()
    defer { assertion.end() }
    do {
        if UserDefaults.isSideStore() {
            refreshLog("warm path: refreshing in-process")
            try await SideStoreIntentCaller.shared.callRefreshIntent(mangledTypeName: mangledTypeName)
        } else {
            refreshLog("cold path: refreshing via LiveProcess")
            try await RefreshHandler.shared.startRefresh(identifier: identifier, mangledName: mangledTypeName, progress: intentProgress)
        }
        refreshLog("performIntentRefresh succeeded identifier=\(identifier)")
    } catch {
        refreshLog("performIntentRefresh failed identifier=\(identifier) error=\(error.localizedDescription)")
        throw error
    }
}

@available(iOS 17.0, *)
public struct RefreshAllAppsWidgetIntent: AppIntent, ProgressReportingIntent
{
    public static var title: LocalizedStringResource { "Refresh Apps via Widget" }
    public static var isDiscoverable: Bool { false } // Don't show in Shortcuts or Spotlight.
    
    public init() {}
    
    public func perform() async throws -> some IntentResult
    {
        try await performIntentRefresh(identifier: "RefreshAllAppsWidgetIntent", mangledTypeName: "9SideStore26RefreshAllAppsWidgetIntentV", intentProgress: progress)
        return .result()
    }
}

@available(iOS 17.0, *)
public struct RefreshAllAppsIntent: AppIntent, CustomIntentMigratedAppIntent, PredictableIntent, ProgressReportingIntent, ForegroundContinuableIntent
{
    public static let intentClassName = "RefreshAllIntent"
    
    public static var title: LocalizedStringResource = "Refresh All Apps"
    public static var description = IntentDescription("Refreshes your sideloaded apps to prevent them from expiring.")
    
    public init() {}
    
    public static var parameterSummary: some ParameterSummary {
        Summary("Refresh All Apps")
    }
    
    public static var predictionConfiguration: some IntentPredictionConfiguration {
        IntentPrediction {
            DisplayRepresentation(
                title: "Refresh All Apps",
                subtitle: ""
            )
        }
    }
    
    public func perform() async throws -> some IntentResult & ProvidesDialog
    {
        try await performIntentRefresh(identifier: "RefreshAllIntent", mangledTypeName: "9SideStore20RefreshAllAppsIntentV", intentProgress: progress)
        return .result(dialog: "All apps have been refreshed.")
    }
    
}


/// Cold-start refresh coordinator.
///
/// State is mutated from the intent task, NSXPCConnection callbacks, the
/// NSExtension interruption block, and timeout work items. Every field below
/// is guarded by `stateLock`; continuations are removed under the lock and
/// resumed outside it, so each continuation resumes exactly once. Callback
/// results that arrive before the corresponding continuation is registered
/// (possible when LiveProcess launches or finishes very quickly) are stored
/// as pending results and consumed at registration instead of being lost.
class RefreshHandler: NSObject, RefreshServer {
    private static let launchTimeout: TimeInterval = 300
    private static let refreshTimeout: TimeInterval = 600

    private let stateLock = NSLock()
    private var refreshContinuation: UnsafeContinuation<(), any Error>? = nil
    private var launchContinuation: UnsafeContinuation<(), any Error>? = nil
    private var pendingRefreshResult: Result<(), any Error>? = nil
    private var pendingLaunchResult: Result<(), any Error>? = nil
    private var refreshActive = false
    private var launchActive = false
    private var progress: Progress? = nil
    private var listener: NSXPCListener? = nil
    private var sideStorePid: Int32 = 0
    private var client: RefreshClient? = nil
    private var clientConnection: NSXPCConnection? = nil
    private var ext: NSExtension? = nil

    static var shared = RefreshHandler()

    private func withStateLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    // MARK: - Continuation plumbing

    /// Resume the launch continuation from a callback, or store the result
    /// if `waitForLaunch` has not registered its continuation yet.
    private func completeLaunch(with result: Result<(), any Error>) {
        let continuation: UnsafeContinuation<(), any Error>? = withStateLock {
            if let existing = launchContinuation {
                launchContinuation = nil
                return existing
            }
            if launchActive && pendingLaunchResult == nil {
                pendingLaunchResult = result
            } else {
                refreshLog("ignoring stray launch completion")
            }
            return nil
        }
        continuation?.resume(with: result)
    }

    /// Resume the refresh continuation from a callback, or store the result
    /// if `waitForFinish` has not registered its continuation yet.
    private func completeRefresh(with result: Result<(), any Error>) {
        let continuation: UnsafeContinuation<(), any Error>? = withStateLock {
            if let existing = refreshContinuation {
                refreshContinuation = nil
                return existing
            }
            if refreshActive && pendingRefreshResult == nil {
                pendingRefreshResult = result
            } else {
                refreshLog("ignoring stray refresh completion")
            }
            return nil
        }
        continuation?.resume(with: result)
    }

    /// Take a registered continuation for a timeout. Unlike the callback
    /// paths, a timeout must not store a pending result: if the phase already
    /// completed, the timeout is a no-op.
    private func takeLaunchContinuation() -> UnsafeContinuation<(), any Error>? {
        withStateLock {
            let existing = launchContinuation
            launchContinuation = nil
            return existing
        }
    }

    private func takeRefreshContinuation() -> UnsafeContinuation<(), any Error>? {
        withStateLock {
            let existing = refreshContinuation
            refreshContinuation = nil
            return existing
        }
    }

    /// Forget the current LiveProcess instance so the next refresh cold-starts
    /// a fresh one. Pass the extension identity to avoid clearing state that
    /// a newer launch has already installed.
    private func resetLiveProcessState(ifExtensionID expectedID: ObjectIdentifier? = nil) {
        withStateLock {
            if let expectedID, let current = ext, ObjectIdentifier(current) != expectedID {
                return
            }
            client = nil
            clientConnection = nil
            ext = nil
            sideStorePid = 0
        }
    }

    private func handleInterruption(extensionID: ObjectIdentifier) {
        refreshLog("LiveProcess request interrupted")
        resetLiveProcessState(ifExtensionID: extensionID)
        let error = refreshError("Built-in SideStore quit unexpectedly")
        completeLaunch(with: .failure(error))
        completeRefresh(with: .failure(error))
    }

    private func handleConnectionLoss(_ connection: NSXPCConnection, reason: String) {
        let isCurrent: Bool = withStateLock {
            guard clientConnection === connection else { return false }
            client = nil
            clientConnection = nil
            return true
        }
        guard isCurrent else { return }
        refreshLog("refresh XPC connection lost: \(reason)")
        let error = refreshError("Built-in SideStore connection was interrupted (\(reason))")
        completeLaunch(with: .failure(error))
        completeRefresh(with: .failure(error))
    }

    // MARK: - Refresh flow

    func startRefresh(identifier: String, mangledName: String, progress: Progress) async throws {
        let claimed: Bool = withStateLock {
            if refreshActive { return false }
            refreshActive = true
            pendingRefreshResult = nil
            self.progress = progress
            return true
        }
        guard claimed else {
            throw refreshError("Another refresh task is in progress.")
        }
        defer {
            withStateLock {
                refreshActive = false
                pendingRefreshResult = nil
                self.progress = nil
            }
        }
        refreshLog("startRefresh identifier=\(identifier)")

        // Reuse a live LiveProcess SideStore only if it is actually reachable.
        var staleExtensionToKill: NSExtension? = nil
        let needsLaunch: Bool = withStateLock {
            if sideStorePid > 0 && getpgid(sideStorePid) <= 0 {
                refreshLog("discarding dead LiveProcess pid=\(sideStorePid)")
                client = nil
                clientConnection = nil
                ext = nil
                sideStorePid = 0
            } else if sideStorePid > 0 && client == nil {
                refreshLog("discarding unreachable LiveProcess pid=\(sideStorePid)")
                staleExtensionToKill = ext
                client = nil
                clientConnection = nil
                ext = nil
                sideStorePid = 0
            }
            return sideStorePid <= 0
        }
        staleExtensionToKill?._kill(9)

        if needsLaunch {
            let listener = try obtainListener()
            try await launchSideStore(listener: listener)
        } else {
            refreshLog("reusing LiveProcess pid=\(withStateLock { sideStorePid })")
        }

        let client: RefreshClient? = withStateLock { self.client }
        guard let client else {
            resetLiveProcessState()
            throw refreshError("Built-in SideStore launched but did not connect for refresh. Open LiveContainer and try again.")
        }

        refreshLog("calling refreshAllApps identifier=\(identifier)")
        client.refreshAllApps(withIdentifier: identifier, mangledTypeName: mangledName)
        try await waitForFinish()
        refreshLog("refresh finished identifier=\(identifier)")
    }

    private func obtainListener() throws -> NSXPCListener {
        if let existing = withStateLock({ listener }) {
            return existing
        }
        guard let created = startAnonymousListener(self) else {
            throw refreshError("Failed to create the refresh XPC listener.")
        }
        return withStateLock {
            if let existing = listener {
                return existing
            }
            listener = created
            return created
        }
    }

    private func launchSideStore(listener: NSXPCListener) async throws {
        guard let lcHomePointer = getenv("LC_HOME_PATH") else {
            throw refreshError("LC_HOME_PATH is not set; cannot locate the built-in SideStore home directory.")
        }
        let lcHome = String(cString: lcHomePointer)
        guard !lcHome.isEmpty else {
            throw refreshError("LC_HOME_PATH is empty; cannot locate the built-in SideStore home directory.")
        }
        let sideStoreHomeURL = URL(fileURLWithPath: lcHome).appendingPathComponent("Documents/SideStore")
        do {
            try FileManager.default.createDirectory(at: sideStoreHomeURL, withIntermediateDirectories: true, attributes: nil)
        } catch {
            throw refreshError("Failed to create the built-in SideStore home directory: \(error.localizedDescription)")
        }
        guard let bookmarkData = bookmarkForURL(sideStoreHomeURL) else {
            throw refreshError("Failed to create a bookmark for the built-in SideStore home directory.")
        }

        // start LiveProcess
        let extensionItem = NSExtensionItem()
        extensionItem.userInfo = [
            "selected": "builtinSideStore",
            "bookmarks": [bookmarkData],
            "endpoint": listener.endpoint,
            "refreshRequest": true
        ]

        guard let liveProcessURL = UserDefaults.lcMainBundle().builtInPlugInsURL?.appendingPathComponent("LiveProcess.appex"),
              let liveProcessBundle = Bundle(url: liveProcessURL)
        else {
            refreshLog("unable to locate LiveProcess bundle")
            throw refreshError("Unable to locate LiveProcess bundle. To use the Refresh All Apps shortcut, reinstall LiveContainer+SideStore with LiveProcess installed. If you use SideStore, choose \"Keep App Extensions (Use Main Profile)\". If you use PlumeImpactor, choose \"Only Register Main Bundle\". For other sideloaders, select keep all extensions, i.e. DO NOT Remove any extension.")
        }

        let ext: NSExtension
        do {
            ext = try NSExtension(identifier: liveProcessBundle.bundleIdentifier)
        } catch {
            refreshLog("failed to start extension error=\(error.localizedDescription)")
            throw refreshError("Failed to start extension \(error). To use the Refresh All Apps shortcut, reinstall LiveContainer+SideStore with LiveProcess installed. If you use SideStore, choose \"Keep App Extensions (Use Main Profile)\". If you use Impactor, choose \"Only Register Main Bundle\". For other sideloaders, select keep all extensions, i.e. DO NOT Remove any extension.")
        }

        let extensionID = ObjectIdentifier(ext)
        withStateLock {
            self.ext = ext
            client = nil
            clientConnection = nil
            sideStorePid = 0
            launchActive = true
            pendingLaunchResult = nil
        }
        ext.setRequestInterruptionBlock { [weak self] _ in
            self?.handleInterruption(extensionID: extensionID)
        }

        refreshLog("beginning LiveProcess request")
        let uuid = await ext.beginRequest(withInputItems: [extensionItem])
        let pid = ext.pid(forRequestIdentifier: uuid)
        refreshLog("LiveProcess request began pid=\(pid)")
        guard pid > 0 else {
            withStateLock { launchActive = false }
            resetLiveProcessState(ifExtensionID: extensionID)
            throw refreshError("Failed to start built-in SideStore in LiveProcess.")
        }
        withStateLock { sideStorePid = pid }

        do {
            try await waitForLaunch(extension: ext)
        } catch {
            withStateLock { launchActive = false }
            resetLiveProcessState(ifExtensionID: extensionID)
            throw error
        }
        withStateLock { launchActive = false }
        refreshLog("built-in SideStore finished launching pid=\(pid)")
    }

    private func waitForLaunch(extension ext: NSExtension) async throws {
        try await withUnsafeThrowingContinuation { (continuation: UnsafeContinuation<(), any Error>) in
            let immediate: Result<(), any Error>? = withStateLock {
                if let pending = pendingLaunchResult {
                    pendingLaunchResult = nil
                    return pending
                }
                launchContinuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(with: immediate)
                return
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Self.launchTimeout) { [weak self] in
                guard let self, let timedOut = self.takeLaunchContinuation() else { return }
                refreshLog("launch timed out after \(Self.launchTimeout)s; killing LiveProcess")
                ext._kill(9)
                timedOut.resume(throwing: refreshError("Built-in SideStore failed to start in reasonable time"))
            }
        }
    }

    private func waitForFinish() async throws {
        try await withUnsafeThrowingContinuation { (continuation: UnsafeContinuation<(), any Error>) in
            let immediate: Result<(), any Error>? = withStateLock {
                if let pending = pendingRefreshResult {
                    pendingRefreshResult = nil
                    return pending
                }
                refreshContinuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(with: immediate)
                return
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Self.refreshTimeout) { [weak self] in
                guard let self, let timedOut = self.takeRefreshContinuation() else { return }
                refreshLog("refresh timed out after \(Self.refreshTimeout)s; discarding LiveProcess")
                let staleExtension: NSExtension? = self.withStateLock { self.ext }
                staleExtension?._kill(9)
                self.resetLiveProcessState()
                timedOut.resume(throwing: refreshError("Refreshing apps timed out. Open LiveContainer and check built-in SideStore."))
            }
        }
    }

    // MARK: - RefreshServer

    func updateProgress(_ value: Double) {
        let progress: Progress? = withStateLock { self.progress }
        progress?.completedUnitCount = Int64(value*100)
    }

    func finish(_ error: String?) {
        if let error {
            refreshLog("finish with error=\(error)")
            completeRefresh(with: .failure(refreshError(error)))
        } else {
            refreshLog("finish success")
            completeRefresh(with: .success(()))
        }
    }

    func onConnection(_ connection: NSXPCConnection!) {
        refreshLog("refresh XPC connection accepted")
        connection.remoteObjectInterface = NSXPCInterface(with: RefreshClient.self)
        let proxy = connection.remoteObjectProxy as? RefreshClient
        withStateLock {
            client = proxy
            clientConnection = connection
        }
        connection.interruptionHandler = { [weak self, weak connection] in
            guard let connection else { return }
            self?.handleConnectionLoss(connection, reason: "interrupted")
        }
        connection.invalidationHandler = { [weak self, weak connection] in
            guard let connection else { return }
            self?.handleConnectionLoss(connection, reason: "invalidated")
        }
    }

    func finishedLaunching() {
        refreshLog("finishedLaunching callback")
        completeLaunch(with: .success(()))
    }

    func add(_ request: UNNotificationRequest) {
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                NSLog("Failed to add SideStore notification: \(error)")
            }
        }
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
    }

}
