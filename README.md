# Reel

A free video and music player for Apple silicon Macs with macOS 27, built with SwiftUI and AppKit. It keeps Apple's media stack
in charge of everything that stack does well and fills the gaps with FFmpeg, without leaving AVFoundation's
rendering path. The goal is VLC's range of features with hardware decoding and the system's own look, and
without skins, add-ons or novelty effects. It is free software (GPL-3.0-or-later), made as a hobby for family and
friends: it is not sold, not sandboxed, not notarized by Apple, and comes with no warranty.

- **Native engine** (`NativeEngine`): MP4, MOV and M4V with H.264, HEVC, ProRes, AAC, Dolby Digital, ALAC, FLAC,
  MP3 and similar play through `AVPlayer`: AirPlay, HDR and Dolby Vision, hardware decoding and system
  subtitles as in QuickTime Player.
- **Extended engine** (`HybridEngine`): MKV, AVI, WebM, MPEG-TS, FLV, WMV, OGV, RM, MXF and more are demuxed by
  libavformat and decoded by libavcodec, through VideoToolbox whenever the codec has a hardware decoder (H.264,
  HEVC, VP9, ProRes, AV1 on M3 and later) and in software otherwise (MPEG-4 Part 2, MPEG-2, VC-1, WMV, FLV1,
  Theora, dav1d for AV1 on Macs without the hardware). Frames become `CVPixelBuffer`s shown by
  `AVSampleBufferDisplayLayer`; audio is decoded to PCM (surround layouts kept) for
  `AVSampleBufferAudioRenderer`; an `AVSampleBufferRenderSynchronizer` owns the clock.

The engine is chosen per file (`EngineSelector`) and can be forced in Settings. If AVFoundation refuses a file,
Reel retries with the extended engine.

## Install

You need a Mac with Apple silicon (M1 or later) and macOS 27.

1. From the [Releases page](https://github.com/d5d9gnhmnw-hue/reel/releases/latest), download `Reel.dmg`, open it and drag Reel to Applications.
2. Open Reel. It is signed with the project's own certificate, not through an Apple developer account, so macOS
   refuses the first time and says it cannot check the app. Press Done.
3. Open **System Settings ▸ Privacy & Security**, scroll down to Security, press **Open Anyway** next to the line
   about Reel, and confirm with your password or Touch ID.

This is needed once. It means that Apple has not looked at the app: install it only if you trust where you got it.
`SHA256SUMS` in each release lists the checksums of the files (`shasum -a 256 Reel.dmg`).

## Updates

A released copy of Reel can update itself. Once a day, while Reel is open, it asks github.com whether there is a newer
version, and **Reel ▸ Check for Updates…** asks at once. GitHub sees your internet address and the names and versions of
Reel and of Sparkle, the updater; no information about your Mac or your files is sent. Nothing is installed until you
press Install, updates must carry the project's signature, and Reel does not restart while it is recording,
converting or casting. **Settings ▸ Network ▸ Check for updates automatically** turns the daily question off.

Reel can update itself only from where you put it: a copy started from the disk image or from the Downloads folder says so
and stays as it is. After an update macOS may ask once for each login or key Reel saved in the Keychain whether the new
version may read it; **Always Allow** is the answer that lasts until the next update.

A copy you build yourself has no updater and asks nothing, unless you fill in `Resources/updates.conf`.

## Requirements

- To run: macOS 27.0 or later on Apple silicon (Package.swift sets `.macOS(.v27)`).
- To build: Xcode with the macOS 27 SDK (the scripts pick `/Applications/Xcode*.app` when `xcodebuild` is not already selected), python3, and Homebrew packages `ffmpeg`, `libdvdread`, `libdvdnav`, `libbluray` and `libudfread` (`brew install ffmpeg libdvdread libdvdnav libbluray libudfread`; override the locations with `FFMPEG_PREFIX` and `DISC_PREFIX`). Releases use Reel's own FFmpeg, version 9.0.3 with one patch: `tools/ffmpeg/build.sh --download` builds it into `Vendor/ffmpeg` in about a minute (it needs `brew install openssl@4` and the libraries that come with Homebrew's `ffmpeg`), and every later build uses it. Without it the Homebrew `ffmpeg` is used, and `build-app.sh` has to be told that this is meant: `REEL_ANY_FFMPEG=1 ./build-app.sh`. The FFmpeg libraries and libbluray are copied into the app bundle, so the built app does not need Homebrew. Library versions are not pinned: a much newer Homebrew FFmpeg may need
  changes, and a library that `tools/licenses/libraries.tsv` does not name stops the build.
