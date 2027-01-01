import AppKit
import SwiftUI

/// Window ▸ Conversions: every conversion, running, waiting, finished or failed, with Show in Finder.
struct ConversionsView: View {
    @Bindable var queue: ConversionQueue

    static let size = CGSize(width: 580, height: 440)

    var body: some View {
        VStack(spacing: 0) {
            if queue.jobs.isEmpty, queue.preparing.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath").hdrSymbol()
                        .font(.system(size: 28))
                        .foregroundStyle(.hdrWhite(0.5))
                        .accessibilityHidden(true)
                    Text("No conversions yet")
                        .font(.headline)
                        .foregroundStyle(.hdrWhite)
                    Text("File ▸ Convert… and File ▸ Export add jobs here. They run one at a time while you keep watching.")
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.hdrWhite(0.65))
                        .frame(width: 380)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(queue.preparing) { preparation in
                            HStack(spacing: 12) {
                                Text("Reading file \(min(preparation.read + 1, preparation.total)) of \(preparation.total)…")
                                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.hdrWhite)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button("Cancel") { queue.cancelPreparing(preparation.id) }.frame(width: 78)
                            }
                            .padding(.horizontal, 14)
                            .frame(height: 78)
                            Divider().overlay(.hdrWhite(0.1))
                        }
                        ForEach(queue.jobs) { job in
                            ConversionRow(job: job, queue: queue)
                            Divider().overlay(.hdrWhite(0.1))
                        }
                    }
                }
            }
            Divider().overlay(.hdrWhite(0.18))
            HStack {
                Text(footerText)
                    .font(.callout)
                    .foregroundStyle(.hdrWhite(0.7))
                    .lineLimit(2, reservesSpace: true)
                    .help(footerText)
                    .accessibilityLabel("Conversions summary")
                Spacer(minLength: 0)
                Button("Clear Finished") { queue.clearFinished() }
                    .frame(width: 120)
                    .disabled(!queue.jobs.contains { $0.state.isFinal })
                Button("Cancel All") { queue.cancelAll() }
                    .frame(width: 100)
                    .disabled(!queue.hasActive)
            }
            .padding(12)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)
    }

    /// The summary of the batch that ended last, else the counts.
    private var footerText: String { queue.lastBatch?.summaryText ?? summary }

    private var summary: String {
        let running = queue.jobs.filter { $0.state == .running }.count
        let waiting = queue.jobs.filter { $0.state == .waiting }.count
        let done = queue.jobs.filter { $0.state == .finished }.count
        if queue.jobs.isEmpty { return "" }
        return "\(running) running · \(waiting) waiting · \(done) finished"
    }
}

struct ConversionRow: View {
    let job: ConversionJob
    let queue: ConversionQueue

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(job.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.hdrWhite)
                    .lineLimit(1)
                    .truncationMode(.middle)
                ProgressView(value: job.state == .finished ? 1 : job.progress.fraction)
                    .hdrControl()
                    .progressViewStyle(.linear)
                    .tint(tint)
                    .opacity(job.state == .waiting || job.state.isFinal && job.state != .finished ? 0.35 : 1)
                    .frame(height: 6)
                    .accessibilityLabel("Progress")
                    .accessibilityValue(statusText)
                Text(statusText)
                    .font(.callout)
                    .foregroundStyle(statusColor)
                    .lineLimit(2, reservesSpace: true)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                switch job.state {
                case .waiting, .running:
                    Button(job.isPaused ? "Resume" : "Pause") { job.isPaused ? queue.resume(job) : queue.pause(job) }
                        .frame(width: 78)
                        .help(job.isPaused ? "Continue this conversion" : (job.state == .running ? "Stop this conversion where it is; the queue waits for it" : "Let the ones behind it go first"))
                    Button("Cancel") { queue.cancel(job) }.frame(width: 78)
                case .finished:
                    Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([job.outputURL]) }.frame(width: 78)
                case .failed, .cancelled:
                    Button("Try Again") { queue.retry(job) }.frame(width: 78)
                }
                Button {
                    queue.remove(job)
                } label: {
                    Image(systemName: "xmark").hdrSymbol()
                }
                .frame(width: 30)
                .disabled(!job.state.isFinal)
                .help("Remove from the list")
                .accessibilityLabel("Remove from the list")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(height: 78)
    }

    private var tint: Color { job.state == .finished ? .green : (job.state.isFinal ? .orange : .accentColor) }   // HDR-exempt: the tint of the progress bar, raised with it

    private var statusColor: some ShapeStyle {
        switch job.state {
        case .failed: AnyShapeStyle(.hdr(Color.orange))
        default: AnyShapeStyle(.hdrWhite(0.7))
        }
    }

    var statusText: String {
        switch job.state {
        case .waiting: return job.isPaused ? "Held back. Press Resume to put it in line again." : "Waiting for the others to finish"
        case .running:
            let p = job.progress
            if job.isPaused { return "Paused at \(Int(p.fraction * 100))%. Press Resume to continue." }
            var text = "\(Int(p.fraction * 100))%"
            if p.speed > 0 { text += String(format: " · %.1f× real time", p.speed) }
            if let left = p.secondsLeft { text += " · " + ConversionRow.timeLeft(left) + " left" }
            return text
        case .finished:
            var text = job.savedAs ?? "Done"
            if let r = job.result {
                // (A cut that began early says so in place of the speed: two lines show, and a failed check takes the second.)
                text += " · \(ConvertEstimate.describe(bytes: r.bytes))" + (r.beganEarlierNote == nil ? " · \(String(format: "%.1f", r.speed))× real time" : "")
                    + (r.leftOutPictures ? " · damaged pictures left out" : "") + (r.rewroteSound ? " · missing sound filled with silence" : "")
                if let early = r.beganEarlierNote { text += " · " + early.prefix(1).lowercased() + early.dropFirst().dropLast() }
            }
            if let missing = job.failedChecks.first(where: { $0.name == ConvertVerify.partsLoaded }) { text += "\n" + missing.detail }
            else if let note = job.result?.endsEarlyNote { text += "\n" + note }
            else if !job.failedChecks.isEmpty { text += "\nChecked the new file: " + job.failedChecks.map(\.name).joined(separator: ", ") + " did not match" }
            // A sidecar written for captions the conversion could not keep is good news the owner should see.
            if let captions = job.checks.first(where: { $0.name == "Closed captions" && $0.passed && $0.detail.hasPrefix("saved beside") }) { text += "\nClosed captions " + captions.detail }
            return text
        case .failed(let why): return why
        case .cancelled: return "Canceled."
        }
    }

    static func timeLeft(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(max(1, s)) s" }
        if s < 3600 { return "\(s / 60) min \(s % 60) s" }
        return "\(s / 3600) h \((s % 3600) / 60) min"
    }
}

@MainActor
enum ConversionsWindow {
    private static var window: NSWindow?

    static func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: ConversionsView.size), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        panel.title = "Conversions"
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentViewController = NSHostingController(rootView: ConversionsView(queue: ConversionQueue.shared).reelA11yEnvironment().reelHDREnvironment())
        panel.center()
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { _ in
            MainActor.assumeIsolated { window = nil }
        }
        window = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
