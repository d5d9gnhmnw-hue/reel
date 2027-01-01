# Reel features

Every user-visible feature, grouped the way the menus are, with where to find it and its shortcut. Built from
CHANGELOG.md, the live menu tree (`Reel --menus`, 300 items in the nothing-open state) and the shortcut table
(`Reel --shortcuts`, 112 rows), the Settings panes in `Sources/Reel/Views/SettingsView.swift`, and the sources.
"Both engines" means the native engine (AVFoundation) and the extended engine (FFmpeg demux and decode, VideoToolbox
hardware decode where the codec has it). Items that only exist in one engine say so. What has been checked only by
tests or reports and not by eye or ear is listed at the end under "Not verified on real devices".

Shortcuts shown are the defaults. Help ▸ Keyboard Shortcuts (⌘/) lists the live table and lets you change any of them.

## Engines and playback basics

- Automatic engine choice per file; Settings ▸ Video can force one. If AVFoundation refuses a file, cannot show its picture, plays none of its sound or cannot offer every language in it, Reel goes on with the extended engine, at the same place.
- Native engine: MP4, MOV, M4V and friends through AVPlayer (HDR, Dolby Vision, AirPlay; text subtitles inside a file on this Mac are drawn by Reel). Extended engine: MKV, AVI, WebM, MPEG-TS, FLV, WMV, OGV, RM, MXF and more, with VideoToolbox decode for H.264, HEVC, VP9, ProRes and AV1 where the Mac has the hardware, and software decode for the rest.
- Playback Statistics (View ▸ Show Playback Statistics, ⌘1): engine, codec, decode path (hardware or software), delivered, dropped and late frames for both engines (native: counted by a frame meter only while the statistics are being read and the file is playing, dropped checked against the file's picture times and left out where they cannot tell, such as above 100 pictures a second, with pictures the meter could not watch counted apart as not checked; extended: the system renderer), audio underruns (extended; silence that is in the file does not count), audio path, queues, app and system CPU, GPU, memory, thermal state, plus rows for whatever is active (network, rewind buffer, disc, captions, conversion, streaming, projection, music).
- Sleep: a film stands at its place after the Mac wakes and Play goes on; music plays on, and a window that records, streams or casts carries on as before.
- Headphones: when the Bluetooth or headphone-jack device that is playing disconnects and the sound would move to the Mac's speakers, playback pauses and says why. Choosing another output does not pause.
- Screen lock: Settings ▸ Window and Controls ▸ Pause when the screen locks (off at first) pauses a film when the screen locks or is put to sleep or another user takes over. Music, and a window that records, streams, casts or plays to AirPlay, go on.
- Renamed and moved films keep their place, track choices and Library marks: a film renamed or moved on the same disk, or one with the same name and size on another disk or a share (when only one fits; a copy takes the place once; DVD parts are never matched by name).
- Resume where playback stopped (a song starts at its beginning; audiobooks, podcasts and long recordings keep their place), remembered audio and subtitle choices per video, series memory (choices carry to the next episode in a folder), window size and position memory.
- Continue Watching cards on the welcome screen; Open Recent; Dock recents.
- The welcome screen has Open…, Open URL… and Library.
- Chapters on the timeline, hover thumbnails, frame stepping, speed 0.25x to 4x with pitch correction, loop, volume to 200%.
- Media keys and Now Playing (Control Center, AirPods).

## Reel menu: updates and licenses

- Released copies: Check for Updates… (Sparkle; signed updates from the project's GitHub releases), installed only when you press Install, never during a recording, conversion or cast; Settings ▸ Network ▸ Check for updates automatically turns the daily check off. A build without `Resources/updates.conf` filled in has neither.

## File menu

| Item | Shortcut | What it does |
| --- | --- | --- |
| New Window | ⌘N | Another player window. |
| Open… | ⌘O | Files, playlists, CUE sheets, disc images and whole folders, such as a season. A folder of videos or songs opens as one list, chosen here or dropped on a window or the Dock icon; folders and files chosen together make one list; a disc folder opens as a disc. |
| Open URL… | ⇧⌘O | HTTP(S), HLS, internet radio, RTSP, FTP, RTMP, UDP/multicast, SDP; keeps 20 recent addresses (tokens in the Keychain); sign-in sheet; Record in Background button. |
| Open Disc… | none | DVD-Video and Blu-ray (unencrypted only) from a folder, ISO or drive; Audio CD; Video CD and Super Video CD. Open Other ▸ Recent Discs remembers where you stopped. |
| Open Recent ▸ | none | The files you opened lately. |
| Open Other ▸ From Clipboard | none | A file path or web or RTSP address from the clipboard; nothing else is ever run. |
| Open Other ▸ Playlist File… | none | M3U, M3U8, PLS, XSPF (also by double-click or drop). |
| Open Other ▸ Podcast Feed… | none | Subscribe to a podcast feed, play episodes, remembers which ones you finished. |
| Open Other ▸ Browse Network… | ⌥⌘N | Media servers (UPnP/DLNA), Bonjour servers, shares and cameras; mounts SMB, NFS and AFP shares through the system. Nothing is searched until you open it. |
| Open Other ▸ Capture Device… | none | Camera, capture card, microphone, screen or window as a live source. Asks for camera or microphone access only when you open one. |
| Open Other ▸ Recent Discs ▸ | none | The last discs opened, each where you left it. |
| Close | ⌘W | |
| Save Current Frame As… | ⌘S | Full-size PNG, or 10-bit HEIC for HDR sources. Takes the view you are looking at in 360 video. |
| Save Playlist As… | none | The playlist as M3U, M3U8, PLS or XSPF. |
| Convert… | ⌃⌘E | See "Convert and record". |
| Export ▸ Export Clip… | ⇧⌘E | The A-B loop or the part between two bookmarks, copied without re-encoding when it can be. |
| Export ▸ Extract Audio… | none | One sound track, without re-encoding when it can be. |
| Export ▸ Animated GIF… | none | A-B range up to 30 seconds; width and frame rate; made while its own sheet is open, not in Window ▸ Conversions; HDR videos are refused with a sentence. |
| Export ▸ Convert Several Files… / Convert Playlist… | none | Same choices for many files; each can pause and resume. |
| Show in Finder | ⇧⌘R | |
| Media Info | ⌘I | Every stream, bit rates, HDR details (mastering display, light levels, Dolby Vision profile), chapters, tags, cover, programs, which decoder runs; Compare with playback; Copy ▸ Copy as Text; Export as JSON. |
| Edit Details… | none | Title, artist, album, year, track, comment, cover; chapters in MKV and MP4; WAV and AVI tags. Refused with a reason for a file being written, a file on a network volume or a rewind-buffer stream. Several Library files at once. |

## Edit menu

- The standard Undo, Cut, Copy, Paste, Select All; Copy Current Frame (⌥⌘C); Find ▸ Find in Transcript… (⌘F), Find Next (⌘G), Find Previous (⇧⌘G).

## Playback menu

- Play/Pause (Space), skip 10 s (←, →), skip 1 minute (⌥←, ⌥→), Previous/Next Frame (, and .), Go to Time… (⌘J), Go to Live (⌃⌘G, for a live stream kept in the rewind buffer), Chapters ▸ Previous/Next Chapter (⇧⌘←, ⇧⌘→) and the chapter list, Skip Intro, Recap or Credits (K; from chapter names, optional automatic skip in Settings).
- Bookmarks (per video, shown on the timeline): Add (⌘D), Add with Name (⇧⌘D), Next/Previous (⌥⌘→, ⌥⌘←), Remove (⌥⌘B), Export, Remove All.
- Playlist: Previous/Next in Playlist (⌘←, ⌘→), Shuffle, Repeat Off/All/One, and Playlist ▸ Play Next, Add to Queue, Stop After Current, Sort (Name, Natural Episode Order, Duration, Date Added, Shuffle Order, Undo Sort), Clear. The playlist panel (View ▸ Show Playlist, ⇧⌘L) has a search field and drag to reorder.
- Loop (⌘L); A-B Loop: Set Start (⌘[), Set End (⌘]), Clear (⌘\).
- Recording ▸ Keep the Last 30 Seconds of This Stream and Record from 30 Seconds Ago (in-memory pre-roll, 256 MB cap), Stop Background Recordings (those started with Record in Background), Show Last Recording, and Start Recording (⇧R), which saves what is playing from now until you stop it (live streams are copied untouched; copy-protected streams cannot be recorded).
- Speed: Faster (]), Slower ([), Normal (\), fixed steps 0.25x to 4x.
- Sleep Timer: Off, 15, 30, 45, 60, 90 minutes, End of Current Video; At End of Playlist: Do Nothing, Sleep the Mac, Quit Reel (30-second notice with Cancel; it waits for other windows that are playing, for a Chromecast or TV that is playing from Reel, and for recordings).
- Disc submenu: Play Main Title, Choose Title…, Previous/Next Title, Audio and Subtitles for the disc, Angle, Disc Menu, Title Menu, Go Up (the last three turn on when the disc has them; DVD menus draw over the picture with keyboard and mouse control).
- Stream to Network… (starts only when you press Start; includes a TV (DLNA) tab), Cast to Chromecast…, AirPlay submenu (status, Choose AirPlay Destination… ⌥⌘A, Convert for AirPlay…).
- While the Chromecast or TV is paused the stream waits for it (also for anyone watching the same stream in a browser), and a finished stream stays up as long as the receiver is in it. While sending, the window waits at the end of its file instead of opening the next one (a Chromecast goes on through the playlist by itself).

## Video menu

- Video Adjustments… (⌥⌘V): brightness, contrast, saturation, hue, gamma, sharpen, denoise, deband on a Metal stage, HDR-safe, remembered per video; Apply Adjustments (⌃⌘B); Reset Adjustments. Zero cost while everything is neutral. On Dolby Vision with an HDR10 or HLG picture underneath, that picture is adjusted and Dolby Vision is off while a slider is set.
- Rotate Right/Left (⌃⌘→, ⌃⌘←), Flip Horizontal (⌃⌘H), Flip Vertical (⌃⌘V), Crop (None, 16:9, 4:3, 1.85:1, 2.39:1, 1:1, Remove Black Bars), Reset Rotation, Flips and Crop.
- Deinterlace: Automatic, On, Off, Bwdif (best), Yadif (faster).
- Projection: Flat, 360°, 180°, Cubemap, Fisheye 180°, Little Planet; 3D Layout (Not 3D, Side-by-Side, Top and Bottom, Two Views for spatial MV-HEVC video); 3D View (Left Eye, Right Eye, Red/Cyan Glasses, Green/Magenta Glasses, Side-by-Side, Top and Bottom, Swap Eyes); Reset View (⌥⌘R); Use Detected Settings. Drag to look around, scroll or pinch to zoom. Settings are remembered per video.
- Video Track and Program choosers (listed when a file has several real picture tracks or a broadcast has several programs); Quality for an HLS stream with several qualities.

## Audio menu

- Volume Up/Down (↑, ↓), Mute (M), Next Audio Track (A).
- Night Mode, Dialogue Boost (surround sound only).
- Equalizer… (⌥⌘E): 10 bands, preamp, 12 presets, your own presets; Use Equalizer.
- Normalize Volume (reads loudness tags or measures); Settings sets the target.
- Stereo Mode: Stereo, Mono, Left Only, Right Only, Swap Left and Right (also on surround pairs).
- Audio Effects: Compressor (Gentle, Dialogue, Strong, Tight, or your own numbers), Stereo Widener, Headphone Crossfeed, Karaoke (Center Cut), Reset. All off by default; both engines.
- Output Device (System Default or a listed device; Reel never changes the Mac's own default), Pass Through to Receiver (Dolby Digital and Digital Plus only, and only when a connected device lists them).
- Audio Delay: Earlier (⌥[), Later (⌥]), Reset (⌥\); Delay for This Output per device.
- Downmix: Automatic, Stereo, Dolby Surround-Compatible Stereo, Night Downmix (remembered per video).
- Music: Gapless Playback, Crossfade (2 to 12 seconds), Shuffle Whole Albums.
- Spatial audio and multichannel layouts follow the system; DTS and Dolby TrueHD are decoded in Reel (the system has no decoder) and not passed through.

## Subtitles menu

- Off, Next Subtitle Track (S), Load Subtitle File…, Second Subtitle Track (shown at the top or above the main subtitles), Subtitle Delay: Earlier (Z), Later (X), Reset (⇧Z). Larger (⌥=), Smaller (⌥-) and Default Size (⌥0): the same setting as Settings ▸ Subtitle Style; off for picture subtitles and for built-in subtitles that the system draws (films from a server, Picture in Picture, Apple TV).
- Lines that their author put at the top or in the middle are shown there; SRT, ASS, SSA, WebVTT, MicroDVD, MPL2, SubViewer, SAMI (one language at a time) and other files.
- Text and bitmap tracks in the extended engine (SRT, ASS, WebVTT, mov_text, PGS, VobSub, DVB); closed captions CEA-608 (CC1 to CC4, text T1 to T4) and CEA-708 (each service listed with its language) from H.264, HEVC, MPEG-2, AV1, H.266 and DVD recordings, and SCC and MCC files; Teletext level 1 (Latin) subtitle pages decoded by Reel.
- Text Encoding: Automatic detection and a list of about 30 encodings.
- Generate Subtitles… (on-device speech to text), Translate Subtitles… (Apple's Translation framework), Sync Subtitles to Sound… (on-device word matching), each with Save As… and Remove; Export Captions… (SRT or WebVTT, background with Cancel).
- Find Subtitles Online… (OpenSubtitles; needs your own API key; see the privacy notes in README.md).
- Forced subtitles show by themselves when the sound is in your language (Settings switch); the menu says why a track was chosen.
- Transcript panel (View ▸ Show Transcript, ⌥⌘T) with search (⌘F, ⌘G, ⇧⌘G).

## View menu

- Show Playlist (⇧⌘L), Show Transcript (⌥⌘T), Show Lyrics, Show Playback Statistics (⌘1).
- Window sizes: Half (⇧⌘2), Actual (⌘0), Double (⌘2), Fit to Screen (⌘3); framing: Fit to Window (⌥⌘1), Fill Window (⌥⌘2), Zoom In (⌘+), Zoom Out (⌘-), Reset Zoom, Aspect Ratio (Default, 16:9, 4:3, 2.39:1, 1.85:1), Reset Framing (⌥⌘0).
- Float on Top (⌃⌘T), Mini Video Player (⌃⌘M; always-on-top small picture in the video's shape, remembers width and corner), Mini Player and Standard Music Window (music), Picture in Picture (⌃⌘P), Enter Full Screen (F; ⌃⌘F and the Globe key with F work too).
- Right-click or Control-click the picture: Play/Pause, Audio Track, Subtitles, Speed, Aspect Ratio, Full Screen, Picture in Picture, Float on Top, Save and Copy Current Frame, Show Playlist, Playback Statistics, Media Info, Show in Finder.
- Liquid Glass floating controls that fade while playing; LIVE button, buffered band and live dot for live streams; END marker for a file still being written.
- Mouse and trackpad gestures over the picture (listed under Edit Shortcuts in Help ▸ Keyboard Shortcuts; configured in Settings ▸ Gestures).

## Window, Library and Music

- Window ▸ Library (⌃⌘L): folders you add, grid and list view with sortable columns, smart folders (Unwatched, In Progress, Recently Added, Videos, Music, 4K and Up and HDR, and your own rules), search, watched marks (also by hand: Mark as Watched and Mark as Unwatched in the right-click menu, for one or many files), drag to the playlist, Show in Finder, remove without touching the file, offline folders that come back with the disk, pause and stop of a scan. Discs stay one item.
- Music: songs get a Now Playing page (cover, tags, format line, lyrics from .lrc or tags), gapless and optional crossfade, CUE sheets as track lists, album order for a folder, Audiobooks remember their own speed, Audio CD as an album, Mini Player and Standard Music Window, volume leveling by song or album tag.
- Window ▸ Minimize (⌘M), Zoom, Bring All to Front. Window ▸ Conversions shows progress, time left, speed, Cancel and Show in Finder for every conversion.

## Xelp Streaming

- Window ▸ Xelp Streaming (⇧⌘P), also under File ▸ Open Other and the Xelp button of the start page: the films and shows of a Plex media server you have access to. You sign in with your own web browser; Reel finds your servers and connects by itself, at home first.
- Watch: the film or episode you stopped last, ready for Return; the others you started; what is new since your last visit.
- A library is a wall of posters in four sizes. The menu's Arrange sorts it (also by quality) and narrows it to what is unwatched or in progress and to 4K, 1080p, 720p or SD. A film that the server has in several versions counts for each of them, a show for what its episodes are there in. Space gives a quick look, the arrow keys go on, Return opens.
- A film's page: Play or Resume, From the Beginning, what the file is and what this Mac does with it, the versions the server has. A show's page: all episodes in one list, opened at the next one.
- The Xelp menu: Open Xelp Streaming, Look, Open, Open in New Window, Play, Start from Beginning, Mark as Watched and Unwatched, Arrange, Load Again (⌘R), Search. View ▸ Show Sidebar (⌃⌘S).
- Films play as the original file in the same player as everything else, with its subtitles, chapters, statistics and picture in picture. Places and watched marks go to the server, later if it was away.
- Drag films and episodes into a player window or its playlist.
- Help ▸ Check This Server… (there once you have signed in) tests the connection and gives you a text without names, titles, addresses or passwords. Settings ▸ Xelp Streaming has the account, the server and what is stored on this Mac.

## Help menu

- Reel Help (⌘?; the main things Reel does and where they are in the menus), What's New in Reel, Keyboard Shortcuts (⌘/; editable, conflicts reported, import and export), Acknowledgments (every bundled library with its license text), HDR Test Pattern (four bands at 100, 203, 1,000 and 4,000 nits), Show Log (live, searchable, export with secrets removed), Copy Diagnostic Report (no file names), Install Command Line Tool… (sets up the `reel` command).

## Settings (⌘,)

A sidebar with four groups.

- General: Playback (Resuming: resume, Continue Watching; Skipping: skip interval, intros and credits; Next Episode: auto-advance, queue next episodes, remember audio and subtitle choices, series memory; Discs: Open a DVD at); Window and Controls (remember size, several files as one playlist, pause when minimized, pause when the screen locks, statistics, interface HDR brightness, controls hide delay); Gestures.
- Picture and Sound: Video (Video Adjustments for every video, forget saved adjustments; Decoding: engine, hardware decoding, macOS Dolby Vision decoder for MKV); Audio (stereo mode, equalizer, audio effects, downmix, Night Mode, Dialogue Boost, preferred audio language, normalize volume and target, volume leveling source, output device, Dolby Digital pass-through); Music (gapless, crossfade, shuffle whole albums, audiobook speed).
- Subtitles: Subtitles (load matching files, preferred languages, forced-subtitle rule, closed-caption own style, look for captions in streams); Subtitle Style (text size, color, background, position; the second track's position, size and color); Online Subtitles (your OpenSubtitles API key, user name and password in the Keychain).
- Files and Network: Convert and Record (recordings folder, live streams saved as, stop after, new file every, notification on finish); Network (buffering, reconnect, system proxy, rewind buffer, forget saved logins, clear stream history, updates in released copies).

## Convert and record

- Convert presets: Keep Quality (container change only), Apple HEVC, Apple H.264, Smaller 1080p, Smaller 720p, ProRes, and audio only (AAC, Apple Lossless, FLAC, MP3, Opus, copy). VideoToolbox hardware encoders; HDR stays HDR for HEVC, tone-mapped for H.264.
- Options: cut by A-B loop or typed times, choose sound and subtitle tracks, burn a subtitle in, language filter, deinterlace choice, rate limit, Video Adjustments applied, closed-caption sidecar when captions would be lost, verification after writing, pause and resume, notification when done.
- Record: live streams are copied untouched to TS or MKV (of several programs or qualities only the one shown), network streams can stop after time or size and split into parts (a camera or screen: the time limit only), record in the background, record from 30 seconds ago.
- Stream to Network and Cast reuse the same encoder reports; the statistics panel shows the encoder (media engine or CPU).

## Command-line options

Reel accepts `--start-time`, `--stop-time`, `--fullscreen`, `--volume`, `--rate`, `--audio-track`, `--subtitle-track`, `--subtitle-file`, `--mute`, `--audio-delay`, `--subtitle-delay`, `--aspect`, `--crop`, `--rotate`, `--deinterlace`, `--no-video`, `--no-audio`, `--loop`, `--repeat`, `--shuffle` and `--random`, `--play-and-exit`, `--paused`, `--no-resume`, `--always-on-top`, `--window-size`, `--enqueue`, `--new-window`, `--help` and `--version`; a lone `-` reads a list of paths from standard input. An unknown option prints one sentence and exits with an error. `Reel --launch-plan [options] FILE` prints what a command line would do without opening anything.

## Automation

- Shortcuts app: 13 actions (Open File or Address, Play or Pause, Seek to Time, Skip Forward, Skip Back, Next, Previous, Set Volume, Set Playback Speed, Take Snapshot, Get Now Playing, Add to Playlist, Toggle Full Screen). They act on the front player window and say so when nothing is open.
- AppleScript: a dictionary for Script Editor (play, pause, stop, seek, step, next, previous, snapshot, open an address; read or set volume, speed, position, full screen, mini player, audio track, subtitle track).
- reel:// links: `reel://open?file=…|url=…[&t=…]` and `reel://play?…`, with strict checks: only media files and playlists open, and only from Movies, Music, Desktop, Documents, Downloads, Public, Shared, other disks and folders you opened files from; hidden folders, the Library folder, ftp addresses and addresses with a login are refused.
- Services: "Open in Reel" for selected files and text.
- Handoff and Spotlight: the video you are watching, local files only (README.md, Privacy, says how to turn it off).
- Quick Look: Finder thumbnails and space-bar preview for MKV, WebM, AVI, TS, OGV and similar formats the system cannot show.
- `Reel --control-report` prints what each of these accepts and refuses, and the Playback Statistics panel counts commands received and refused.

## Diagnostics you can run

`--probe`, `--decode-test`, `--frames`, `--thumbnail`, `--save-frame`, `--info-report [--json]`, `--hdr-report`, `--hdr-ui-report`, `--displays`, `--hardware-report`, `--corpus-report`, `--stress`, `--menus`, `--shortcuts`, `--accessibility-dump` (optional; accessibility is not a requirement), `--snapshot`, `--control-report`, `--launch-plan`, `--diagnostic-report`, `--log-test`, `--log-bench`, `--audio-stage-report`, `--audio-passthrough-report`, `--network-report`, `--shift-report`, `--follow-report`, `--disc-info`, `--disc-report`, `--stream-test`, `--convert`, `--convert-report`, `--export-gif`, `--record`, `--captions`, `--teletext-report`, `--export-captions`, `--music-formats`, `--music-info`, `--projection-test`, `--spatial-report`, `--projection-stress`, `--spatial-stress`, `--scale-bench`, `--video-adjust-report`. The README says what each prints. `tools/smoke.sh` runs one real path per feature group.

## Decided against

- Remote control (web or JSON remote, VLC-style telnet or HTTP interface): it needs a standing network listener, which Reel does not have. Reel opens a listener only for Stream to Network, only after you press Start.
- SAP/multicast stream announcements: also a standing multicast listener. UPnP/DLNA and Bonjour browsing exist and run only when you open Browse Network.
- DTS and Dolby TrueHD pass-through to a receiver: macOS has no decoder for them and the output stream needs a device that lists an encoded format; none here does. Reel decodes them itself. Dolby Digital and Digital Plus pass-through exists.
- Blu-ray menus (HDMV and BD-J): Reel opens a playlist directly; the disc menu item says "choose a title". DVD menus work.
- Encrypted discs (CSS, AACS, BD+): no decryption library is bundled; a protected disc is refused in plain words.
- Skins, Lua extensions and add-ons, audio visualizers, wall and puzzle and other novelty effects, video wallpaper, toolbar customization, YouTube page scraping.
- Network protocols this FFmpeg build lacks: SRT, SFTP, RIST and DASH manifests. The Open URL sheet and `--network-report` say so instead of failing quietly.

## Not verified on real devices

Checked only by tests, reports and numbers, on a 1080p SDR display and without listening.

- [ ] HDR look on an XDR display: video highlights, the Interface HDR brightness setting, the slider thumb and the glass buttons, the HDR Test Pattern bands.
- [ ] 3D and spatial modes: red/cyan and green/magenta glasses, side by side, Little Planet, MV-HEVC from a real iPhone or Vision Pro file, 360 and 180 video from a real camera.
- [ ] By ear: equalizer, normalization, stereo modes, audio effects (compressor, widener, crossfeed, karaoke), Night Mode, Dialogue Boost, gapless and crossfade between songs, spatial audio on speakers and AirPods, surround channel order over HDMI.
- [ ] A real disc drive with a DVD, Blu-ray, Audio CD and Video CD; DVD menus with a real disc; multi-angle titles.
- [ ] A real receiver for Dolby Digital pass-through.
- [ ] Xelp Streaming with many kinds of servers: a friend's server over the internet, Plex's relay, a server with tens of thousands of titles. Tests use a simulated server.
- [ ] A real Chromecast, a real DLNA TV, a real AirPlay target (Apple TV, HomePod), including Convert for AirPlay.
- [ ] A real camera, capture card, microphone and screen capture (macOS asks for access the first time).
- [ ] Shortcuts app: that the 13 actions are discovered and run from a shortcut.
- [ ] Live AppleScript from Script Editor against the running app (the dictionary and the command code are tested; a live session has not been run).
- [ ] Quick Look in Finder (thumbnails and space-bar preview for MKV and friends), Services menu entry, Handoff to another device, Spotlight.
- [ ] Real sleep and real quit at the end of a playlist (Sleep Timer ▸ At End of Playlist); tests use stand-ins.
- [ ] Find Subtitles Online with your own OpenSubtitles key; nothing was ever tested against the real service.
- [ ] Generate, Translate and Sync Subtitles for languages whose on-device models are not installed (the system may ask to download them; Reel never downloads language data itself).
- [ ] Mouse and trackpad gestures, the three-finger swipe, media keys and the Control Center card.
