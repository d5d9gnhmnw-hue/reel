import AppKit
import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

/// Tells the system what Reel is playing so Handoff, Siri suggestions and Spotlight can offer "continue": one NSUserActivity per player window that
/// holds a video file on this Mac, with the title and the place in the video. A network stream is never donated (its address may carry a token), nor
/// is a live source. Continuing goes through the same strict check as a `reel://` link.
@MainActor
final class ActivityDonation: NSObject, NSUserActivityDelegate {
    static let shared = ActivityDonation()
    nonisolated static let activityType = TrialCopy.identifier("local.reel.app.playing")

    /// What a donated activity holds. Only a file on this Mac and the position.
    struct Payload: Equatable {
        var title: String
        var path: String
        var position: Double
    }

    private var activities: [UUID: NSUserActivity] = [:]
    private weak var front: PlayerModel?
    private var models: [UUID: Weak] = [:]
    private final class Weak { weak var model: PlayerModel?; init(_ m: PlayerModel) { model = m } }
    private(set) var donations = 0

    /// Whether this process's Info.plist declares the activity type (a bare binary or a test host does not; creating an undeclared activity traps).
    static var isDeclared: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "NSUserActivityTypes") as? [String])?.contains(activityType) == true
    }

    /// Off switch: `defaults write local.reel.app donateActivity -bool false`.
    static var isEnabled: Bool { StateIsolation.defaults.object(forKey: "donateActivity") as? Bool ?? true }

    /// Answered once for each place: the place in the video is refreshed every few seconds, and a disc or a network share is slow to look at.
    private static var discFolders: [String: Bool] = [:]
    private static func isDiscFolder(_ url: URL) -> Bool {
        if let known = discFolders[url.path] { return known }
        var directory: ObjCBool = false
        let found = FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue && DiscDetector.detect(url) != nil
        discFolders[url.path] = found
        return found
    }

    /// The facts to donate for a window, or nil when nothing may be donated.
    static func payload(url: URL?, title: String, position: Double, duration: Double, isLive: Bool) -> Payload? {
        guard !isLive, let url, url.isFileURL, url.path.hasPrefix("/") else { return nil }
        // A hidden folder or file is refused when the activity is continued (the link rules), so its name is not offered to Spotlight and Handoff either.
        if url.standardizedFileURL.pathComponents.contains(where: { $0.hasPrefix(".") && $0 != "/" }) { return nil }
        // A file of a kind the link rules refuse (not media, not a disc folder; a disc image is refused too) cannot be continued, so it is not offered.
        guard MediaTypes.isMedia(url) || isDiscFolder(url) else { return nil }
        // Near the end there is nothing to continue.
        let place = duration > 0 && position > duration - 10 ? 0 : max(0, position)
        return Payload(title: title, path: url.path, position: place)
    }

    static func userInfo(_ payload: Payload) -> [AnyHashable: Any] {
        ["path": payload.path, "position": payload.position, "title": payload.title]
    }

    /// A donated activity's contents turned back into a request, under the link rules. nil + refusal when it does not pass.
    nonisolated static func request(from userInfo: [AnyHashable: Any]?, home: String = NSHomeDirectory(), extraTrustedFolders: [URL] = []) -> Result<LinkRequest, OpenRequest.Refusal> {
        // Only a file on this Mac is ever donated, so only a full path is ever accepted back (never an address).
        guard let path = userInfo?["path"] as? String, path.hasPrefix("/") else { return .failure(.init(reason: "That activity has no file.")) }
        let position = (userInfo?["position"] as? NSNumber)?.doubleValue
        if let position, !(position.isFinite && position >= 0 && position <= TimeFormatting.maximumSeconds) { return .failure(.init(reason: "That activity has no valid time.")) }
        switch OpenRequest.resolve(path, policy: .link, home: home, extraTrustedFolders: extraTrustedFolders) {
        case .failure(let why): return .failure(why)
        case .success(let target): return .success(LinkRequest(target: target, start: position.flatMap { $0 > 0 ? $0 : nil }))
        }
    }

    // MARK: - Donating

    /// Call when a window's video loads or the window comes to the front.
    func refresh(for model: PlayerModel) {
        guard Self.isDeclared else { return }
        guard Self.isEnabled, let payload = Self.payload(url: model.url, title: model.title, position: model.displayTime, duration: model.duration, isLive: model.live != nil) else {
            retire(model)
            return
        }
        let activity = activities[model.id] ?? {
            let a = NSUserActivity(activityType: Self.activityType)
            a.delegate = self
            activities[model.id] = a
            models[model.id] = Weak(model)
            return a
        }()
        activity.title = payload.title
        activity.userInfo = Self.userInfo(payload)
        Self.cache.set(Self.userInfo(payload), for: activity)
        activity.requiredUserInfoKeys = ["path", "position", "title"]
        activity.isEligibleForHandoff = true
        activity.isEligibleForSearch = true
        let attributes = CSSearchableItemAttributeSet(contentType: .movie)
        attributes.title = payload.title
        attributes.contentDescription = payload.position > 1 ? "Continue at \(TimeFormatting.clock(payload.position))" : "Play in Reel"
        activity.contentAttributeSet = attributes
        activity.becomeCurrent()
        donations += 1
        updateTicker()
    }

    func retire(_ model: PlayerModel) {
        if let activity = activities.removeValue(forKey: model.id) {
            Self.cache.set(nil, for: activity)
            activity.invalidate()
        }
        models.removeValue(forKey: model.id)
        updateTicker()
    }

    var activeCount: Int { activities.count }

    /// The latest facts for each activity, readable from any thread: the system calls the delegate on a queue of its own (a crash found in the first
    /// live run, saved as bug3-userActivityWillSave-crash-BEFORE-FIX.ips), so the delegate may not touch the player. The main thread refreshes this.
    final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var info: [ObjectIdentifier: [AnyHashable: Any]] = [:]
        func set(_ value: [AnyHashable: Any]?, for activity: NSUserActivity) {
            lock.lock(); defer { lock.unlock() }
            if let value { info[ObjectIdentifier(activity)] = value } else { info.removeValue(forKey: ObjectIdentifier(activity)) }
        }
        func value(for activity: NSUserActivity) -> [AnyHashable: Any]? {
            lock.lock(); defer { lock.unlock() }
            return info[ObjectIdentifier(activity)]
        }
    }
    nonisolated static let cache = Cache()
    private var ticker: Timer?

    /// Keeps the place in the video current for the system's save calls (every 5 seconds while a window is donated).
    private func updateTicker() {
        if activities.isEmpty { ticker?.invalidate(); ticker = nil; return }
        guard ticker == nil else { return }
        ticker = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPlaces() }
        }
    }

    func refreshPlaces() {
        for (id, activity) in activities {
            guard let model = models[id]?.model,
                  let payload = Self.payload(url: model.url, title: model.title, position: model.displayTime, duration: model.duration, isLive: model.live != nil) else { continue }
            Self.cache.set(Self.userInfo(payload), for: activity)
        }
    }

    nonisolated func userActivityWillSave(_ userActivity: NSUserActivity) {
        // Called on a queue of the system's, never the main thread.
        if let info = Self.cache.value(for: userActivity) { userActivity.userInfo = info }
    }
}

extension ExternalControl {
    /// Handoff or a Siri suggestion asks to continue: the place in the video, under the same rules as a link.
    func continueActivity(_ userInfo: [AnyHashable: Any]?) -> ControlOutcome {
        let home = home, extra = extraTrustedFolders()
        let path = userInfo?["path"] as? String, position = userInfo?["position"] as? NSNumber
        return decide("continue", via: .link, file: path, {
            var info: [AnyHashable: Any] = [:]
            info["path"] = path
            info["position"] = position
            return ActivityDonation.request(from: info, home: home, extraTrustedFolders: extra).map(Checked.init)
        }, start)
    }
}
