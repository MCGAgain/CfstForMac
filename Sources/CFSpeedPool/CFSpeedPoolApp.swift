import AppKit
import CFSpeedPoolCore
import SwiftUI

/// Bridges `NSApplicationDelegate.applicationWillTerminate` to the non-MainActor shutdown work
/// without risking a MainActor deadlock.
final class TerminationCoordinator: @unchecked Sendable {
    static let shared = TerminationCoordinator()

    private let lock = NSLock()
    private var scheduler: LoopScheduler?
    private var lanShareServer: LANShareServer?
    private var poolStore: IPPoolStore?

    func register(
        scheduler: LoopScheduler,
        lanShareServer: LANShareServer,
        poolStore: IPPoolStore
    ) {
        lock.lock()
        self.scheduler = scheduler
        self.lanShareServer = lanShareServer
        self.poolStore = poolStore
        lock.unlock()
    }

    func performSynchronousShutdown(timeoutSeconds: Double = 2.0) {
        lock.lock()
        let scheduler = self.scheduler
        let lanShareServer = self.lanShareServer
        let poolStore = self.poolStore
        lock.unlock()

        guard scheduler != nil || lanShareServer != nil || poolStore != nil else { return }

        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            if let scheduler {
                await scheduler.stop()
            }
            if let lanShareServer {
                await lanShareServer.stop()
            }
            if let poolStore {
                try? await poolStore.save()
            }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + timeoutSeconds)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = InterfaceDetector.raiseFileDescriptorLimit(to: 4096)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        TerminationCoordinator.shared.performSynchronousShutdown()
    }
}

@main
struct CFSpeedPoolApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup("CFSpeedPool") {
            MainWindowView(appState: appState)
        }
        .defaultSize(width: 1080, height: 680)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        Settings {
            SettingsView(appState: appState)
        }
    }
}
