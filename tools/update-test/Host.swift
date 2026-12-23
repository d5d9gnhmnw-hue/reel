// The stand-in app of the update test: the real UpdateController, UpdateConfiguration and UpdateBusy, with a driver that
// answers in place of a person and writes what happened to a log. Built by run.sh with -D UPDATE_TEST_HOST. It has no window.
//   Reel --check | --busy-then-finish | --busy-then-quit | --retry | --isolated | --isolated-after-start
// Without an argument (which is how Sparkle reopens it) it notes its version and leaves.
import AppKit
import Sparkle

/// The controller asks this; in Reel it is true for tests and debug runs.
enum StateIsolation {
    nonisolated(unsafe) static var isActive = false
}

let info = Bundle.main.infoDictionary ?? [:]
let version = info["CFBundleVersion"] as? String ?? "?"

func note(_ text: String) {
    guard let path = info["UTLog"] as? String else { return }
    let line = "\(getpid()) v\(version) \(text.replacingOccurrences(of: "\n", with: " "))\n"
    let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
    guard fd >= 0 else { return }
    _ = line.withCString { write(fd, $0, strlen($0)) }
    close(fd)
}

@MainActor
final class Driver: NSObject, SPUUserDriver {
    var retries = 0
    var again: () -> Void = {}

    private func leave() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { NSApp.terminate(nil) }
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        note("permission asked")
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
    }
    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) { note("checking") }
    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        note("found \(appcastItem.versionString) stage=\(state.stage.rawValue)")
        reply(.install)
    }
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}
    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        note("not found: \(error.localizedDescription)")
        acknowledgement()
        leave()
    }
    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        let e = error as NSError
        let under = (e.userInfo[NSUnderlyingErrorKey] as? NSError).map { " | \($0.localizedDescription)" } ?? ""
        note("error \(e.code): \(e.localizedDescription)\(under)")
        acknowledgement()
        if retries > 0 {
            retries -= 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.again() }
        } else {
            leave()
        }
    }
    func showDownloadInitiated(cancellation: @escaping () -> Void) { note("downloading") }
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() { note("unpacking") }
    func showExtractionReceivedProgress(_ progress: Double) {}
    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        note("ready to install")
        reply(.install)
    }
    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        note("installing terminated=\(applicationTerminated)")
    }
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        note("installed relaunched=\(relaunched)")
        acknowledgement()
    }
    func dismissUpdateInstallation() { note("dismissed") }
}

@MainActor
final class Host: NSObject, NSApplicationDelegate {
    let mode: String
    let driver = Driver()
    var controller: UpdateController?
    var recording = false
    var asked = false

    init(mode: String) { self.mode = mode }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.set(false, forKey: "SUEnableAutomaticChecks")   // only the check asked for below
        StateIsolation.isActive = mode == "--isolated"
        recording = mode.hasPrefix("--busy")
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { note("timed out"); exit(3) }
        guard let controller = UpdateController.make(info: info, isolated: StateIsolation.isActive) else {
            note("no updater")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { NSApp.terminate(nil) }
            return
        }
        self.controller = controller
        controller.busy.isRecording = { [weak self] in MainActor.assumeIsolated { self?.recording ?? false } }
        controller.tell = { [weak self] text in
            note("told: \(text)")
            DispatchQueue.main.async { self?.afterTold() }   // only the first time counts
        }
        controller.start(userDriver: driver)
        note("started")
        driver.retries = mode == "--retry" ? 1 : 0
        driver.again = { [weak self] in self?.check() }
        if mode == "--isolated-after-start" { StateIsolation.isActive = true }
        check()
    }

    private func check(tries: Int = 0) {
        guard let controller else { return }
        if !controller.canCheck, tries < 50 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.check(tries: tries + 1) }
            return
        }
        note("check canCheck=\(controller.canCheck)")
        controller.checkForUpdates()
        // Refused by the second lock, nothing calls the driver back.
        if mode == "--isolated-after-start" { DispatchQueue.main.asyncAfter(deadline: .now() + 6) { NSApp.terminate(nil) } }
    }

    private func afterTold() {
        guard !asked else { return }
        asked = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            guard let controller = self.controller else { return }
            let disk = NSDictionary(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist"))?["CFBundleVersion"] as? String ?? "?"
            note("still open waiting=\(controller.isInstallWaiting) disk=\(disk)")
            if self.mode == "--busy-then-finish" {
                controller.installWaitingUpdate()   // still busy: must do nothing
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    note("work finished")
                    self.recording = false
                    controller.installWaitingUpdate()
                }
            } else {
                note("quitting while busy")
                NSApp.terminate(nil)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        note("asked to quit")
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) { note("will terminate") }
}

@main
enum Main {
    static func main() {
        // Sparkle reopens the app through Launch Services, without our environment: take the throwaway home again first.
        if let home = info["UTHome"] as? String, ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] != home {
            setenv("CFFIXED_USER_HOME", home, 1)
            setenv("HOME", home, 1)
            var argv: [UnsafeMutablePointer<CChar>?] = CommandLine.arguments.map { strdup($0) } + [nil]
            execv(Bundle.main.executablePath!, &argv)
            exit(4)
        }
        guard let mode = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("--") }) else {
            note("reopened")
            exit(0)
        }
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let host = Host(mode: mode)
            app.delegate = host
            withExtendedLifetime(host) { app.run() }
        }
    }
}
