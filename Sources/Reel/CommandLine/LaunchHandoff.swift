import AppKit
import Foundation

/// How a second `Reel …` command reaches the Reel that is already running.
///
/// What does not work: `open -a Reel --args --fullscreen movie.mkv` hands the arguments only to a copy that is being started; a
/// running Reel gets the file through the system's open event and never sees the options. So the `reel` command starts the program
/// itself. The new process finds out whether a running Reel answers on a local notification channel (the system's distributed
/// notifications: this Mac only, no network port, no listener beyond the notification observer). If one answers, the request is
/// handed over and the new process exits at once, before it shows anything; if none answers within a second, it is the first copy
/// and carries out the request itself.
///
/// The request itself travels as a small JSON file in the user's private temporary folder (mode 0700 folder, 0600 file), named by a
/// random identifier that the notification carries; the notification holds no paths. The receiver reads and deletes the file, and
/// reads nothing that is not a regular file of its own user, below 128 megabytes, named like an identifier.
enum LaunchHandoff {
    static let defaultChannel = "main"

    static func requestName(_ channel: String) -> Notification.Name { Notification.Name(TrialCopy.identifier("local.reel.launch.request") + "." + channel) }
    static func acknowledgementName(_ channel: String) -> Notification.Name { Notification.Name(TrialCopy.identifier("local.reel.launch.ack") + "." + channel) }

    static var defaultDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(TrialCopy.name("ReelLaunch") + "-\(getuid())", isDirectory: true)
    }

    /// A list of 100,000 paths from standard input is a request of several megabytes; one megabyte made the running copy refuse it, and the sender then started a second app.
    static let maximumRequestBytes = 134_217_728

    // MARK: Files

    private static func isIdentifier(_ text: String) -> Bool { UUID(uuidString: text) != nil }

    static func writeRequest(_ options: LaunchOptions, id: String, in directory: URL) throws -> URL {
        precondition(isIdentifier(id))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(id + ".json")
        let data = try JSONEncoder().encode(options)
        guard data.count <= maximumRequestBytes else { throw LaunchOptionError("The list is too long to hand to the running Reel.") }
        guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw LaunchOptionError("Could not hand the request to the running Reel.")
        }
        return file
    }

    /// Reads and deletes a request. Nil for anything that is not a request this user wrote.
    static func takeRequest(id: String, in directory: URL) -> LaunchOptions? {
        guard isIdentifier(id) else { return nil }
        let file = directory.appendingPathComponent(id + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let size = attributes[.size] as? NSNumber, size.intValue <= maximumRequestBytes,
              let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(LaunchOptions.self, from: data)
    }

    // MARK: Sending

    /// True when a running Reel took the request. Spins the run loop for up to `timeout` seconds waiting for its answer.
    @MainActor
    static func forward(_ options: LaunchOptions, channel: String = defaultChannel, directory: URL = defaultDirectory,
                        center: DistributedNotificationCenter = .default(), timeout: TimeInterval = 1.0) -> Bool {
        let id = UUID().uuidString
        guard (try? writeRequest(options, id: id, in: directory)) != nil else { return false }
        var acknowledged = false
        let observer = center.addObserver(forName: acknowledgementName(channel), object: nil, queue: .main) { note in
            if note.userInfo?["id"] as? String == id { acknowledged = true }
        }
        defer {
            center.removeObserver(observer)
            if !acknowledged { try? FileManager.default.removeItem(at: directory.appendingPathComponent(id + ".json")) }
        }
        center.postNotificationName(requestName(channel), object: nil, userInfo: ["id": id], deliverImmediately: true)
        let deadline = Date().addingTimeInterval(timeout)
        while !acknowledged, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return acknowledged
    }
}

/// The running Reel's side: answers requests and carries them out.
@MainActor
final class LaunchListener {
    static var shared: LaunchListener?

    private let channel: String
    private let directory: URL
    private let center: DistributedNotificationCenter
    private let handler: (LaunchOptions) -> Void
    private var observer: NSObjectProtocol?

    init(channel: String = LaunchHandoff.defaultChannel, directory: URL = LaunchHandoff.defaultDirectory,
         center: DistributedNotificationCenter = .default(), handler: @escaping (LaunchOptions) -> Void) {
        self.channel = channel
        self.directory = directory
        self.center = center
        self.handler = handler
    }

    func start() {
        guard observer == nil else { return }
        observer = center.addObserver(forName: LaunchHandoff.requestName(channel), object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["id"] as? String else { return }
            MainActor.assumeIsolated { self?.receive(id: id) }
        }
    }

    func stop() {
        if let observer { center.removeObserver(observer) }
        observer = nil
    }

    private func receive(id: String) {
        guard let options = LaunchHandoff.takeRequest(id: id, in: directory) else { return }
        center.postNotificationName(LaunchHandoff.acknowledgementName(channel), object: nil, userInfo: ["id": id], deliverImmediately: true)
        handler(options)
        NSApp.activate()
    }
}

/// The program's own entry: reads its arguments once, early, before any window exists.
@MainActor
enum CommandLineEntry {
    /// The options this process was started with, once `runEarly` has parsed them (nil for an ordinary launch).
    private(set) static var pendingOptions: LaunchOptions?

    static var versionText: String {
        let info = Bundle.main.infoDictionary
        guard let version = info?["CFBundleShortVersionString"] as? String else { return "Reel (development build)" }
        return "Reel \(version) (build \(info?["CFBundleVersion"] as? String ?? "-"))"
    }

    /// Prints help or the version, reports a mistake, or hands the request to a running Reel; each of those ends the process.
    /// Otherwise records the options for `launchPending`. Does nothing in tests and debug runs.
    static func runEarly(arguments: [String] = Array(CommandLine.arguments.dropFirst())) {
        guard !StateIsolation.isActive, !LaunchParser.meaningfulArguments(arguments).isEmpty else { return }
        switch Result(catching: { try LaunchParser.parse(arguments) }) {
        case .failure(let error):
            FileHandle.standardError.write(Data("reel: \((error as? LaunchOptionError)?.message ?? error.localizedDescription)\n".utf8))
            exit(2)
        case .success(.help):
            print(LaunchHelp.text)
            exit(0)
        case .success(.version):
            print(versionText)
            exit(0)
        case .success(.launch(let options)):
            if LaunchHandoff.forward(options) { exit(0) }
            pendingOptions = options
        }
    }

    /// Carries out the options of this process (after launch, when windows can be made) and starts answering later requests.
    static func launchPending(manager givenManager: WindowManager? = nil) {
        guard !StateIsolation.isActive else { return }
        let manager = givenManager ?? WindowManager.shared
        let listener = LaunchListener { options in manager.openFromCommandLine(options) }
        listener.start()
        LaunchListener.shared = listener
        if let options = pendingOptions {
            pendingOptions = nil
            manager.openFromCommandLine(options)
        }
    }

    /// Files the system opened at launch (`application(_:open:)`) that the command line already names are left to the command line:
    /// otherwise `Reel movie.mkv` would play it twice.
    static func withoutCommandLineFiles(_ urls: [URL]) -> [URL] {
        guard let options = pendingOptions else { return urls }
        let named = Set(options.inputs.map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path })
        return urls.filter { !named.contains($0.standardizedFileURL.resolvingSymlinksInPath().path) }
    }
}
