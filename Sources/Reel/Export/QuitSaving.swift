import AppKit
import SwiftUI

/// Quit (also at log out and shut down) while recordings of files are still being copied: the quit is answered with "later", the copies go on in
/// the conversion queue with a small window showing how far they are, and Reel leaves when they are saved. There is no time limit.
@MainActor
@Observable
final class QuitSaving {
    static let shared = QuitSaving()

    static let size = CGSize(width: 400, height: 170)

    private(set) var fraction = 0.0
    private(set) var title = ""
    private(set) var message = ""
    private(set) var failed = false
    @ObservationIgnored private(set) var panel: NSWindow?
    @ObservationIgnored private var jobs: [ConversionJob] = []
    @ObservationIgnored private var timer: Timer?
    /// Conversions canceled so that the recordings are next in line: Keep Reel Open starts them again.
    @ObservationIgnored private var givenUp: [ConversionJob] = []
    /// Answers the quit that is waiting. Replaced in tests.
    @ObservationIgnored var reply: (Bool) -> Void = { leave in
        if leave { QuitCleanup.run() }
        NSApp.reply(toApplicationShouldTerminate: leave)
    }

    var isWaiting: Bool { !jobs.isEmpty }

    func wait(for jobs: [ConversionJob], givenUp: [ConversionJob] = []) {
        self.jobs = jobs
        self.givenUp = givenUp
        failed = false
        fraction = 0
        title = jobs.count == 1 ? "Saving the recording" : "Saving \(jobs.count) recordings"
        message = "Reel quits when it is saved. Quit Now loses what is not saved yet."
        if jobs.count > 1 { message = "Reel quits when they are saved. Quit Now loses the ones not saved yet." }
        showPanel()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.check() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func bringForward() { panel?.makeKeyAndOrderFront(nil) }

    func keepOpen() {
        guard isWaiting else { return }
        let again = givenUp, notSaved = failed
        end()
        reply(false)
        if notSaved { ConversionsWindow.show() }   // its Retry button
        Task { @MainActor in
            // In the order they stood in line; a job just canceled needs a moment to stop.
            for job in again.reversed() {
                while job.state.isActive { try? await Task.sleep(for: .milliseconds(50)) }
                if ConversionQueue.shared.jobs.contains(where: { $0.id == job.id }) { ConversionQueue.shared.retry(job) }   // else Try Again was quicker
            }
        }
    }

    func quitNow() {
        guard isWaiting else { return }
        RecordingRegistry.shared.abandonSaving()
        end()
        reply(true)
    }

    private func check() {
        guard isWaiting else { return }
        fraction = jobs.reduce(0) { $0 + ($1.state.isFinal ? 1 : $1.progress.fraction) } / Double(jobs.count)
        guard jobs.allSatisfy({ $0.state.isFinal }) else { return }
        let why = jobs.compactMap { job -> String? in if case .failed(let why) = job.state { return why }; return nil }
        if let first = why.first {
            failed = true
            title = why.count == 1 ? "The recording was not saved" : "\(why.count) recordings were not saved"
            message = first
        } else {
            end()
            reply(true)
        }
    }

    private func end() {
        timer?.invalidate()
        timer = nil
        jobs = []
        givenUp = []
        panel?.close()
        panel = nil
    }

    private func showPanel() {
        let window = QuitPanel(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Quitting Reel"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.level = .floating
        window.appearance = NSAppearance(named: .darkAqua)
        let host = NSHostingController(rootView: QuitSavingView(state: self).reelA11yEnvironment().reelHDREnvironment())
        host.sizingOptions = []
        window.contentViewController = host
        window.setContentSize(Self.size)
        window.center()
        panel = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

/// Its buttons work while the app is waiting to quit.
private final class QuitPanel: NSPanel {
    override var worksWhenModal: Bool {
        get { true }
        set {}
    }
}

struct QuitSavingView: View {
    let state: QuitSaving

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(state.title)
                .font(.headline)
                .foregroundStyle(.hdrWhite)
                .lineLimit(1)
            ProgressView(value: state.fraction)
                .hdrControl()
                .progressViewStyle(.linear)
                .opacity(state.failed ? 0.35 : 1)
            Text(state.message)
                .font(.callout)
                .foregroundStyle(.hdrWhite(0.7))
                .lineLimit(3, reservesSpace: true)
                .help(state.message)
            HStack {
                Spacer(minLength: 0)
                Button("Keep Reel Open") { state.keepOpen() }
                    .frame(width: 140)
                Button("Quit Now") { state.quitNow() }
                    .frame(width: 100)
            }
        }
        .padding(16)
        .frame(width: QuitSaving.size.width, height: QuitSaving.size.height)
        .preferredColorScheme(.dark)
    }
}
