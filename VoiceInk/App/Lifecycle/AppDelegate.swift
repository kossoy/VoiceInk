import Cocoa
import SwiftUI
import UniformTypeIdentifiers

class AppDelegate: NSObject, NSApplicationDelegate {
    weak var menuBarManager: MenuBarManager?
    weak var engine: VoiceInkEngine?
    weak var meetingCoordinator: MeetingCoordinator?
#if OKLABS
    private var autoUpdateWatchdog: DispatchSourceTimer?
#endif

    private static let terminationCleanupTimeout: Duration = .seconds(3)
    private var hasRepliedToTermination = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        menuBarManager?.applyActivationPolicy()
#if OKLABS
        autoUpdateWatchdog = OKLabsAutoUpdateWatchdog.start()
#endif
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let menuBarManager, !menuBarManager.isMenuBarOnly {
            if WindowManager.shared.currentMainWindow() != nil {
                WindowManager.shared.showMainWindow()
                return false
            }

            WindowManager.shared.prepareForUserRequestedMainWindow()
            NotificationCenter.default.post(name: .showMainWindowRequested, object: nil)
            return false
        }

        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let activeMeeting: MeetingCoordinator?
        if let meeting = meetingCoordinator,
           meeting.hasOpenCapture || meeting.isChangingCapture || meeting.isTranscribing {
            activeMeeting = meeting
        } else {
            activeMeeting = nil
        }
        if let meeting = activeMeeting {
            guard !meeting.isChangingCapture else { return .terminateCancel }
            let alert = NSAlert()
            alert.messageText = "Stop the meeting and quit VoiceInk?"
            alert.informativeText = "Audio and transcript are saved locally. Any pending audio can be transcribed from Saved Meetings after restarting."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Stop and Quit")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        } else if engine == nil {
            return .terminateNow
        }

        Task { @MainActor in
            if let meeting = activeMeeting {
                await meeting.stop()
            }
            self.releaseModelsAndTerminate()
        }
        return .terminateLater
    }

    // Runs after any meeting has stopped, so a slow meeting stop does not use up the cleanup timeout.
    private func releaseModelsAndTerminate() {
        guard let engine else {
            replyToTermination()
            return
        }

        // GGML aborts at exit if a local model still holds GPU memory, so free models first.
        Task { @MainActor in
            await engine.resetRecordingSession()
            self.replyToTermination()
        }
        Task { @MainActor in
            try? await Task.sleep(for: Self.terminationCleanupTimeout)
            self.replyToTermination()
        }
    }

    private func replyToTermination() {
        guard !hasRepliedToTermination else { return }
        hasRepliedToTermination = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    // Stash URL when app cold-starts to avoid spawning a new window/tab
    var pendingOpenFileURL: URL?

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { SupportedMedia.isSupported(url: $0) }) else {
            return
        }

        if let menuBarManager {
            menuBarManager.activateForPresentedWindow()
        } else {
            AppPresentationPolicy.activateForUserFacingWindow()
        }

        if WindowManager.shared.currentMainWindow() == nil {
            // Cold start: do NOT create a window here to avoid extra window/tab.
            // Defer to SwiftUI's main window scene and let ContentView process this later.
            pendingOpenFileURL = url
            WindowManager.shared.prepareForUserRequestedMainWindow()
            NotificationCenter.default.post(name: .showMainWindowRequested, object: nil)
        } else {
            // Running: focus current window and route in-place to Transcribe Audio
            WindowManager.shared.showMainWindow()
            NotificationCenter.default.post(
                name: .navigateToDestination, object: nil, userInfo: ["destination": "Transcribe Audio"])
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .openFileForTranscription, object: nil, userInfo: ["url": url])
            }
        }
    }
}