- Fixtures for the tests and the smoke script are made with the Homebrew `ffmpeg` command (nothing is downloaded).

## Features

[docs/FEATURES.md](docs/FEATURES.md) lists every feature by menu with its shortcut, what was decided against, and a
list of what has not been checked on real devices (by eye, by ear, or with hardware). In short:

- Playback: both engines, hardware decode shown in Playback Statistics, HDR10, HLG and Dolby Vision, chapters, bookmarks, A-B loop, speed with pitch correction, sleep timer, skip intro and credits, resume and per-video and per-series memory, picture in picture, mini video player, float on top.
- Video menu: adjustments on a Metal stage (HDR-safe), rotate, flip, crop, deinterlace modes, 360 and 180 degree projection, side-by-side and top-and-bottom 3D, spatial MV-HEVC video with both eyes.
- Audio: 10-band equalizer, volume normalization, stereo modes, audio effects, downmix modes, output device choice, Dolby Digital pass-through, per-output delay, music with covers, tags, lyrics, CUE sheets, gapless and crossfade.
- Subtitles: text and bitmap tracks, a second track, text-encoding detection, closed captions (CEA-608 and CEA-708), Teletext level 1, SCC and MCC files, online search with your own OpenSubtitles key, and on-device Generate, Translate and Sync.
- Sources: files, folders, playlists (M3U, PLS, XSPF), web video and HLS, internet radio, RTSP, FTP, RTMP, UDP, podcasts, a network browser (UPnP/DLNA, Bonjour, SMB/NFS/AFP mounts), DVD-Video and Blu-ray from unencrypted folders, images and drives, Audio CD, Video CD, camera, capture card, microphone and screen capture, a rewind buffer for live streams.
- Output: Convert (VideoToolbox encoders), Export Clip, Extract Audio, animated GIF, Record, Stream to Network, Cast to Chromecast, send to a DLNA TV, AirPlay.
- Xelp Streaming: the films and shows of your own Plex media server, or of a friend's, in a native window: a wall of posters that can be sorted and narrowed (4K, 1080p, 720p, SD), a Watch page that opens with what you stopped last, film and show pages, search, and every film played as the original file, never converted by the server.
- Library with smart folders, Media Info with JSON export, Edit Details for tags and chapters, a shortcut editor, a log window and a diagnostic report.
- Automation: command-line options, Shortcuts actions, AppleScript, `reel://` links, a Services entry, Handoff, Spotlight and Quick Look for formats the system cannot show.

## HDR

Reel plays HDR10 (PQ), HLG and Dolby Vision video in both engines:

- **Native engine**: AVFoundation decodes and renders HDR and Dolby Vision (all
  profiles) in MP4/MOV exactly as QuickTime Player does — EDR on HDR displays,
  tone-mapped on SDR ones.
- **Extended engine**: 10-bit frames stay 10-bit (P010 pixel buffers, from
  VideoToolbox or software) and carry the transfer function, primaries, matrix,
  ST 2086 mastering-display and CTA-861.3 light-level metadata as CoreVideo
  attachments, so `AVSampleBufferDisplayLayer` applies the same system tone
  mapping and EDR path as AVPlayer. Tags come from the bitstream (SPS/OBU), from
  the container when the codec has none (VP9 in WebM), or from the first decoded
  keyframe when the container is silent (many MKVs). Dolby Vision profiles 5 and 8
  in MKV files go to the system's Dolby Vision decoder. Where that decoder is off
  (Settings ▸ Video) or cannot take the file, profile 8 plays through its
  HDR10/HLG base layer, and profile 5 (no compatible base layer) is flagged in
  Playback Statistics, because its colors need Dolby's processing.

**Brightness.** An HDR file always plays at the display's full HDR range, and an SDR file
stays SDR. Both video layers ask the display for its full range (`preferredDynamicRange =
.high`, which is also what AVPlayerLayer and AVSampleBufferDisplayLayer start with), and
the display uses it only for frames tagged PQ or HLG. Reel never lowers that request: an
earlier version set `.automatic` for HDR files and `.standard` for files it did not
recognize as HDR, which held highlights back or tone-mapped them to SDR.

