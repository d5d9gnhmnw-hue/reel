import Foundation

/// Next and Previous (and the end of a file that moves on by itself) pass over entries whose file is not there: the entries stay in the list,
/// dimmed, and one message says how many were passed. The walk is at most one lap of the list, so a list of nothing but missing files ends
/// instead of looping.
extension PlayerModel {
    /// Whether the entry cannot be played: a playlist file said so when it was opened, or a local file is gone from the disk. Asks the drive at once, so it is
    /// not for the way into a file (`goThrough` asks in the background).
    func isUnavailableInPlaylist(_ url: URL) -> Bool {
        guard url.isFileURL else { return PlaylistMetadata.shared.isMissing(url) }
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        PlaylistMetadata.shared.clearMissing(url)
        return false
    }

    static func skippedText(_ count: Int) -> String { "Skipped \(count) missing \(count == 1 ? "file" : "files")" }

    @discardableResult
    func stepInPlaylist(forward: Bool, autoplay: Bool = true) -> Bool {
        goThrough(PlaylistStep(list: playlist, start: playlist.current, forward: forward, autoplay: autoplay, left: max(1, playlist.count)))
    }

    /// Goes on to the next entry whose file is there. A local file is judged by its drive now, not by what was true when the list was opened or an earlier
    /// step passed it by. For a drive that takes its time the window shows that entry as being opened (`driveWait`), and the walk goes on from there.
    func goThrough(_ given: PlaylistStep) -> Bool {
        var step = given
        while step.left > 0 {
            step.left -= 1
            guard let candidate = step.forward ? step.list.advance() : step.list.retreat() else {
                // The list has no further entry: a lone file steps through its folder instead (only on the first try).
                if step.first, let neighbor = folderNeighbor(offset: step.forward ? 1 : -1) {
                    openedAsNext = true
                    pendingStep = step.forward ? 1 : -1
                    open(neighbor, autoplay: step.autoplay)
                    return true
                }
                break
            }
            step.first = false
            if candidate == step.start { break }   // one lap done
            var word = DriveWord.known(FileLook(plain: candidate)), late: DriveAnswer<FileLook>?
            if candidate.isFileURL {
                let answer = DriveQuestions.ask(about: candidate.path) { FileLook.of(candidate) }
                let end = step.waitsUntil ?? Date().addingTimeInterval(answer.patience)
                step.waitsUntil = end
                if let look = answer.now(by: end) {
                    guard look.isThere else { step.skipped.append(candidate); continue }
                    PlaylistMetadata.shared.clearMissing(candidate)
                    word = .known(look)
                } else if isPrepared(candidate) {
                    answer.callOff()   // it is open already and must follow without a gap
                } else {
                    word = .pending(answer)
                    late = answer
                    if status == .ready, !reachedEnd, let url, url.isFileURL {
                        step.film = .init(url: url, list: playlist, place: currentTime, plays: playIsWanted)
                    } else if step.film == nil {
                        step.film = driveWait?.step?.film   // Next pressed again while the first one is still waited for
                    }
                }
            } else if isUnavailableInPlaylist(candidate) {
                step.skipped.append(candidate)
                continue
            }
            PlaylistMetadata.shared.markMissing(step.skipped)
            playlist = step.list
            openedAsNext = true
            pendingStep = step.forward ? 1 : -1
            open(candidate, playlist: playlist, autoplay: step.autoplay, word: word)
            if !step.skipped.isEmpty { flash(symbol: "exclamationmark.triangle", text: Self.skippedText(step.skipped.count), duration: 2.5) }
            if let late {
                driveWait?.step = step
                waitForDrive(late)
            }
            return true
        }
        PlaylistMetadata.shared.markMissing(step.skipped)
        if !step.skipped.isEmpty {
            flash(symbol: "exclamationmark.triangle", text: "Nothing to play: \(step.skipped.count) \(step.skipped.count == 1 ? "file is" : "files are") missing", duration: 2.5)
        }
        return false
    }
}

/// A walk through a playlist for the next entry whose file is there.
struct PlaylistStep {
    var list: Playlist
    /// Where it began: one lap at most.
    let start: URL?
    let forward: Bool
    var autoplay: Bool
    var left: Int
    var first = true
    var skipped: [URL] = []
    /// When the walk stops holding the main thread: one short wait for all its entries together, however many are missing. After that each entry is waited
    /// for in the background.
    var waitsUntil: Date?
    /// What played when Next or Previous was pressed. It goes on when no entry in that direction is there, as it does with a drive that answers at once.
    var film: Film?

    struct Film {
        var url: URL
        var list: Playlist
        var place: Double
        var plays: Bool
    }
}
