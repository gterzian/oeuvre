import AppKit
import Darwin

public enum AgentBrowserApplication {
    @MainActor
    public static func run() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: MainWindowController?
    private var signalSources: [DispatchSourceSignal] = []
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()
        installMenu()
        let controller = MainWindowController()
        windowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        Task { @MainActor in
            await AgentService.shared.start()
            controller.refresh()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        AgentService.shared.shutdown()
    }

    /// MLX releases its Metal device in a static destructor. Terminating while
    /// a training step is still on the GPU races with that release, so quit
    /// waits a moment for the step to end and leaves without the destructors
    /// when it does not.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateNow }
        isTerminating = true
        Task { @MainActor in
            let stopped = await AgentService.shared.stopTraining()
            AgentService.shared.shutdown()
            if stopped {
                NSApp.reply(toApplicationShouldTerminate: true)
            } else {
                AgentLog.write("quit with a training step in flight; leaving without Metal teardown")
                _exit(0)
            }
        }
        return .terminateLater
    }

    /// `stop-app.sh` and the test skill terminate the app with SIGTERM. AppKit
    /// does not run `applicationWillTerminate` for that signal, so route both
    /// signals through the same shutdown path; otherwise the formal-web
    /// helpers outlive the app.
    private func installSignalHandlers() {
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                Task { @MainActor in
                    let stopped = await AgentService.shared.stopTraining()
                    AgentService.shared.shutdown()
                    if !stopped {
                        AgentLog.write("signal with a training step in flight; leaving without Metal teardown")
                        _exit(0)
                    }
                    exit(0)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func installMenu() {
        let menu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "About Agent Browser",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit Agent Browser",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appItem.submenu = appMenu
        menu.addItem(appItem)

        NSApp.mainMenu = menu
    }
}