Playback Statistics (⌘1) shows the dynamic range, the metadata in play, and what the
display is delivering right now ("highlights up to 4.0× SDR white"). If it says the
display is SDR, turn on High Dynamic Range for that display in System Settings ▸ Displays.

**Checking your display.** Help ▸ HDR Test Pattern opens four bands at 100, 203 (SDR white), 1,000 and
4,000 nits, drawn through the same 10-bit PQ path as the extended engine. A live reading shows the display
Reel is on, its HDR range, what it is delivering now, and one plain sentence on whether HDR is working. On an
HDR display the two right bands are clearly brighter than the window. **Copy Report** puts a plain-text report
(Reel and macOS versions, every screen's headroom, Low Power Mode, thermal state, the playing file's HDR line) on the
clipboard; `Reel --hdr-report` prints the same report in Terminal.

```bash
Reel --frames Fixtures/hdr10-pq.mkv 1     # attachments and format-description extensions of the first frame
Reel --decode-test Fixtures/hlg.mkv 3     # prints an "hdr:" line with format, metadata and source
Reel --displays                          # each screen's HDR capability as the system reports it
```

## Security notes

Media files are hostile input. Reel keeps the blast radius small:

- FFmpeg only gets the protocols a source legitimately needs: local files may use
  `file`, `crypto` and `data`; streams may use HTTP(S), RTSP/RTP, RTMP, TCP/UDP —
  never `file`, `concat` or `subfile`. Each scheme has its own allow list (Open URL and `--network-report` say which protocols a build cannot open). A playlist fetched from a server cannot
  read the disk, and a playlist on disk cannot phone home.
- Network opens and reads time out after 8, 20 or 30 s (Settings ▸ Network ▸ Buffering), run off the main thread, and are
  interruptible: closing the window or opening another file cancels a stalled
  connect immediately.
- Decoder output is bounds-checked before allocation (frame and subtitle bitmap
  dimensions, cue counts), timestamps are clamped before integer conversion, and
  every FFmpeg context is released on failure paths.
- Corrupted, truncated and bit-flipped variants of every fixture run through the
  probe and playback paths in CI-style fuzzing (`tools/fuzz.py`).
- Hardened runtime is on for every build (Developer ID, the local identity and
  ad hoc). The bundled FFmpeg libraries are signed first, then the app;
  `tools/check-bundle.sh` runs at the end of `build-app.sh` and fails the
  build if the runtime flag, signatures, install names, privacy manifest or
  version keys are wrong. Three entitlements are set (`Resources/Reel.entitlements`):
  `com.apple.security.cs.disable-library-validation` (tested without it, dyld
  refuses the libraries, "different Team IDs", even when every one is signed
  with the same self-signed identity, because that identity has no Team ID),
  and `com.apple.security.device.camera` and `com.apple.security.device.audio-input`,
  which the hardened runtime needs before the system will ask for camera or
  microphone access at all. They do nothing until you open a capture
  device: File > Open Other > Capture Device asks (with the usage strings in `Info.plist`)
  the first time, and nothing else in Reel touches either device. No JIT,
  unsigned-memory or DYLD exceptions are used. Playback > Stream to Network
  listens only after you start a stream, only on the chosen address.
  `Resources/PrivacyInfo.xcprivacy` declares no tracking, no collected data and
  the required-reason APIs actually used (UserDefaults, system uptime clock).
- Not yet: App Sandbox. It is compatible with the design but needs
  security-scoped bookmarks for the folder-playlist and auto-subtitle
  features, which read neighboring files the user never picked directly.

## Keyboard

The common keys; Help > Keyboard Shortcuts (⌘/) lists the live table, `Reel --shortcuts` prints it, and any shortcut can be changed there.

| Key | Action |
| --- | --- |
| Space | Play / Pause |
| ← / → | Skip back / forward (interval in Settings) |
| ⌥← / ⌥→ | ±1 minute |
| , / . | Previous / next frame |
| [ / ] / \ | Slower / faster / normal speed |
| ↑ / ↓ / M | Volume up / down / mute |
| A / S | Next audio / subtitle track |
| F, ⌃⌘F or Globe F | Full screen |
| ⌘I | Media Info |
| ⌘L | Loop |
| ⌘← / ⌘→ | Previous / next in playlist |
| ⇧⌘← / ⇧⌘→ | Previous / next chapter |
| ⌘D | Add bookmark |
| ⌘J | Go to time |
| ⌘0 / ⇧⌘2 / ⌘2 / ⌘3 | Actual / half / double size / fit to screen |
| ⌃⌘P | Picture in Picture |
| ⌘1 | Playback Statistics overlay |
| ⌥⌘E | Equalizer |
| ⌥⌘V | Video Adjustments |
| ⌃⌘L | Library |

## Building, testing and shipping

```bash
./build-app.sh            # Reel.app with the FFmpeg dylibs bundled and signed (./build-app.sh debug for a debug build)
swift build               # debug build for development; `swift build --build-tests` builds the tests
./test.sh                 # the XCTest suite: most tests in parallel, those that can use the hardware video encoder one at a time (REEL_TEST_WORKERS sets the process count, REEL_TEST_SERIAL=1 runs all one by one)
./test.sh --filter NAME   # one class or test
tools/smoke.sh            # one real end-to-end path per feature group, with PASS / FAIL / SKIP lines (see below)
tools/stress.sh 90 2      # random-action soaks: seconds per soak, soaks at a time; prints one row per soak and exits 0 only if all pass
tools/check-litter.sh     # proves tests and debug flags leave no preference files or temp items behind (prints CLEAN)
tools/make-fixtures.sh    # Fixtures/ with sample files in every format (other tools/make-*.sh|py scripts make the caption, disc, projection, music and broken-file fixtures)
tools/ship.sh [minor|major]   # tests, version bump, dist/Reel.dmg and dist/Reel.zip, installs to /Applications unless Reel is running
./package.sh              # builds the release app and writes dist/Reel.dmg, dist/Reel.zip and SHA256SUMS (--skip-tests skips the test run)
tools/publish.sh          # prepares a release from dist/ and shows what would go out; --yes uploads it with gh, --check compares the public files
tools/library-sources.sh  # lists the source of the GPL and LGPL libraries (--download fetches it)
```

Every change that ships gets a plain-language line under `## Unreleased` in `CHANGELOG.md` (starting `- Added:`,
`- Changed:` or `- Fixed:`). `tools/ship.sh` bumps the version in `Resources/Info.plist`, dates that section and
packages. Help > What's New in Reel shows the list.

### Smoke script

`tools/smoke.sh` builds if needed, makes small fixtures with ffmpeg in a private temp folder, starts loopback
stubs (`tools/smoke-stub.py`, 127.0.0.1 only), and runs the app's own headless flags for each group: both engines
with the decode path stated, HDR tags, seek, text, bitmap, closed-caption and Teletext subtitles, playlists, Media
Info JSON, Convert to HEVC, Export Clip, GIF, Extract Audio, Record from a loopback stream, the live rewind
buffer, an HLS ladder, Stream to Network (and that its port is closed afterwards), DVD, Blu-ray and Audio CD
reads, 360 degree projection, spatial video, command-line options, the refusals of `reel://` links, the shortcut
table. (The accessibility dump runs only with REEL_ACCESSIBILITY_TESTS=1.) Groups with no headless entry point (second subtitle, audio effects, Library
scan, DLNA and Chromecast, Video CD, HLS Quality, AppleScript) run their XCTest classes. Each command has a time
limit; the output is one line per step and a last line, `SMOKE PASS n/n` (exit 0) or `SMOKE FAIL`. `--light` leaves
out the long steps, `--only REGEX` runs some, `--list` names them. It uses only the isolated debug flags, so
your settings are never read or changed.

## Diagnostics to check these claims with

Every one of these runs without a window (or renders its own) and uses throwaway settings, never yours.

```bash
Reel --probe FILE                          # streams, chapters, which engine is chosen
Reel --decode-test FILE [SECONDS]          # plays without a window; prints delivered/dropped frames, decode path (hardware or software), HDR line, seek result, CPU
Reel --frames FILE N                       # CoreVideo attachments of the first frames
Reel --hdr-report [FILE]                   # displays, HDR headroom, Low Power Mode, thermal state
Reel --displays                            # each screen's HDR capability
Reel --hardware-report [DIR] [--only TEXT] # decodes a generated sample of every codec and profile; table of hardware vs software, CPU, dropped frames
Reel --corpus-report DIR                   # plays every file of a broken-file corpus (tools/make-broken-corpus.py) in its own process
Reel --stress FILE... [--seconds N] [--seed S]   # seeded random-action soak with a watchdog
Reel --menus                               # the real main menu: item, shortcut, enabled, reason
Reel --shortcuts                           # the Keyboard Shortcuts table as the app builds it
Reel --accessibility-dump [FILE]           # optional: accessibility tree of every scene; exits 1 on any finding (accessibility is not a requirement)
Reel --snapshot DIR [FILE]                 # renders the real windows to PNGs
Reel --info-report FILE [--json]           # Media Info as text or as the JSON export
Reel --convert-report IN --preset NAME     # the conversion plan without writing anything (--convert converts and verifies)
Reel --record URL --out DIR --for S        # records a stream and prints bytes, seconds, reconnects
Reel --network-report URL [--seconds N]    # allow-list decision, timeouts, then opens the address and reports
Reel --shift-report URL / --follow-report FILE   # live rewind buffer / a file still being written
Reel --disc-info PATH / --disc-report PATH # a DVD or Blu-ray / an Audio CD or Video CD
Reel --stream-test FILE [--encode]         # Stream to Network on a random loopback port, fetches it, prints speed and CPU
Reel --captions FILE / --teletext-report FILE / --export-captions FILE OUT
Reel --audio-stage-report / --audio-passthrough-report
Reel --projection-test FILE / --spatial-report FILE
Reel --projection-stress FILE / --spatial-stress FILE   # switching view modes and eyes, paused and playing, with wakeups and CPU
Reel --scale-bench FILE [--tracks N] [--chapter-file F] [--phases n] [--label L] [--files real]  # long playlist, 500 chapters and a 100,000-line log under load; n = the playlist panel at N tracks (REEL_BENCH_STEPS picks steps; `playing` plays the file while the list restarts ten times)
Reel --control-report                      # what Shortcuts, AppleScript, links, Services and Handoff accept and refuse
Reel --launch-plan [options] FILE          # what a command line would do
Reel --diagnostic-report / --log-test / --log-bench
```

Playback Statistics (View > Show Playback Statistics, ⌘1, or on by default in Settings) shows the same facts live:
engine, codec, decoder path with a hardware or software badge, output pixel format, delivered and dropped frames
per second, audio path, queue depths, plus app CPU, system CPU, GPU, memory and thermal state.
Both engines report dropped and late pictures. The extended engine reads the system renderer's own
dropped count. The system gives the native engine's player no such counter for a local file (its access log is
empty), so while somebody is reading the statistics and the file is playing, a frame meter is attached to the playing item
and notes every picture the player produces. A picture is "dropped" only when the file's own sample table has it between
two pictures that were shown, so a variable frame rate file's long gaps are not losses; "late" is a picture noticed more
than half a picture (or the polling delay, if longer) after its time. Where nothing can be known there is no dropped
figure: a file with more than 100 pictures a second, or one whose track gives no picture times. No picture is called dropped at
speeds above 1×. A picture that came and went while Reel's own timer was held up may or may not have been shown: it is
not called lost, and the panel counts it apart ("not checked"), which happens on an overloaded Mac. A freeze of more than
a second is not counted at all. The meter is
removed when the panel closes, the window is minimized or hidden, playback pauses or the file changes (and by itself a few
seconds after the last read), so the counts cover only the time somebody was looking. The extended engine also shows "Audio
underruns": how many times, and for how many seconds, the media clock ran past the end of the last sound handed to the
audio renderer while the file has sound there (pauses, seeks, buffering and silence that is in the file, such as a sound
track that starts late, ends early or has a gap, do not count). The idle-restart measurement
(`--scale-bench ... --phases n` with `REEL_BENCH_STEPS=playing`), `--hardware-report` and `--decode-test` print them.

## Privacy

Reel has no account of its own, no analytics and no crash reporter. Apart from the daily update check of a released copy
([Updates](#updates) above; it can be turned off), nothing is sent anywhere unless you ask for something that needs
the network. If you do not sign in to Xelp Streaming, none of its connections exist.

What goes on the network, and when:

- Opening a web, HLS, RTSP, FTP, RTMP or UDP address, a podcast feed or a network server: Reel connects to that address and to nothing else. Redirects are limited to the same kind of protocol; a playlist fetched from a server can never read your disk.
- Browse Network: only after you open it, Reel sends one UPnP/SSDP search on the local network and browses Bonjour service types for media and file servers (macOS asks for Local Network access the first time). Mounting a share uses the system, which asks for the sign-in; Reel never sees that password.
- Cast to Chromecast: while the sheet is open Reel browses Bonjour for Chromecasts and connects to the one you choose. Send to a TV (DLNA) sends only when you press Send.
- Stream to Network: a small HTTP server on the address you choose, with a random token, only after you press Start, closed when you stop or quit.
- Find Subtitles Online: only when you have entered your own OpenSubtitles API key. It talks to `api.opensubtitles.com` over HTTPS and sends a fingerprint of the file and a title taken from its name; the sheet says so before the first search, and downloading also needs your account.
- Xelp Streaming, signing in: your own web browser opens Plex's sign-in page (`app.plex.tv`); Reel never sees the password. Reel asks `plex.tv` and `clients.plex.tv` whether you are done, and for the list of your servers: when you sign in, when you first open the window, when a sign-in was refused, and at most once a minute while a server that you are using cannot be reached. Sent along: a random number made on this Mac for this purpose, "Reel" and its version, "macOS" and its version, and the device name "Reel on a Mac". Never the name of your computer.
- Xelp Streaming, your server: while its window is open or one of its titles plays, Reel connects to your server for titles, pictures and films, and tells it what you play, where you stopped and what you mark. Plex's relay is used only if the server cannot be reached any other way. Reel prefers encrypted connections; without encryption it connects only inside your home network and only after you allow it for that server. The names Plex gives to servers (`plex.direct`) contain the server's address in your home network and are looked up at your name server; that is how Plex builds them.
- Someone who runs the server you use can see what you play there.
- Looking for closed captions inside a network stream opens a second connection to the same address; it is off by default.
- Generate, Translate and Sync Subtitles use Apple's on-device speech and translation frameworks. Reel sends nothing; the system itself may offer to download language data.
- Camera, microphone and screen capture ask macOS for permission only when you open that device.

What is stored, and where:

- Settings, saved positions, per-video choices (tracks, delays, adjustments, projection), bookmarks and recents are in Reel's preferences (UserDefaults) and macOS's recent-documents list.
- The Library's lists, smart folders and history are in `~/Library/Application Support/<Reel bundle id>/Library`; poster images and the Continue Watching cache are in `~/Library/Caches/<Reel bundle id>`. Generated and downloaded subtitles are saved in Reel's own folder under Application Support, never beside your video.
- Recordings go to `~/Movies/Reel` unless you pick another folder in Settings (Convert and Record); a conversion is saved where you choose in its save panel. The live rewind buffer is in the system temp folder (`ReelTimeShift`), private to the run and removed when you stop or quit.
- Xelp Streaming: titles and posters you have seen are in Reel's caches folder, private to your user account and left out of backups; what could not be passed on to the server yet is in a small file under Application Support. Neither holds a sign-in or an address. The certificate that names your server (its `plex.direct` name) is kept in the caches folder too, and where macOS brings windows back, Reel's preferences keep the last windows with the server's name and what was searched for. Signing out removes all of it; Settings can clear the titles and posters at any time.
- Keychain items (generic passwords): `local.reel.plex` (your Xelp Streaming sign-in; removed when you sign out), `local.reel.network` (server logins you ticked Remember for, and the addresses of private podcasts), `local.reel.network.tokens` (the secret part of recent stream and private podcast addresses, so the saved lists hold no secrets) and `local.reel.app.opensubtitles` (your OpenSubtitles key and login). Settings has Forget Saved Logins and Clear Stream History; the OpenSubtitles pane has Remove All.
- The title, path and place of the local video you are watching are offered to macOS for Handoff (your own devices) and Spotlight; `defaults write local.reel.app donateActivity -bool false` turns this off. Open Recent ▸ Clear Menu also asks macOS to forget what it kept of them.
- Logs hide logins and secret query values in addresses; Export Log leaves file names out unless you include them; Copy Diagnostic Report contains no file names.
- The headless flags and the tests use an in-memory settings store and private temp folders, so they never read or change the above.

Reel is independent and not made or supported by Plex.

## Known limits

- Xelp Streaming plays films, shows and home videos. Music, photos and live TV of a server are not shown, a film that the server could only send converted is not played, and the users of a Plex Home cannot be switched.
- Live network streams carry no caption channels unless "Look for closed captions in streams" is on, and then only for what a second connection to the same address returns.
- Teletext: level 1 pages in Latin text only; no ARIB captions.
- Blu-ray menus (HDMV and BD-J) are not supported; DVD menus are. Encrypted discs are refused; no decryption library is bundled. Multi-angle switching is built but untested on real data.
- DTS and Dolby TrueHD are decoded but cannot be passed through to a receiver. Dolby Digital and Digital Plus pass-through exists and has never been heard through a real receiver.
- This FFmpeg build has no SRT, SFTP, RIST or DASH manifest support; Reel says so when asked to open one.
- Record and Stream to Network copy packets, so Video Adjustments sliders cannot apply to a copied stream (Convert applies them).
- Dolby Vision profile 5 plays in the native engine, and from MKV through the system's Dolby Vision decoder; it is flagged in the statistics when that decoder is off or cannot take the file.
- No App Sandbox. It would need security-scoped bookmarks for the folder-playlist and automatic-subtitle features.
- HDR output, 3D glasses and everything judged by ear have had little or no checking on real equipment (see the list at the end of docs/FEATURES.md).
- Chained Ogg files: a seek reads from the start of the chain (not measured on very long chains).

## Layout

```
Sources/CFFmpeg            Clang module over FFmpeg + tiny C shim
Sources/CDisc              libdvdread / libdvdnav / libbluray bridge
Sources/Reel/Engine        PlaybackEngine protocol, NativeEngine, HybridEngine, EngineSelector, audio stage, projection, discs
Sources/Reel/Engine/FFmpeg Demuxer, MediaProbe, Video/Audio/SubtitleDecoder, queues
Sources/Reel/Player        PlayerModel (per window), PlayerWindowController, Now Playing, PiP
Sources/Reel/Views         SwiftUI: controls, scrubber, subtitles, welcome, info, settings
Sources/Reel/App           Menu bar commands, WindowManager
Sources/Reel/{Captions,Export,Library,Live,Metadata,Music,Network,Optical,Shift,Stream,Integration,CommandLine,Diagnostics}   feature groups
Sources/Reel/Debug         --probe / --decode-test / --snapshot / the other headless reports
Sources/ReelPreview, ReelThumbnail   Quick Look extensions; Sources/QuickLookPoster shared poster code
Resources/AppIcon.icon     Icon Composer document (layers + icon.json); actool compiles it in build-app.sh
docs/FEATURES.md           the feature inventory
tools/                     fixtures, ship, stress, smoke, check scripts
```

## App icon

`Resources/AppIcon.icon` is an Icon Composer document in the macOS 27 Liquid Glass
language: a strip of white glass film crossing a night-blue tile at an angle and
running off both edges, with three frames lit in cyan, blue and violet. Tinted and Clear
appearances get their own gray levels, so the film stays the brightest shape.
`build-app.sh` compiles it with `actool` into `Assets.car` plus a flattened
`AppIcon.icns`. Earlier designs are kept in `tools/icon/archive/`.

- `tools/icon/make-icon.py` generates the document from named geometry and colors
  (edit the constants at the top, then rerun).
- `tools/icon/review.sh check | one OUT.png | zoom OUT.png | board …` validates it and
  renders all six appearances, true 16–256 px sizes and a Dock row beside Apple's apps.
- `tools/make-icns.sh` refreshes `Resources/AppIcon.icns` and
  `Resources/Icon/AppIcon-1024.png` from the document.

## Building it yourself

`./build-app.sh` is enough; with no certificate it signs ad hoc, which is fine on the Mac that built it. For a signature
that stays the same from build to build (so that camera, microphone and disk permissions are kept), run
`tools/make-signing-identity.sh` once: it makes a certificate in its own keychain and writes that keychain's password to
`.signing-password`, a private file that is never published. `REEL_SIGNING_PASSWORD` can be used instead.

## License

Reel is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License,
version 3 or (at your option) any later version. It comes without any warranty. See [LICENSE](LICENSE).

The app contains FFmpeg (built with its GPL parts), x264, x265, libdvdread, libdvdnav, libbluray and other libraries,
each under its own license; **Help ▸ Acknowledgments** shows them with their license texts, as does
`tools/licenses/libraries.tsv`. Sparkle, which installs updates, is under the MIT license (`Vendor/Sparkle/LICENSE`).
Each release comes with Reel's complete source; the exact sources of the GPL and LGPL libraries are offered in the
releases named `libraries-DATE`. Reel holds no decryption code and does not open protected discs.
