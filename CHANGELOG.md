# Reel changelog

## Unreleased

## 2.0.10 — 2027-01-01

- Fixed: In MP4, M4V and MOV files, turning on Night Mode, Dialogue Boost, the equalizer, Statistics (⌘1), a 360-degree view or a volume above 100% no longer makes the film jump seconds away or stop for a moment.
- Fixed: Videos that do not say which colors they use now look the same in the window, in saved frames and in previews. Their greens and grays were off in MKV, AVI and TS files.
- Fixed: Interlaced MP4 and MOV files, such as camcorder videos, no longer show comb-like edges around moving things.
- Fixed: Videos whose pixel shape is stored only in the file, such as some VP9, AV1 and ProRes videos, are no longer shown too narrow. A turned video with such pixels has the right shape too.
- Fixed: Remove Black Bars now takes the bars off right up to the picture, and also finds narrow ones.
- Changed: Loud scenes that are made louder (Normalize Volume, volume above 100%) are turned down for a moment instead of being distorted.
- Fixed: Subtitle lines that their author put at the top or in the middle of the picture are shown there, also when burned in with Convert or GIF.
- Fixed: In an MP4 that was cut without converting, the second subtitle track, the transcript, translation and Sync Subtitles use the right times.
- Changed: In such cut files Reel now draws the subtitles itself, so size, color, place and delay from Settings apply.
- Added: SRT files with text before the first number or without numbers can be opened, and MPL2 subtitle files that end in .txt.
- Fixed: A SAMI subtitle file with two languages shows one of them and offers the other as its own entry.
- Fixed: Subtitles over an upright phone video have smaller letters, so that lines do not break into many rows.
- Fixed: A chosen sound or subtitle track stays the same track when Reel changes its playback engine during a film.
- Fixed: Using one set of picture sliders for every video no longer erases the sliders a film had of its own. They come back when you turn that off.
- Fixed: Turning the picture sliders for every video off and on in Settings with no film open no longer resets them.
- Fixed: Dragging an equalizer slider no longer stops the film again and again, and a song begins with its equalizer setting already applied.
- Fixed: Swap and the other stereo modes now handle the back speakers of 7.1 sound in MP4 and MOV files.
- Fixed: Convert and Export Clip keep the day and time of filming, the names of sound and subtitle tracks and the 360-degree mark.
- Changed: The place where a video was filmed is no longer copied into converted files, and Reel says so before converting.
- Added: When the original video ends early, the finished conversion says how much of it could be read.
- Added: A cut without re-encoding says how much earlier than asked it begins, before you export and when it is done.
- Fixed: A GIF now begins with the picture that was on screen at the start time you chose.
- Fixed: The player window can no longer be dragged down to a tiny size once a video is showing.
- Fixed: A picture adjustment made right before pausing now shows in the paused picture.
- Fixed: Small preview and library pictures no longer have a faded line at the edge.
- Fixed: Jumping in a TV recording (TS file) on a slow server no longer makes Reel read the film again from its beginning, which could take very long.
- Fixed: An A-B loop stays in place after Edit Details.
- Fixed: Commands that cannot do anything are now off for a video that failed to open, and Next Chapter is off in the last chapter.
- Fixed: Forget Saved Logins now asks first when you are signed in to your server.
- Fixed: Turning on "Shuffle plays whole albums" in Settings now applies to the list that is playing.
- Changed: The next-episode switches in Settings are gray while remembering choices per video is off, and several explanations there now say exactly what happens.
- Changed: Statistics shows late pictures only for files Reel plays with its own engine. Delivered and dropped pictures are shown for both.
- Fixed: The diagnostic report now lists changed sound, subtitle, network and recording settings.

## 2.0.9 — 2026-12-31

- Changed: Text subtitles inside an MP4 are now drawn by Reel: they stay above the control bar and follow your size, color, place and delay settings.
- Fixed: Reel no longer chooses an empty "Forced" subtitle track in an MP4, so your preferred language or a subtitle file beside the film shows up again.
- Fixed: Picture subtitles (Blu-ray and similar) keep their shape over wide and 4:3 films, also when burned into a converted file, and stay above the control bar.
- Fixed: The next episode takes the same one of two subtitle tracks or files in one language, for example Dialogue and not Signs & Songs.
- Fixed: A subtitle line of an MP4 no longer stays stuck on the picture when subtitles are off.
- Fixed: When a subtitle file or track you chose is gone, Reel no longer shows another one you did not ask for.
- Changed: The subtitle menu of an MP4 lists each track once, with a "Forced" entry only when the track really has forced lines.
- Fixed: Sound and subtitle tracks of the same language in an MP4 are told apart by their names, and Convert keeps these names in an MKV.
- Changed: The captions macOS makes from the sound no longer come on by themselves. Choose them in the Subtitles menu, or set captions to always on in System Settings.
- Fixed: Blu-ray TrueHD sound copied into MKV no longer runs slower than the picture.
- Fixed: Old films with MP3 or MP2 sound are no longer silent in Apple's players when you save them as MP4. The sound is converted to AAC, and the sheet says so.
- Added: Convert says before you start when Apple's players will not show a film's picture in an MP4 or MOV.
- Fixed: When a recording has a gap in its AC-3, E-AC-3, AAC, MP3 or MP2 sound, the sound after the gap stays with the picture in MP4 and MOV.
- Changed: When such a gap was filled with silence, the finished conversion says so.
- Fixed: Subtitle lines that overlap no longer slip later and later in MP4 and MOV, and drawings no longer turn into text.
- Fixed: A recording that lists a sound track with no sound on it can be converted.
- Fixed: Cover art stays cover art when you save an MKV.
- Fixed: Audio Only (Opus) no longer reports a failed check for a good file.
- Fixed: A copied clip no longer begins with a moment without picture.
- Fixed: For Dolby Vision films, Convert names the picture that really remains, and warns before a profile 5 film would get wrong colors in a MOV.

## 2.0.8 — 2026-12-31

- Fixed: Live TV and radio play on after the server pauses for a few seconds. Before, the picture or the sound could stay gone.
- Fixed: Go to Live no longer stalls right away in live streams that arrive in long pieces.
- Fixed: When you catch up to live at a faster speed, playback returns to normal speed.
- Changed: A live broadcast that was playing is retried for about three minutes, enough to sit out a router restart.
- Fixed: A recording of a live source is saved to disk every two seconds, so much less is lost if Reel quits unexpectedly.
- Fixed: At the end of a file that was still being written and has grown since, Play goes on from that place instead of starting over.
- Fixed: Channel names with a comma before quotation marks are shown in full.
- Fixed: When macOS keeps a film's folder closed to Reel, Reel now says so, and Media Info shows why no subtitle files or next episodes were found and where to allow it.
- Changed: The questions macOS asks about your Desktop, Documents, Downloads, external and network drives now say what Reel does there.
- Fixed: Install and Relaunch no longer does nothing while a dialog is open; Reel says what it is waiting for.
- Fixed: On small screens the buttons of Convert, Edit Details and Stream to Network stay in sight.
- Fixed: One damaged saved setting no longer makes Reel forget all your places, track choices or bookmarks.
- Fixed: After your Mac has slept, a film or song from a server goes on without freezing when you press Play or jump.
- Fixed: An MP4 whose server stops answering now reconnects, or says the connection was lost, instead of standing still without a word.
- Fixed: After you close a player window, the media keys control the next one.

## 2.0.7 — 2026-12-30

- Fixed: After a few steps back from the end of a film, Play goes on from the picture you see instead of starting the film over.
- Fixed: A film you stopped with Previous Frame or Next Frame no longer plays by itself when its server or drive comes back.
- Fixed: Holding the Space bar a little too long pauses once, instead of pausing and playing in turn. The same goes for the keys of Mute, Mini Video Player and Full Screen.
- Changed: A film from a server keeps what came last in memory, so another sound track, subtitles on or off and 10 seconds back are usually there in about a second or less instead of after a long wait.
- Changed: With the Normal network cache, a film from a server is now read about 12 seconds ahead (2 before), so a short gap in the network goes unseen.
- Changed: While a film from a server plays, Reel uses more memory: about 50 MB more for a 1080p film, about 130 MB more for a usual 4K film, and up to about 400 MB more for a very large one, such as a copy of a 4K disc.
- Fixed: When a server was away for longer than Reel kept trying, the film stayed stopped. It now goes on by itself when the server is back within 10 minutes, and waits paused if that took more than a minute.
- Fixed: Moving, renaming or deleting many files at once while the Library is open no longer makes Reel stop answering.
- Fixed: A file whose details were edited for several files at once in the Library keeps its place and its watched mark when it is renamed or moved later.
- Changed: The Library remembers what was watched for 20,000 files instead of 5,000, so the oldest watched marks no longer go so soon.
- Changed: Scrolling a large Library stays smooth when everything is selected, and Edit Details opens at once for a film with hundreds of chapters.
- Fixed: In Edit Details, a long message no longer pushes the buttons out of the window.
- Fixed: In Xelp Streaming the wall of films no longer goes dark for a moment before the poster flies to the film's page.
- Fixed: Going back to Watch puts you where you were on the page, not at the top.
- Fixed: A library's wall keeps its place and selection when you look at another page from the sidebar and come back.
- Fixed: Search results are where you left them when you come back from a result.
- Fixed: Posters that stayed gray after the server was away now load by themselves when it answers again.
- Fixed: A film you just started in Reel appears under In Progress, and a show under In Progress once you have finished one of its episodes.
- Fixed: Typing a title that begins with a number or a symbol now selects the right film on the wall.
- Fixed: After you mark a title and it leaves a filtered wall, the arrow keys go on from where it was.
- Changed: Reel remembers how you sorted your films and your shows.
- Changed: A film or show page says the rest appears when your server answers if the server stays silent for a few seconds.
- Fixed: The radio page and the Mini Player now follow the song a station announces, not only the first one.
- Fixed: Ogg and Opus stations now show the title of the song that is playing.
- Changed: A long playlist now comes back after a restart with up to 5,000 entries, at the song you were on.
- Fixed: Pausing in the last moment of a song no longer lets the next song start by itself.
- Fixed: With Normalize Volume on, the next song has its level from the first sound when Reel knows it or can measure it in time.
- Changed: A folder now adds up to 30,000 files (it was 1,000), and Reel says how many were left out beyond that.
- Fixed: After an audiobook, music and films play again at the speed you had before the book.
- Fixed: At speeds other than 1x, the next song no longer starts too early or too late.
- Fixed: Volume, speed or sleep fade changes made just before a song ends now apply to the next song too.
- Fixed: In a small window the song title is no longer cut off.

## 2.0.6 — 2026-12-30

- Fixed: Zoom in a window that plays music no longer quits Reel, and the window can be resized by its edges again.
- Fixed: After a vertical or 4:3 video, or after rotating a video and back, the window returns to the width it had instead of staying small.
- Fixed: Opening a video of a different shape no longer shows black for almost half a second while the window changes size.
- Fixed: An MP4 that resumes where you left off no longer shows its beginning first while the window grows.
- Fixed: While a film file plays in Reel's own player, choosing another built-in subtitle track, turning subtitles off or loading a subtitle file no longer stops picture and sound. On a very slow network drive the new lines can take a few seconds, and the film may still wait. Closed captions still need a short stop.
- Fixed: Pausing right after a skip no longer leaves the paused picture without its subtitle.
- Fixed: After a skip, a subtitle made of pictures (as on Blu-ray) no longer stays on screen under the next one.
- Changed: HEVC and VP9 films start and jump sooner, most of all from a server or a slow drive, and need less memory while they play.
- Changed: Jumps, the return of an A-B loop and a new sound track are faster in H.264 and HEVC films that have long stretches between key pictures.
- Fixed: A jump to a place where the film has no sound (for example after the sound track has ended) no longer waits a second and a half.
- Fixed: The large spinner no longer flashes between one film and the next; it appears only when opening takes a moment.
- Fixed: After a jump, some H.264 films could show a picture from another place in the film.

## 2.0.5 — 2026-12-30

- Fixed: When a screen or window that stands still is streamed, one picture every few seconds no longer comes too early.
- Fixed: When a film is streamed to a TV, its pictures keep their right times also if the file states wrong lengths for them.
- Fixed: Export Clip and Convert keep the picture that stands still at the start and at the end of a screen recording, instead of leaving only sound or making the file too short or too long.
- Fixed: A GIF made from a screen recording is as long as the part you chose, even when nothing moves on the screen.
- Fixed: A clip copied in its original quality ends where you cut it, even when nothing moves on the screen there.
- Added: Reel now tells you when a new clip has no picture for its first moments.
- Fixed: On a TV, the sound stays with the picture after a spot where part of the sound is missing.
- Fixed: When a video is converted for the TV and starts where the picture stands still, that picture is no longer missing.
- Fixed: A damaged video with a wrong time inside no longer leaves the TV waiting for hours without a message.
- Fixed: In MKV, TS and WebM films, Next Frame now shows a new picture with every press, instead of stopping after a few.
- Fixed: Next Frame and Previous Frame move exactly one picture at any frame rate, also in recordings whose pictures come unevenly, and holding the key down counts every press.
- Fixed: Save Frame and Copy Frame give the picture you see, not the one before or after it, in MKV, WebM and TS films, in HDR films and right after pausing.
- Fixed: For recordings made in a web browser, the size shown before converting is sensible, and the film information no longer claims 1,000 pictures a second.
- Fixed: Going to a chapter, or skipping an intro or recap, now shows the first picture of what follows instead of the last picture of the scene before.
- Fixed: In a screen recording that stands still for a while, the window now shows the right picture after a jump and when the motion stops, and playing starts at once.
- Fixed: A film you resume no longer shows its opening picture before it goes to where you left off.

## 2.0.4 — 2026-12-29

- Fixed: In Xelp, a paused film that you take out of Continue Watching stays out, also when you close it afterward.
- Fixed: In Xelp, marking a whole show also covers its episode that was already open when you signed in again.
- Fixed: In Xelp, an episode played from search no longer opens over something else you started in the meantime.
- Fixed: In Xelp, when the quality of only some shows could be read, the wall now says so below the posters.
- Fixed: The buttons on the start page are no longer cut off beside a playlist panel that was dragged wide.
- Fixed: In live broadcasts whose subtitles come separately from the picture, the subtitles now show while Pause and Rewind Live Streams is on, from the moment you choose them.
- Fixed: Recording a network playback that has an end (RTSP) now stops by itself instead of recording it over and over. A few seconds of its beginning may be there twice.
- Fixed: A recording of a live stream now goes on sooner after a connection is lost and the first try to reconnect fails.
- Fixed: A recording of a screen, a window or a camera now ends and is saved when sharing is stopped or the camera is unplugged.
- Fixed: In some web films the last subtitle lines of each part were missing.
- Fixed: Some recordings whose picture stands still for a long time showed a length that was far too short.
- Fixed: When a place in a film cannot be read, the second or translated subtitles now show the lines that could be read and say that some are missing. If the drive was only away for a moment, they are complete.
- Fixed: Live captions no longer stop after a very long time of watching.
- Fixed: Converting a broadcast recording with two channels could fail for the second one.

## 2.0.3 — 2026-12-29

- Added: The menu Xelp has an item that opens the Xelp Streaming window.
- Changed: When the quality of titles cannot be read from your server, the message now says what to do.
- Fixed: Subtitles of web films that come in small pieces now show at the right moment. In some films they came 10 seconds too early, in others about one second.
- Fixed: Translating or showing a second subtitle of such a web stream now includes the lines from the very beginning.
- Fixed: In web films, the subtitles are there at once after a jump. Before, they could stay away for a minute or more.
- Fixed: When a web film breaks off while you hold the knob on the timeline or jump to another place, it goes on at the place you chose.
- Fixed: Web addresses that carry a password or a key are no longer kept in a system list on your Mac after a film was played.
- Fixed: In the list of keyboard shortcuts, the Play command of the menu Xelp is no longer called Play or Pause.
- Fixed: An episode played from the Xelp search now shows the name of its show in the player.
- Fixed: Load Again now asks again for the quality of titles after a reading that failed.
- Fixed: In Xelp, Mark as Watched and Mark as Unwatched are no longer undone by an older playing position that had not reached your server yet, also when you close a paused film right after marking it or mark a whole show.
- Fixed: In Xelp, Reel no longer stops responding for a moment while it saves positions that your server has not received yet on a slow disk.

## 2.0.2 — 2026-12-28

- Added: A Xelp library can be sorted by quality, and each poster then says its own: 4K, 1080p, 720p or SD.
- Added: A Xelp library can be narrowed to one quality, also together with Unwatched or In Progress. A film in several versions counts for each of them, a show for what its episodes have.
- Changed: The titles and years under the posters of Xelp Streaming follow the interface brightness you chose. Until now they stayed quiet.
- Fixed: Some HDR films from a server were called SDR in the controls and in Media Information, though they played in HDR. They now say HDR10, HLG or Dolby Vision, like the same file on disk.
- Fixed: A paused film that you mark as watched or unwatched no longer comes back into Continue Watching when a report of its place was just on its way to the server.
- Fixed: Marking a film as watched on the Watch page no longer reads a whole library that you have not opened.
- Fixed: A film's page gives an upright video its proper size. A phone video of 1080 by 1920 was called 4K.

## 2.0.1 — 2026-12-27

- Changed: The Xelp button is always on the start page. If you are not signed in yet, it opens the sign-in page.
- Fixed: In the smallest window the start page shows its buttons in two rows, so that every name can be read in full.

## 2.0.0 — 2026-12-27

- Added: Xelp Streaming. Sign in with your Plex account and play the films and shows of your own media server, or of a friend's, in a window made for the Mac.
- Added: Every film is played as the original file, in HDR10 and Dolby Vision where it has them, and decoded by this Mac's hardware where it can. The server is never asked to convert.
- Added: A library opens as a wall of posters in four sizes, sorted and narrowed the way you like. What you saw last time is there at once, also while the server sleeps.
- Added: Watch opens with the film or episode you stopped last, so that Return goes on with it. Below it are the others you started and what is new since your last visit.
- Added: A film's page says what the file is, what this Mac does with it, and lets you pick another version when your server has several.
- Added: Press Space on a poster for a quick look, and use the arrow keys to go on to the next one.
- Added: A show is one list of all its episodes, opened at the next one. Your choice of language and subtitles stays from one episode to the next.
- Added: Films go on where you left them, on this Mac or on another device. What you watched while the server was away is passed on later.
- Added: Chapters, Skip Intro, Skip Credits and subtitles come along from your library.
- Added: Search answers with the first letter, also while the server sleeps, and then asks the server.
- Added: Drag films and episodes from your server into a player window or its playlist.
- Added: You sign in with your own web browser, so Reel never sees your password. The sign-in is kept in the Keychain, and signing out removes it.
- Added: Reel finds your server by itself and prefers your home network. It connects without encryption only at home, and only after you allow it for that server.
- Added: Once you have signed in, Check This Server in the Help menu tests the connection and gives you a text to send on, without names, titles, addresses or passwords.

## 1.1.1 — 2026-12-26

- Fixed: When a drive or USB stick drops off for a moment, the film goes on by itself where it was once the drive is back. If that takes longer than a minute, or the headphones are unplugged or the sleep timer runs out meanwhile, it waits there without sound until you press Play.
- Fixed: TV channels and live broadcasts no longer end when their server is busy or missing for a few seconds. Reel tries again and goes on.
- Fixed: Try Again goes on where the film stopped, also when resuming is switched off, and keeps its loop and subtitles.
- Fixed: The next film in a playlist gets a few more seconds when its server is busy. If only that film cannot be opened, it is skipped and the list goes on. If the server does not answer at all, the list stays at that film and Play goes on with it.
- Fixed: A web page or an empty file opened as a video is recognized at once, not after half a minute with a message about a lost connection.
- Fixed: Stations and streams that were playing are tried again when their server says for a moment that they are not there.
- Fixed: One failed read from a drive or network share no longer ends the playback of TS recordings and some MP4 files.
- Fixed: The message that a connection dropped and resumed only appears once the stream really goes on.
- Fixed: When a web server stumbles and Reel reconnects, your A-B loop, translated subtitles, subtitle file, chosen tracks, picture quality, picture shape and subtitle delay now stay.
- Fixed: An episode from a web server is no longer skipped when the server drops out in the middle; Reel reconnects and goes on at your place.
- Fixed: A video that breaks off while it plays keeps its place and says why, instead of being skipped for the next one in the list.
- Fixed: Options given on the command line no longer undo what you changed since when a film reconnects.
- Fixed: Your preferred or remembered subtitles now also show when a slow drive or server answers late.
- Fixed: Translating or syncing the subtitles inside a web film now says so when the connection is lost, instead of stopping early as if it were complete.
- Fixed: A film from a streaming address (HLS) is no longer taken for finished when its server is away for a moment; Reel waits, reconnects and keeps your place.
- Fixed: A live HLS broadcast goes on after its server was busy or away for some seconds.
- Fixed: Convert waits for a web server that is briefly away, and says so when parts of the film could not be loaded instead of just "Done".
- Fixed: Recording a film from a streaming address waits out short outages, and says when the connection was lost or parts are missing.
- Fixed: When a stream is lost before anything was recorded, Reel now says so and no longer claims that something was saved.
- Fixed: When a drive or network share fails for a moment, generated, translated, synced and second subtitles are no longer cut off there and kept as if they were complete.
- Fixed: A translation that finishes while the drive with the film is disconnected is now kept for the next time you open the film.
- Fixed: Films on a disk or network drive that is slow to wake now show up in Continue Watching and Recent once it answers.
- Fixed: Films on a disk plugged in while the start screen is showing now appear there.
- Fixed: A Library folder whose disk comes back is read again, so its films are no longer left marked missing.
- Fixed: Play in the Library no longer calls a film missing when its disk is connected again.
- Fixed: A disk disconnected while the Library is reading it no longer drops films from the list.
- Fixed: Pausing a Library scan and then disconnecting its disk no longer leaves the next scan stuck on "Looking".
- Fixed: Renaming or moving the folder while a conversion or GIF is being saved into it no longer loses the finished file or leaves a hidden file behind.
- Fixed: A drive that is unplugged during a conversion no longer keeps a hidden unfinished file for good; Reel removes it the next time it writes there or starts.
- Fixed: When the file to be replaced is locked, the new file is saved under the next free name instead of being thrown away, and the Conversions window says which.
- Fixed: Saving a GIF no longer replaces a file that appeared under the same name while the GIF was being made.
- Fixed: A subtitle download that turns out to be a web page or an empty file is no longer saved and called done.
- Fixed: Opening many discs one after the other no longer leaves connections to Reel's disc check open.
- Fixed: Recordings of slides and lectures in the TS format, where the picture stands still for a long time, are no longer taken for two recordings joined together and shown too short.
- Fixed: Recordings that were taken for joined ones by mistake are measured once more, so their length is right after the update.

## 1.1.0 — 2026-12-26

- Added: The Sync Subtitles to Sound window can download the language it needs.
- Fixed: Copies made with Keep Quality from many MKV films no longer show their first pictures at the wrong moment, and films without sound are no longer reported as too short.
- Fixed: One damaged picture in the middle of a film no longer ends a conversion or an animated GIF. The damaged part is left out.
- Fixed: Damaged Dolby Digital sound no longer ends a conversion.
- Fixed: Lossless 7.1 sound keeps all its channels when a film is copied to MP4 or MOV. Before, the side channels were mixed into the back ones.
- Fixed: Films with teletext, closed captions or disc sound that MKV cannot hold can now be copied to MKV. Those subtitles are left out, and the sound becomes FLAC.
- Fixed: TV with teletext can now be recorded to MKV. The teletext is left out.
- Fixed: Films with FLAC or Opus sound can now be copied to MOV. The sound is converted, because MOV cannot hold it.
- Fixed: A conversion always checks again whether a film is interlaced, so combed pictures no longer end up in the new file.
- Fixed: Converting a bare H.264 file no longer gives a film that is over at once, and an animated GIF can be made from one.
- Fixed: A subtitle line stored in the wrong order no longer ends a copy.
- Changed: The Quality slider is off for AAC, MP3 and Opus, where it never had an effect.
- Fixed: A damaged spot in a film no longer makes Normalize Volume turn the whole film down, and no longer silences one side of the sound while the equalizer is on.
- Fixed: Starting Edit Details for several files no longer freezes Reel while a drive is asleep or not answering.
- Fixed: A network drive that does not answer no longer holds up the pictures of films on other drives in the Library.
- Fixed: A podcast episode finished after Reel was closed and opened again is now marked as played.
- Fixed: In surround films with an unusual channel order, Dialogue Boost and the other sound settings now work on the right channels.
- Fixed: When the subtitle file you chose is gone from a slow drive, Reel now shows the one beside the video in your language, or the next one if that cannot be read.
- Fixed: Start in the stream sheet no longer streams a frozen picture after screen sharing has ended or a device has failed.
- Fixed: A subtitle track carried over from the last episode no longer shows on top of a subtitle file.
- Fixed: Refusing access to a camera or microphone no longer leaves an empty window behind.
- Fixed: Restore Default for a shortcut now asks first when another command uses that key.
- Fixed: The aspect ratio and crop commands such as 16:9 can now be given keyboard shortcuts.
- Fixed: A shortcut file that cannot be read is no longer called too large.
- Fixed: While Convert Several Files reads the files, the Conversions window shows it with a Cancel button, and Quit asks before dropping them.
- Fixed: Cancel in the Capture Device window while macOS asks about access no longer opens the device afterward.

## 1.0.14 — 2026-12-25

- Fixed: A web server that comes back for a moment and fails again while you jump in a film no longer counts as the end of the film.
- Fixed: When the connection to a web server breaks at a bad moment, a recording in the TS format no longer starts over from its beginning.
- Fixed: A film started with options such as a start time no longer jumps back there after a picture adjustment or a reconnect, and the options no longer carry over to something you open yourself.
- Fixed: A remembered subtitle file on a sleeping or unreachable drive no longer freezes the window.
- Fixed: Closing a film no longer waits for a slow Bluetooth or AirPlay speaker.
- Fixed: A Reel link or Handoff that cannot be opened now says why.
- Fixed: The timeline no longer stops updating when playback changes over while you drag it.
- Fixed: The welcome screen no longer flashes up over a film when you first adjust its picture.
- Fixed: Previous and Next use much less processor time in very large folders.
- Fixed: A link with a start time no longer says it resumed somewhere else first.
- Fixed: A camera opened after a film no longer shows that film's subtitles or rotation, and subtitle work stops when you remove the last film from the playlist.
- Fixed: Sound you turn on after starting a film from the command line without sound stays on when you adjust the picture.
- Fixed: Recording a network stream now waits up to two minutes for a server, camera or router that is restarting, instead of giving up after a few seconds.
- Fixed: A recording of an IP camera now goes on when the camera restarts.
- Fixed: Streaming or casting a film whose drive is disconnected now says so, instead of ending as if the film were over, and one damaged spot no longer ends the stream.
- Fixed: A film streamed from this Mac no longer skips ahead after the Mac has been asleep.
- Fixed: Streaming or casting a screen or window now works also while nothing on it changes, and stops when sharing is ended.

## 1.0.13 — 2026-12-24

- Changed: Reel now comes with its own build of FFmpeg, version 9.0.3, and with OpenSSL 4. FFmpeg 9.0.3 brings many corrections for damaged and unusual files.
- Fixed: When a web server fails while you jump in a film, Reel reconnects and goes on where you wanted to be. Before, it could take this for the end of the film, forget your place, and open the next one.
- Fixed: When a network drive stops answering, Reel says so and keeps your place. Before, some drives' answers counted as the end of the film.
- Fixed: Films that should show only the forced subtitles sometimes showed the full ones.
- Fixed: A web address with a manipulated stream list can no longer fill the memory of your Mac. Reel stops reading such a list and says that it cannot play it.
- Fixed: A web server's cookies are no longer passed on to other servers that its stream leads to.
- Fixed: Some live streams took more and more memory the longer they played. They no longer do.
- Fixed: A song from a web server that does not say how long it is ends at its end. Before, it could start over.

## 1.0.12 — 2026-12-24

- Changed: With Interface HDR brightness on, titles, file names, messages, and the labels in Settings are now as bright as the brightest symbols. Secondary text stays quieter.

## 1.0.11 — 2026-12-24

- Fixed: A DVD folder or disc whose main index file is cut short or cannot be read now plays from the copy that every DVD brings along. Reel refused such a disc before.
- Fixed: Opening a damaged disc no longer makes macOS show a problem report for Reel while Reel is still running.
- Fixed: Opening a Blu-ray folder or disc image never loads anything into Reel that is not part of the app. Copy-protected discs are refused as before.
- Fixed: Secure (https) streams rely only on what comes with Reel and macOS, whatever else is installed on the Mac.
- Fixed: A device on your network could freeze Reel or make it use gigabytes of memory by sending an oversized picture to Browse Network. Such pictures are now left out.
- Fixed: A song or film with a gigantic picture or cover inside no longer makes Reel use gigabytes of memory in the Library, Media Info, or Edit Details. Ordinary covers look the same.
- Fixed: One device on your network can no longer take every connection of a stream or a cast and keep your TV or other viewers out.
- Fixed: When Reel looks for TVs and media libraries on your network, a device can no longer send it on to another address.
- Fixed: Recordings and saved pictures of a video or station whose title begins with a dot are no longer hidden files.
- Fixed: A recording with a very long title in Korean, or with many accents, starts now. Its file name is shortened.
- Fixed: A recording is never written to another place through a link that leads nowhere, and a finished conversion is no longer lost when its name belongs to such a link.
- Changed: Bookmarks exported as a spreadsheet file keep names that begin with =, +, - or @ as plain text, with an apostrophe in front.

## 1.0.10 — 2026-12-24

- Fixed: Choosing a recent stream whose address holds a secret, such as a token, no longer freezes the window while macOS asks whether Reel may read it. Reel now asks only when you open the stream, not when you cancel.
- Fixed: Choosing or refreshing a private podcast no longer freezes the window while macOS asks whether Reel may read its address. Once you allow it, Reel does not ask again until you quit.
- Fixed: After you refuse a saved server login, the sign-in window no longer asks macOS for it a second time.
- Fixed: Open URL and From Clipboard no longer freeze the window when the clipboard is slow, for example when the address was copied on an iPhone.
- Fixed: Browse Network no longer freezes when a mounted share's server is asleep or gone, and a share you just connected to opens even when another one does not answer.

## 1.0.9 — 2026-12-23

- Added: A line under Interface HDR brightness in Settings says how bright your display draws the interface right now. The same number is in the playback statistics.
- Added: Playback pauses when Bluetooth or wired headphones disconnect and the sound would move to the Mac's speakers.
- Added: Reel remembers your place, your audio and subtitle choices and the Library's watched marks when a film is renamed or moved.
- Added: Settings ▸ Window and Controls has a new switch, Pause when the screen locks (off at first). It pauses a film when the screen is locked or put to sleep, or another user takes over the Mac.
- Added: File ▸ Open and the Open button on the welcome window now take whole folders, such as a season. Folders and files chosen together play as one list; a folder chosen with a playlist file opens beside it.
- Added: A Library button on the welcome window.
- Added: Mark as Watched and Mark as Unwatched in the Library's right-click menu, for one file or many.
- Added: Larger, Smaller and Default Size in the Subtitles menu (Option-equals, Option-minus and Option-zero) for subtitles that are hard to read from the sofa.
- Added: Reel Help says how to make Reel the player for a kind of file.
- Changed: Subtle, Bright and Maximum are always exactly what you chose. They no longer fade in with the controls, and Low Power Mode, Reduce Motion, Reduce Transparency and Increase Contrast no longer switch them off.
- Changed: Dropping a folder together with files now plays all of them, not only the files.
- Changed: A film now stays paused after the Mac wakes from sleep; press Play to go on. Music carries on as before, and so does a window that records, streams to other devices or casts.
- Fixed: The interface was only brighter than white while a film was playing. Every window now asks the display for its HDR range by itself, so the brightness you chose is there all the time, with or without a film.
- Fixed: Settings, What's New, Media Info, Edit Details, Acknowledgments and the HDR Test Pattern ignored the Interface HDR setting. They follow it now.
- Fixed: Buttons, switches, pop-up menus, sliders, text fields and many symbols stayed at normal white next to bright text. They have the brightness you chose now.
- Fixed: Open URL, the sign-in for servers, the title question for discs and all other questions and messages of Reel stayed at normal white. They have the brightness you chose now.
- Fixed: The titles of windows stayed at normal white. They are as bright as the rest of the window now. Menus, tooltips, open and save panels, scroll bars, the three window buttons and the update window are not drawn by Reel and stay as they are.
- Fixed: Opening a film could freeze the window for up to ten seconds while Time Machine was backing up.
- Fixed: The welcome window no longer cuts off its text, recent files and Continue Watching cards when it is very narrow or low.
- Fixed: Opening or dropping a very large folder, such as a whole disk, no longer keeps Reel searching it to the end.
- Fixed: Some damaged files with a wrong time in them never ended. They end now, and the next one starts.
- Fixed: A song you skipped no longer starts in the middle the next time; audiobooks, podcasts and long recordings still keep their place.
- Fixed: Songs no longer appear under Continue Watching or push the places of films out of the list.
- Fixed: Shuffle with whole albums no longer holds up the window when the music is on a network share that is slow or gone.
- Fixed: The following episodes are queued, and Next and Previous work, for videos on a network share.
- Fixed: Jumping around in a video whose subtitle track has only a few lines reads far less from the drive.
- Fixed: Stepping forward at the end of a video no longer moves the time past its length.
- Fixed: A Mac that slept during the 30-second notice no longer goes to sleep or quits Reel after you wake it.
- Fixed: Remove All Bookmarks and Load Subtitle File no longer act on the next video when one ends while you are still answering.
- Fixed: Playing from a saved playlist no longer drops the files of a disk that is not connected.
- Fixed: Recording a TV channel or other stream that offers several qualities now saves only the one you are watching, instead of all of them in one large file that often opened with the smallest picture.
- Fixed: Recording a broadcast that carries several programs now saves only the one you are watching, with its own sound and subtitles.
- Fixed: Converting, Export Clip and saved recordings of such streams and broadcasts no longer copy the sound of the other qualities or programs, which could make a short file claim to be over an hour long.
- Fixed: Two camera or screen recordings started in the same second no longer get the same name, which could delete one of them.
- Fixed: Reel no longer quits unexpectedly when a camera or screen recording cannot be started.
- Fixed: When a stream sent straight to this Mac cannot be recorded while it plays, Reel now says why in plain words, and says it once.
- Fixed: Stream to Network now stops and says so when this Mac's network address changes, instead of showing an address nobody can reach and keeping the Mac awake.
- Fixed: Automatic deinterlacing and closed captions now go by the program you are converting, not by the first one in the file.
- Fixed: With the sleep timer set to End of Current Video, or with Stop After Current, a download that stopped arriving no longer makes Reel forget your place in the film.
- Fixed: With Always native chosen in Settings, a film with a second language that the system player does not offer now stays with the system player.
- Fixed: Quitting while a recording was still waiting to be saved could lose it when another file had taken its name.
- Fixed: A film whose download had stopped no longer starts at the beginning when you press Play after the Mac has slept or the sound output has changed.
- Fixed: A recording or download you watch while it is still being written is no longer taken as finished when the Mac wakes or is busy. Before, Reel forgot your place or opened the next film.
- Fixed: Repeating a section, saving your place, scrubbing and waiting for a slow disk or server keep working when the Mac's clock is set back.

## 1.0.8 — 2026-12-23

- Added: HDV camcorder files (.m2t) appear in the Library, in folders and as the next file.
- Added: The "Can't Play" card has a Try Again button that asks for the same film, folder, playlist or station again, and for web addresses it offers Open URL.
- Added: A folder of videos or songs can be dropped on a window or the Dock icon and plays as one list.
- Added: Opening a file that is only in the cloud shows "Downloading from the cloud" while you wait.
- Added: The help tag of Stop Background Recordings says what is being recorded and since when.
- Added: When Reel finds an update while a film plays, one short message says so. Before, only the title of a menu item changed, so whoever always quits with Command-Q never heard of it.
- Added: A copy of Reel started from the disk image or from the Downloads folder says that it cannot update itself there and what to do.
- Added: Help, Reel Help opens a window with the main things Reel does, where they are in the menus and their keys. Before, macOS only said that no help was available.
- Changed: If a video still plays without a picture after a moment, Reel switches to its other way of playing by itself, at the same place.
- Changed: The Library and folders no longer list MIDI files as songs, because Reel cannot play them, and opening one says so instead of calling the file damaged.
- Changed: Screens with more than 4096 x 2304 pixels (a 24-inch iMac, 5K and 6K displays, a 4K display turned upright, some MacBook Pro settings) are recorded as HEVC, which the Mac's video chip can write at every screen size. Above 4096 pixels across, H.264 was left to the processor, which hardly keeps up.
- Changed: Settings now says that a paused live stream keeps loading until you close it.
- Fixed: Many downloaded MP4 and MOV films played their sound with a black picture (HEVC and H.264 in a form the system player cannot show). They now play with their picture.
- Fixed: Old QuickTime movies (Animation, Cinepak, Sorenson 3, PNG and JPEG 2000) no longer stay black.
- Fixed: MP4 films with MP3 or MP2 sound played without any sound. The sound is there now and appears in the Audio menu.
- Fixed: Some MP4 films with two languages played both at the same time, or listed only one of them. Reel plays one, and the Audio menu lists every language.
- Fixed: A film converted to MP4 or MOV from an MKV with several languages plays one language, and lists all of its languages and subtitles.
- Fixed: DVD subtitles inside an MP4 are listed and shown, and so are the text subtitles beside them.
- Fixed: Raw video files from security cameras and similar devices (.h264, .264, .265, .hevc) were reported as damaged. They play, and the timeline works. A jump far into a long one takes a while, because Reel has to read up to that place; the window says so.
- Fixed: WebM and MKV recordings without a stored length (made in a browser, or cut off by a crash) had a timeline that did nothing. Reel now finds the length while the video plays.
- Fixed: Videos from an iPhone with a spatial sound track are played by the system player, so their picture can be sent over AirPlay. A sound track Reel has no decoder for is no longer offered where choosing it meant silence.
- Fixed: A film with MP3 sound that was converted for Apple devices or for AirPlay had no sound there. The sound is converted to AAC now.
- Fixed: When a drive or a server stops answering in the middle of an MKV, AVI, WebM or TS video or a DVD, playback now waits and goes on exactly where it stopped, with a message after three seconds. Before, the time ran on and that part was missed without picture and sound.
- Fixed: When the drive with an MP4 or MOV is unplugged while it plays, Reel now stops and says so. Before, the picture froze, the time ran on, and at the end the film counted as finished: its place was forgotten and the next file opened. The place is kept now.
- Fixed: An MP4 from a web address or home server goes on by itself when its server was away for a while. Before, it stood still for good after about 40 seconds without the server.
- Fixed: When an MP4 from a server has to wait for data, the window now says "Waiting for the stream…", as it does for other formats.
- Fixed: With a preferred subtitle language set, the subtitle file beside an MP4 or MOV is shown again. The captions that macOS makes by itself from the sound took its place. They are still in the Subtitles menu.
- Fixed: In an MP4 with several languages, Chromecast, TV, Stream to Network, Generate Subtitles, Sync Subtitles and Normalize Volume now use the language you chose, not the first one.
- Fixed: Convert starts with the language you are listening to, also for MP4 files that hold each language in two versions.
- Fixed: An MP4 or MOV that is still being recorded opens at once and is followed as it grows, if the recorder adds to the file about once a second. Before, it ended at the length it had when it was opened, or the window kept loading. Recordings that are written less often are not followed yet.
- Fixed: Styled subtitles no longer fill the picture during songs. When many small pieces of text are placed over the picture at the same time, the spoken line stays readable and the pieces are left out.
- Fixed: The place in a film that is still being recorded or downloaded is kept when you close it a few seconds before the end of what is there so far.
- Fixed: Convert, Stream to Network, Chromecast and TV take the subtitle track you chose from an MP4 with several subtitle languages. Before, they could take another language, or draw in subtitles that nobody had turned on.
- Fixed: A film that is still being downloaded or recorded waits when playing catches up with it. Before, the time ran on without picture and sound.
- Fixed: When a download stops for a while just as playing has caught up with it, that is no longer taken for the end of the film. Its place is kept, the next file does not open, and Play goes on from there.
- Fixed: An MKV that is still being downloaded opens at once. Before, the window kept loading until the download was over.
- Fixed: After a film failed, for example because a drive was unplugged, Play or Try Again opens it again instead of running the clock with no picture or sound.
- Fixed: A web address or station that cannot be reached no longer blames a drive on this Mac.
- Fixed: Dropping the address of a radio station that cannot be reached on a playing film no longer covers the film with an error.
- Fixed: Dropping a picture, text file, PDF, MIDI file or ZIP archive on a playing film by mistake no longer ends the film and its playlist.
- Fixed: Opening an empty folder says so, also when it starts Reel.
- Fixed: File > Open can choose playlists, CUE sheets and disc images, and Open Disc can choose a disc image.
- Fixed: The welcome screen no longer downloads films that are only in iCloud Drive or another cloud just to draw their pictures.
- Fixed: Starting Reel without an external drive connected no longer removes that drive's files from the saved playlist by itself.
- Fixed: A network drive that stops answering can no longer leave Reel unable to open any file.
- Fixed: After the last playlist entry is removed, the menus no longer list the old film's chapters and tracks.
- Fixed: When macOS refuses access to a folder, the message now says where to allow it in System Settings.
- Fixed: "Show unfinished videos on the welcome screen" is dimmed when resuming playback is off.
- Fixed: Subtitles drawn into the picture by Convert or Export Clip now show the right lines at the right time in a clip, and in recordings and camera files whose clock does not start at zero.
- Fixed: Converting an MKV whose picture rate changes along the way no longer puts the picture behind the sound.
- Fixed: Recording a screen or window that stands still keeps the time before the first change and after the last one. A page that never changes is recorded too, instead of ending with "Nothing was recorded."
- Fixed: Screen recordings with a still stretch in them can always be copied with Keep Quality and Export Clip. Some failed before with "Could not write to the new file."
- Fixed: What was recorded of a screen that stands still can be opened after a crash or power cut, except for the last few seconds.
- Fixed: Converting a TV recording in which the broadcaster's clock starts over no longer loses its beginning or puts picture and sound apart.
- Fixed: A clip cut from an MP4 or MOV without re-encoding keeps the subtitle that is on screen where the clip begins.
- Fixed: Reel no longer freezes when the recording folder is on a network share or disk that is slow, asleep or not answering; after a while it says so.
- Fixed: A recording folder that was moved to the Trash is made again at its old place, instead of recordings going into the Trash.
- Fixed: On a disk that holds files only up to 4 GB (FAT32), a copy that is clearly too large is refused before it starts, other conversions say why they failed, and a stream recording goes on in a new part.
- Fixed: Record in Background now says when it fails, stops early or loses the broadcast, and a saved broadcast can be shown with Show Last Recording.
- Fixed: Recordings of a video with a very long name keep their date and time in the name.
- Fixed: A message that something cannot be recorded no longer holds up the other windows until OK is pressed.
- Fixed: The time limit for recordings now applies to camera, microphone and screen recordings too; Settings says which limits are for network streams only.
- Fixed: A hidden copy left beside a film by a crash during Edit Details is removed the next time Reel starts.
- Fixed: AppleScript snapshots can be saved to exFAT and FAT32 disks.
- Fixed: A failed save of the log, a playlist or a frame now says why.
- Fixed: A few texts in Settings, the View menu and the command-line help now say what really happens.
- Fixed: After an update macOS could ask for the Mac's password several times as soon as a film opened, if you had saved an OpenSubtitles key. Reel now reads a saved key only when you search or download. macOS then asks once for each saved entry (Always Allow is the answer that lasts until the next update), and playback does not wait for it.
- Fixed: Saving only a new user name or password for OpenSubtitles in Settings could delete the saved key while it said "Saved".
- Fixed: Choosing a recent stream address and opening it reads its saved secret once instead of several times.
- Fixed: When Reel is turned off for the local network in System Settings, Cast to Chromecast and Browse Network now say where to turn it on instead of searching without end.
- Fixed: A link to a station playlist could lead to kinds of addresses that links may not open.
- Fixed: An exported log without file names could still show words of a name that has an apostrophe in it.
- Fixed: Open Recent, Clear Menu now also asks macOS to forget the videos Reel offered to Spotlight and Handoff.
- Fixed: Settings said that forced subtitles still show when the preferred subtitle language is Off. The text is right now, and the switch that has no effect then is dimmed.
- Fixed: Up and Down arrows now move the selection in the playlist and the transcript.
- Fixed: In the Library and in the list of Settings, the arrow keys now move the selection instead of skipping or changing the volume of the film behind it.
- Fixed: The arrow keys now move between the buttons of a DVD menu.
- Fixed: Pressing a button in a DVD menu no longer freezes the window while a sleeping disc drive starts up again.
- Fixed: A rare possible crash when the Library window closed, or a folder was removed, while files in it were changing.
- Fixed: Opening a USB camera or capture card could end the app when the camera's 30 or 60 pictures a second are not exactly 30 or 60.
- Fixed: The Open Capture Device window no longer offers rates between two that the camera really has.
- Fixed: A damaged time in a video file could end the app while the video was sent to a TV, recorded or cut.
- Fixed: A video whose first part has a damaged time could stop at once or not start at all when it was sent to a TV.
- Fixed: A live address that sends an impossible time could end the app.
- Fixed: Opening Convert or Export Clip on a video with a nonsense length could end the app.
- Fixed: Saving Edit Details on a damaged video could end the app.
- Fixed: Stopping a stream to a TV could have no effect while Reel was filling in silence for sound that begins much later.
- Fixed: A stream file (.m3u8) that is still being written to your disk could make Reel contact servers named in it.

## 1.0.7 — 2026-12-23

- Changed: A small version to check that Reel can update itself. Everything else is the same as in 1.0.6.

## 1.0.6 — 2026-12-23

- Added: When a drive takes longer than three seconds to answer a jump in an MKV, AVI, WebM or TS video, Reel says that it is waiting for the drive.
- Fixed: Jumping in a video on a slow drive or a slow server no longer freezes the window. While Reel waits you can jump again, pause, change the sound track or close the window.
- Fixed: After a jump on a sleeping drive, an MKV, AVI, WebM or TS video now goes on exactly where you jumped to, instead of a few seconds later.
- Fixed: When a drive stops answering while a video plays, Reel now says so. It used to say that the file could not be opened or was not there any more.
- Fixed: Closing a video while a jump waits for a slow drive or server no longer takes seconds.
- Fixed: Jumping while an MKV, AVI, WebM or TS video plays no longer holds the window for a moment, on fast drives too.
- Fixed: The window no longer freezes for a moment when an MKV video from a slow server starts.
- Fixed: Jumping back in a stream whose server has gone silent now says that Reel is waiting for the stream.
- Fixed: Opening files, Next, Previous, dropping files on Reel and adding them to a playlist no longer freeze Reel while an external drive wakes up or a network share does not answer. The window opens at once and plays when the drive is ready.
- Fixed: When a drive or share never answers, the window says so after half a minute, and Reel stays usable the whole time.
- Fixed: Next and Previous no longer freeze Reel when many files of a playlist are missing from a slow drive or share.
- Fixed: Links, Shortcuts, scripts and the clipboard no longer freeze Reel when the file they name is on a drive that does not answer.
- Fixed: Sorting a playlist by Date Added no longer freezes Reel when the files are on a slow or sleeping drive.
- Fixed: Jumping around in a DVD title that ends with a held picture, or in a DVD slide show, works every time, and such a title starts at once; before, Reel could stop and say that the disc was damaged.
- Fixed: Playing a DVD title with several camera angles again after it ended no longer closes Reel, and the chosen angle is kept.
- Fixed: Casting or streaming a TV recording that is made of several parts now shows its full length, and the stream no longer ends after the first part.
- Fixed: HD videos stored as RGB (some screen recordings and animations) keep their colors when converted, streamed or made into a rotated GIF.
- Fixed: Videos with a larger picture or more pictures a second than your Chromecast or Nest Hub can show are now made to fit it (a 4K film on a Chromecast that stops at 1080p).
- Fixed: Interlaced TV recordings no longer show comb-like lines on moving edges when they are converted while casting or streaming.
- Fixed: Videos with 360 degree sound can now be streamed and cast, in stereo.
- Fixed: Quitting with several recordings running is quicker, as they are all closed at the same time.
- Fixed: With crossfade on, the outgoing song no longer fades out late.

## 1.0.5 — 2026-12-22

- Added: Reel looks for a new version once a day and installs it only when you say so, never while it is recording, converting or casting. You can turn this off in Settings ▸ Network, or ask at any time with Reel ▸ Check for Updates.
- Added: Help ▸ Acknowledgments lists every library inside Reel with its license text, and Reel now carries its own license (GNU GPL version 3 or later).
- Changed: TTML and DFXP files are no longer offered as subtitles, since they could not be read, and opening one says so.
- Fixed: The downloaded app no longer contains folder names from the computer it was built on.
- Fixed: A damaged MP4 or MOV file could make Reel quit shortly after it started playing.
- Fixed: A video could start playing out of sight in an empty Reel window that was not brought to the front.
- Fixed: After a loop or a repeat, pausing and playing again no longer jumps back to the beginning.
- Fixed: A cut-short file no longer remembers its own end as the place to resume.
- Fixed: Play from Picture in Picture, headphones or Control Center works again after an MKV, WebM or AVI file has finished.
- Fixed: Pressing Play in the Picture in Picture window of an MP4 or MOV file is now noticed by the main window and keeps your playback speed.
- Fixed: The return button of Picture in Picture brings back a minimized window.
- Fixed: Dragging the timeline to the very end no longer moves on to the next file while you are still holding it.
- Fixed: A film from a server that reconnects now goes on from where it dropped, even with resume turned off.
- Fixed: The place in a video is now saved while it plays and when you pause, so a crash or power cut loses very little of it.
- Fixed: Clear Playlist stays cleared at the next launch.
- Fixed: Next and Previous keep stepping through the folder after the same file is opened again.
- Fixed: A short looping clip is no longer mistaken for a stalled file.
- Fixed: Choosing several songs together with their playlist file in File, Open no longer plays the album twice.
- Fixed: At the end of a playlist, the Mac no longer goes to sleep and Reel no longer quits while a conversion is still running.
- Fixed: Passwords and access tokens inside web addresses are hidden better in the debug log.
- Fixed: Leaving the Mini Video Player no longer makes a small, wide window taller.
- Fixed: A paused 360 degree video no longer keeps working in the background when there is no picture to draw.
- Fixed: Some HLG recordings are now recognized as HLG in Media Info.
- Fixed: The window has the right shape after full screen when a 3D layout was chosen, or the first film was opened, in full screen.
- Fixed: Actual Size of a very large film no longer adds black bars.
- Fixed: After a 360 degree video, the window can be dragged by its picture area again.
- Fixed: Opening a recent file from the Dock menu brings Reel to the front.
- Fixed: When a drive or network share disconnects while a film is playing, Reel says the file can no longer be read and keeps your place, instead of treating the film as finished.
- Fixed: Recordings with the ads cut out, joined TV and MPG files, and live streams whose clock jumps now play through without freezing or ending early. Their length and seeking are right too; for big files, once Reel has read the file through. It does that once and remembers the result; if you had stopped partway, it says it is finding your place and then goes there.
- Fixed: In those joined recordings, exported clips and GIFs, subtitles (generated, translated or burned in), saved captions and streams now use the same times the player shows.
- Fixed: A swipe through the video that reaches the end and is then called off no longer leaves the video paused.
- Fixed: Making a GIF or converting part of some MKV and MP4 videos no longer fails or loses the first pictures.
- Fixed: With Normalize Volume on, seeking or changing the equalizer no longer makes the sound jump in loudness for a second or two.
- Fixed: If the sound output fails, Reel tries again; a film that goes on without sound now says so, and a song no longer skips through your playlist.
- Fixed: Opening an AVI file on a hard disk or network share reads much less of the file first.
- Fixed: AV1 video that the Mac's video chip keeps failing to decode now goes on playing instead of freezing.
- Fixed: A slow speaker or headphone connection can no longer leave a video showing as playing while it stands still.
- Fixed: 360° videos with ambisonic sound, the kind YouTube uses, now play with sound.
- Fixed: TV recordings that store the sound a second or more behind the picture are no longer silent.
- Fixed: Closing a live stream or a film whose server or drive has stopped answering no longer holds up the window for ten seconds or more, and closing such a stream can no longer crash Reel.
- Fixed: An MKV file that is still being copied or downloaded plays on to its end, instead of stopping where the copy had got to.
- Fixed: A slow network share no longer holds up the window while you watch a file that is still being written.
- Fixed: Opening the Playback menu no longer waits for a scratched DVD to say which camera angle it is playing.
- Fixed: A live stream that changes its picture size on the way keeps playing with the rewind buffer on.
- Fixed: A busy disk no longer makes the window stutter during a live stream.
- Fixed: One damaged picture near the end of a file no longer hides the good ones after it.
- Fixed: A badly made Ogg file can no longer make Reel quit.
- Fixed: A damaged video with impossible times no longer crashes Reel while closed captions are read.
- Fixed: Sync Subtitles to Sound no longer crashes when a word is heard at the very end of the part it listens to.
- Fixed: A damaged subtitle file full of stray brackets or lines no longer stalls playback.
- Fixed: Some Blu-ray and HD broadcast picture subtitles were drawn at the wrong size or place.
- Fixed: Subtitles that overlap in time are all drawn into converted films, GIFs, streams and casts, and names in angle brackets are kept.
- Fixed: Frame-numbered .sub subtitle files follow the frame rate of the video.
- Fixed: The Library no longer keeps saying Reading details when only files stored in the cloud are left.
- Fixed: A picture subtitle track that could not be read can be chosen again.
- Fixed: Canceling a caption export also stops a read that is stuck on a network share.
- Fixed: Changing the text encoding of a synced subtitle file keeps the sync correction.
- Fixed: Reel stops reading a subtitle track in the background once you turn it off, choose something else or close the video.
- Fixed: Bookmarks and generated or translated subtitles stay with a video after Edit Details.
- Fixed: In MKV and MP4 files, Edit Details no longer shows the description as a comment that cannot be cleared.
- Fixed: The Library no longer downloads files that are only in iCloud or another cloud folder.
- Fixed: Disconnecting a disk while the Library reads details no longer leaves those files without details for good.
- Fixed: A large Library on a network share no longer holds up the window while details are read.
- Fixed: A video stays marked as watched when you quit right after it ends.
- Fixed: Library pictures come back when a disconnected disk returns.
- Fixed: A possible crash while Edit Details saves several files.
- Fixed: Secure web addresses (https) now play and record fully on every Mac, not only on the one Reel was built on. A wrong certificate is still refused.
- Fixed: RTMP stream addresses now connect.
- Fixed: A list opened at a later entry continues with the entry after it.
- Fixed: Some file servers and cameras found on the network could not be opened.
- Fixed: Forget Saved Logins and Clear Stream History forget every entry, and private podcast subscriptions keep their address.
- Fixed: Media server folders no longer lose videos, also when the server does not say how many there are.
- Fixed: Station playlists opened from a link, a script, a drop or the command line play their station.
- Fixed: Play Folder on a shared folder opens one playlist and starts with the selected file.
- Fixed: Radio in another window keeps its titles and reconnecting after many other streams were opened.
- Fixed: A remembered stream address keeps its plus signs as written.
- Fixed: Recording a live playlist no longer hangs on a server that never stops sending, and the saved login is used.
- Fixed: A small memory leak after online subtitle searches.
- Fixed: Pause and rewind of the first live stream respects a nearly full disk.
- Fixed: Streaming a camera that changes its picture size no longer risks a crash.
- Fixed: Stopping a stream no longer freezes Reel when the video encoder or the disk stops answering.
- Fixed: A live stream goes on without sound if the sound arrives too late, instead of ending with an error.
- Fixed: The Chromecast volume slider starts at the device's volume.
- Fixed: Reopening the Cast sheet keeps the chosen device.
- Fixed: The position now moves while a film plays on a Chromecast.
- Fixed: A Chromecast or TV that cannot play the stream now says so instead of showing it as finished or playing.
- Fixed: Skipping far ahead while a TV plays the film no longer ends it.
- Fixed: Closing the window while a cast moves to another spot or file ends the cast.
- Fixed: Choose AirPlay Destination applies to the video that is open, and leaves no invisible button behind.
- Fixed: Cutting an audio file that holds several songs in a row no longer crashes Reel, and copying one keeps every song at its full length.
- Fixed: Recording a microphone whose sound device runs above 48 kHz no longer ends Reel.
- Fixed: Old AVI videos are converted with all their pictures, and copies, clips and recordings of them no longer play jumping back and forth. Reel now says so when such a video cannot be copied as it is.
- Fixed: Record from 30 Seconds Ago keeps the half minute even when you stop before more of the stream has arrived.
- Fixed: Songs and podcasts can be recorded.
- Fixed: A short clip or recording from a film with embedded fonts no longer reads the whole rest of the film.
- Fixed: Converting sound that changes between surround and stereo partway no longer fails.
- Fixed: A recording of a live stream or internet radio goes on after a short network outage. If the stream does not come back, Reel says that the connection was lost instead of ending as if the program were over.
- Fixed: A conversion that stops answering can be canceled, and the recordings and copies behind it still finish, also when you quit.
- Fixed: A camera or screen recording that stops being written now says so and ends, instead of keeping the red mark on.
- Fixed: A recording that ends with an error still shows up under Show Last Recording.
- Fixed: Hidden unfinished files left by a crash or a power cut are now removed the next time Reel starts. Files left by earlier versions stay.
- Fixed: Converting a disc that is showing its menu, or is set to open at it, converts the film instead of going on forever.
- Fixed: Long films and live channels with picture subtitles no longer use more and more memory.
- Fixed: A long rewind buffer no longer runs out of open files and shrinks to a few seconds.
- Fixed: One damaged timestamp no longer empties the rewind buffer of a live stream.
- Fixed: Canceling the conversion of a video on a server that does not answer works right away.

## 1.0.4 — 2026-12-22

- Added: Right-click or Control-click the picture for a short menu: play or pause, audio track, subtitles, speed, aspect ratio, full screen, Picture in Picture, save or copy the frame, playlist, statistics, media info and Show in Finder.
- Added: Subtitles ▸ Remove Subtitle Sync takes back a sync at any time, even after the video was closed and opened again.
- Changed: Show Playback Statistics is now Command-1. Half Size, which had Command-1, is now Shift-Command-2. A shortcut you set yourself is kept, and if you already use one of these keys for something else, yours stays.
- Changed: The Settings window now looks like System Settings: a full-height sidebar, the name of the page at the top, and no empty band. On a screen with less room it is shorter and the page scrolls. It closes with Command-W or Escape (a popup closes alone, and in a text field the first Escape only leaves the field) and opens where you left it, on the page you used last until you quit Reel.
- Changed: In Settings, the Engine page is gone. Engine choice, hardware decoding and the Dolby Vision switch are under Video. Downmix, Night Mode, Dialogue Boost and the preferred audio language are under Audio. Playback has headings, and Window is now Window and Controls.
- Changed: In the File menu, From Clipboard, Playlist File, Podcast Feed, Browse Network, Capture Device and Recent Discs are under Open Other. Export Clip, Extract Audio, Animated GIF and converting several files are under Export.
- Changed: Copy Current Frame and Find in Transcript (now under Find) are in the Edit menu. Load Subtitle File is in the Subtitles menu only. Show Conversions is now Conversions in the Window menu.
- Changed: In the Playback menu, the chapters are under Chapters, the playlist commands under Playlist and Start Recording, Last 30 Seconds of a Stream and Stop Background Recordings (the last two were in the File menu) under Recording. Go to Live moved here from the View menu.
- Changed: The View, Audio, Subtitles and Playback menus are in a new order, with related items together. Full screen also answers to Control-Command-F and the Globe key with F.
- Changed: The right-click menus of the playlist, transcript, Library and Continue Watching put the items in the same order, with remove last.
- Changed: A subtitle file beside the video that cannot be read is skipped without a message, and the next one is shown.
- Changed: Playlists can hold 30,000 entries and 16 MB, so the long lists Reel saves open again in full.
- Changed: Browse Network no longer lists WebDAV and FTP servers, whose Connect button always failed.
- Changed: A podcast with more than 500 episodes now says that only the first 500 are listed.
- Fixed: In rare cases the window could freeze for good while a video was playing, and only force-quitting Reel helped.
- Fixed: In rare cases the picture could stand still for about half a second during playback.
- Fixed: A camera recording is no longer lost when you quit Reel while videos are being converted, in Reel or in another app, and it no longer misses pictures while they run. Quitting then also takes a moment instead of eight seconds.
- Fixed: The control bar no longer stays over the picture, and scrolling no longer does nothing, when a small video opens and its window shrinks away from a resting pointer.
- Fixed: A DVD with a command that is not allowed in that place no longer makes Reel quit. If it comes at the end, the film simply ends; anywhere else Reel says that the disc can no longer be read.
- Fixed: Converting or exporting a clip from a disc title made of several pieces now keeps everything after the first join, and a disc copy that comes out short is no longer reported as fine.
- Fixed: Sound no longer jumps ahead for a moment where one piece of a disc title joins the next.
- Fixed: Convert, Extract Audio, Stream to Network and Generate Subtitles now finish on a DVD title that ends by going back to the disc menu.
- Fixed: A DVD film no longer hangs on its last picture after the pointer has been over the timeline.
- Fixed: When a DVD film ends it keeps your playlist, and Stop After Current, the sleep timer, Loop and the next file work; the disc menu opens only when nothing else is waiting.
- Fixed: Choosing a scene in a DVD menu now starts at that scene.
- Fixed: Disc subtitles moved earlier now appear in time, and a subtitle that is on screen is there after a jump. With a disc in a drive they can be moved at most 2 seconds earlier.
- Fixed: Each title of a disc now has its own bookmarks and generated or translated subtitles, and disc folders and discs can have them too.
- Fixed: Another disc with the same name no longer starts at the earlier disc's place or with its track choices.
- Fixed: A disc goes on at the title you last watched even when a file was added to its folder since, or part of it could not be read for a moment.
- Fixed: Clicking back on the timeline after a DVD title has ended now goes to that spot, not to the disc menu or the start.
- Fixed: Converting after choosing a scene in a DVD menu now includes the whole title.
- Fixed: Choosing another title in the Disc menu keeps your playlist.
- Fixed: With several subtitle files beside a video, the one in your preferred language is now shown, and all of them are in the menu, not just the first four.
- Fixed: The next episode shows the subtitle file in the language you chose on the last one.
- Fixed: A subtitle file you had chosen and then deleted no longer keeps the other files beside the video from showing.
- Fixed: In a folder with several series, one show's subtitle delay, picture size and speed are no longer given to another.
- Fixed: Picking a synced copy of a subtitle track inside the video no longer makes the subtitles go missing the next time.
- Fixed: Loading a subtitle file again after editing or replacing it now shows the new lines.
- Fixed: VobSub subtitles (.idx with .sub) show one entry per language, with colors and without an error message at every opening.
- Fixed: Video Adjustments now work on Dolby Vision clips with an HDR picture underneath, such as iPhone HDR videos; Dolby Vision comes back when the sliders are reset.
- Fixed: Reset All and Reset Adjustments stay available for a video that cannot be adjusted but has a saved setting.
- Fixed: Converting a very bright HDR film to standard range no longer makes ordinary white much darker than in a saved frame.
- Fixed: Previews and posters of Dolby Vision profile 5 videos no longer use wrong colors; where no correct picture can be made, Reel says so or shows none.
- Fixed: Finder thumbnails and the space-bar preview show the same colors as Reel, including for HDR videos.
- Fixed: P3 color videos keep their colors in the 360 and 3D views.
- Fixed: Standard-definition and wide-color videos keep their colors when they are turned, cropped, adjusted or given drawn-in subtitles in Convert, Stream to Network and animated GIF.
- Fixed: Full-range videos (many cameras and all Motion JPEG) keep true black and white when streamed converted, and keep their darkest and brightest detail when converted with a turn or crop.
- Fixed: Casting an HDR film to a Chromecast or Nest Hub that cannot show HDR now converts it to standard range, and the sheet says so.
- Fixed: HDR videos whose HDR labels are only in the MKV file, or only in the pictures, are now handled as HDR when converted or streamed.
- Fixed: Motion JPEG videos keep their colors when converted, streamed or cast with a turn, crop, adjustment or drawn-in subtitle.
- Fixed: Converting a full-range video that does not name its colors (many phone and webcam clips) no longer crushes black and white.
- Fixed: A standard-range video in a file wrongly labeled HDR is no longer treated as HDR when Reel converts it, for a file, a stream or a Chromecast.
- Fixed: A playlist file given on the command line now opens its entries instead of failing or being left out.
- Fixed: Long-running podcasts with large feeds now open.
- Fixed: A playlist that contains other playlists no longer loses songs, and says so when it has to cut the list or leave playlists out.
- Fixed: A playlist added to the playlist panel or given on the command line now says what was left out of it.
- Fixed: A slow station or playlist no longer replaces what you opened after it, and a playlist opened together with a video gets its own window.
- Fixed: Browse Network can connect to a file server that answers on a local IPv6 address.
- Fixed: Browse Network now says when a mounted share does not answer within 10 seconds.
- Fixed: Show Log keeps collecting playback messages after a network address has been opened.
- Fixed: Unsubscribing from a podcast while it loads no longer leaves Subscribe and Refresh dimmed.
- Fixed: Playlists now find files with a backslash or a colon in their names.
- Fixed: Station lists that start with a hidden marker character, or that are really live video streams, now play.
- Fixed: Several playlists dropped on the picture together all open, and videos dropped with them are no longer ignored.
- Fixed: A TV that is slow to describe itself no longer delays the list of the other TVs.
- Fixed: The message about reading a station list now goes away as soon as the station answers or you open something else.
- Fixed: Show Log no longer loses the message that follows a very long one.

## 1.0.3 — 2026-12-22

- Fixed: Edit Details no longer re-makes the file. Only the details you change are rewritten, so Dolby Vision, HDR data, 3D and 360° marks, iPhone location and camera information, subtitle styling, sound timing, track names, attached fonts and everything else stay exactly as they were.
- Changed: Dolby Vision videos in MP4 and MOV files can be edited in Edit Details again, and keep their Dolby Vision data.
- Fixed: Edit Details no longer replaces a file that changed while its new copy was being made (a download or recording still being written).
- Fixed: MKV files with many attached fonts can be edited instead of being called damaged.
- Fixed: Broadcast WAV files with cue points can have their details edited, and keep their broadcast information.
- Fixed: Quitting Reel, closing the sheet or pressing Cancel while details are being saved leaves the file unchanged and no hidden copy beside it.
- Fixed: Editing the details of an MP3 keeps its rating, play count and other tags Reel does not show.
- Fixed: Changing the title of a TV episode in an MKV keeps the series and season information.
- Fixed: Removing or replacing the cover works on the picture that is shown.
- Changed: Editing details of an MP4 or MOV refuses files it could damage, such as ones that keep part of their data elsewhere, and leaves them unchanged.
- Fixed: Editing chapters now asks before removing chapter lists in other languages or a subtitle track, and keeps chapter pictures.
- Fixed: Streaming or casting a video that has to be converted now sends its sound too.
- Fixed: H.264 and HEVC videos with Dolby Digital sound, and broadcast recordings with AAC sound, can now be streamed and cast without converting the picture.
- Fixed: Sound no longer runs ahead of the picture in a stream when it starts later than the picture in the file, or when the stream starts in the middle.
- Fixed: A plain Chromecast now gets each playlist item in a form it can play, also after an H.264 film.
- Fixed: Moving the slider or going to the next item no longer risks ending the cast because the Chromecast or TV was asked to load too early.
- Fixed: Pressing Stop while a cast is still being set up no longer lets it start anyway.
- Fixed: A converted stream started in the middle of a video now begins at that spot, not at an earlier point.
- Fixed: A converted stream started in the middle of some TV recordings had sound but no picture.
- Fixed: Streaming or casting an MKV film from the middle no longer fails with some HEVC and H.264 files.
- Fixed: Moving the slider to the last seconds of a TV recording while casting no longer ends the cast.
- Fixed: A stream started after the sound of a video has ended now plays to the end.
- Changed: The stream sheet now says when sound with more than six channels is mixed down to 5.1.
- Fixed: Jumping or resuming in TV recordings and other TS, M2TS and MPG files is much faster: Reel now starts just before the chosen spot instead of reading the file again from its beginning.
- Fixed: A long recording of a network stream could crash Reel after the connection had to be opened again.
- Fixed: A recording of a video is no longer lost when the video ends and the next one opens, when another file is opened, when the window is closed or when Reel quits.
- Fixed: A camera, capture card or screen recording is kept when the disk fills up, and can be opened after a crash or power cut.
- Fixed: The red recording mark stops, with the reason, when a camera or screen recording can no longer be written.
- Fixed: The Mac no longer goes to sleep in the middle of a recording, a conversion or a stream. The screen can still sleep.
- Fixed: Convert Several Files with Deinterlace on Automatic now deinterlaces every interlaced file, not only the first.
- Fixed: Export Clip from a loop or from bookmarks now cuts at the exact times instead of whole seconds, and a loop shorter than a second can be exported.
- Fixed: A finished Convert for AirPlay copy no longer replaces another film you have started, and no longer jumps back to where the conversion began.
- Fixed: A clip saved without re-encoding no longer has broken or missing pictures at its start or end.
- Fixed: Save Current Frame could save a picture from a few seconds later in some H.264 MKV files.
- Changed: Quitting or logging out while a recording is being saved now shows its progress and waits until it is saved. Quit Now leaves at once, and Keep Reel Open cancels quitting.
- Fixed: In Edit Details, anything changed after the "Save Anyway" question is no longer thrown away; the sheet asks you to save again.
- Fixed: In Edit Details, the fields stay off until the file has been read, so early typing is not replaced.
- Fixed: A chapter time typed in Edit Details is saved without pressing Return, and a time that cannot be read is marked and keeps Save off.
- Fixed: In Edit Details, Revert now also puts a typed chapter title back in its field.
- Fixed: Video Adjustments, Convert, Conversions and Export Animated GIF now follow Interface HDR brightness.
- Fixed: Leaving the Mini Video Player after another video has started gives the window the new video's shape.
- Fixed: The window size commands are off in the Mini Video Player instead of turning it into a large floating window.
- Fixed: Full screen from the Mini Video Player now returns to the normal window first.
- Fixed: Picture in Picture is turned off for cameras, capture devices, shared screens and music instead of doing nothing.
- Fixed: The Picture in Picture window now follows play, pause and seeking, and comes back on the next file of a playlist.
- Fixed: Choosing Convert while a Convert sheet is open in another window no longer leaves the second window ignoring its keys.
- Fixed: Choosing another file in the Convert sheet can no longer show the tracks of the file chosen before.
- Fixed: Removing, dragging or sorting rows far down a long playlist no longer jumps the list to the top or takes the keyboard away from it.
- Fixed: With several playlist rows selected, a long list is no longer refreshed behind your back, so Shift and the arrow keys carry on where you were.
- Fixed: While a playlist search is on, Delete, the row menu, Play Next and Add to Queue act only on rows you can see.
- Fixed: Dropping files at a place in a searched playlist puts them before the row you dropped them on.
- Fixed: Files dropped together keep the order they were dragged in.
- Fixed: A playlist file dropped on the playlist adds the videos it lists.
- Fixed: Dropping files at a place in the playlist while nothing is playing puts them there instead of at the top.
- Fixed: Add to Queue now works with Shuffle on.
- Fixed: Clear Playlist in the row menu stays available while a search shows a single row.
- Fixed: The arrow keys, alone or with Shift, Option or Command, move the cursor in the playlist search and other text fields instead of skipping, switching videos or changing the volume.
- Fixed: After a search is cleared or the playlist is sorted or rearranged, the arrow keys go on from the highlighted row.
- Fixed: After deleting playlist rows, the next row is selected, so the arrow keys and Delete carry on from there.
- Fixed: Clear Playlist also clears the search.
- Fixed: Merging imported shortcuts can no longer take the key away from a standard command such as Paste.
- Fixed: If the playlist changes while you drag a row, the drop is ignored instead of moving the wrong video.
- Fixed: Escape in the playlist search clears the search first and closes the panel the second time.
- Fixed: Opening another playlist no longer keeps the old search text or an Undo Sort from the previous list.
- Fixed: Importing keyboard shortcuts can no longer leave two commands on the same key.
- Added: Importing keyboard shortcuts lets you choose Merge, or Replace to use the file's set instead of yours.
- Fixed: Stop After Current now stops a music playlist, also with gapless playback or crossfade on. The next song no longer plays on unstoppably behind the window.
- Fixed: With crossfade on, the sleep timer's End of Current Video and Stop After Current now stop the music.
- Fixed: A song that crossfades into the next one is now marked as played to the end.
- Fixed: Pause (from the button, the keyboard, the media keys or a script) and the sleep timer are now kept while a file is still opening, while it is still loading data, and while a stream says Reconnecting.
- Fixed: A short song between two longer ones no longer cuts off the song that is still fading out.
- Changed: A crossfade is never longer than half of the shorter song, so short songs come in fully before they fade out.
- Fixed: When a song is followed by a video or a damaged file, Reel no longer reads that file over and over in the last seconds.
- Fixed: A new song no longer jumps to full volume during a crossfade, also when the volume is changed, and a slow drive no longer cuts the old song off.
- Fixed: Closing the window or skipping while the next song is opening no longer leaves a hidden player behind.
- Fixed: Mute pressed during a crossfade now silences both songs.
- Fixed: Night Mode or Dialogue Boost changed just before a song ends now applies to the next song too.
- Fixed: Deleting the only remaining next song while a crossfade is due no longer silences the song that is playing.
- Fixed: With Dolby pass-through, the second Dolby file in a row is no longer left at the app's volume.
- Fixed: A song opened at a changed speed now uses the music sound setting, not the speech one.
- Fixed: Switching volume leveling between track and album now takes effect at once, and also for songs played before.
- Fixed: Removing a song from the playlist just as it is about to play no longer leaves the next one paused.
- Fixed: Pause during a crossfade into a song that stands in for a deleted file now stops the fading song too.

## 1.0.2 — 2026-12-22

- Changed: While sending to a Chromecast or TV, the window now waits at the end of its file instead of opening the next one, which stopped the cast without a word. A Chromecast still goes on through the playlist by itself.
- Changed: Pictures with more than 10 bits of color in 4:2:2 or 4:4:4 that are decoded in software are now handed to the screen at their full depth, instead of being rounded to 10 bits (full-range videos stay at 10 bits).
- Changed: Converting the colors of deep 4:2:2 and 4:4:4 pictures in software uses much less processor time.
- Changed: Playing a file from the Library on a disk that is asleep now shows "Waiting for the disk…" until the disk answers.
- Changed: Reel does less work in the background while playing, while a sleep timer runs, with statistics on and nothing open, and when its window is covered.
- Changed: Edit Details now refuses Dolby Vision videos in MP4 and MOV files, because saving removed their Dolby Vision data. Dolby Vision in MKV files can still be edited.
- Changed: Starting a recording while you have rewound a live stream now tells you that the live broadcast is being recorded, not the picture on screen.
- Fixed: Playback Statistics no longer reports dozens or hundreds of dropped pictures for variable frame rate files such as screen recordings. A picture is only counted as dropped when the file has it and it was not shown; where that cannot be told, such as above 100 pictures a second, no dropped figure is shown. On an overloaded Mac, pictures the counter could not watch are listed as not checked.
- Fixed: Seeking while a file plays no longer adds dropped pictures, "late" keeps counting after seeking back, and playing at high speed no longer shows pictures as late when they are not.
- Fixed: For files that play with Apple's player, the picture counter of Playback Statistics now stops when the panel closes, the window is minimized or hidden, or playback pauses, and starts again when you look.
- Fixed: "Audio underruns" no longer counts silence that is in the file, such as a sound track that ends early or has a gap.
- Fixed: Moving the Chromecast or TV slider could send a seek to a part of the stream that was no longer offered. It now starts a new stream there.
- Fixed: A finished stream closed after 20 seconds even while the Chromecast or TV was still playing it or was paused. It now stays up until the receiver stops or disappears.
- Fixed: Pausing on the Chromecast or TV for more than about half a minute skipped ahead on resume, because the stream went on without the receiver. The stream now waits while the receiver is paused, including for anyone watching the same stream in a browser.
- Fixed: Video Adjustments now work on 4:2:2 and 4:4:4 videos, including 4:2:2 H.264 and ProRes in MKV files; before, the sliders did nothing.
- Fixed: The 360° and 180° views now also show 8-bit 4:2:2 and 4:4:4 videos, videos with more than 10 bits, and ProRes 4444 in MKV files; before, Reel said they cannot be projected. ProRes in MOV files plays there as before, with reduced color detail.
- Fixed: Save Current Frame and timeline pictures now work for ProRes 4444 videos with transparency in MKV files; the transparency itself is not saved.
- Fixed: Converting a ProRes 4444 MKV with transparency with rotation, crop or adjustments no longer fails; the transparency is not kept, as in every conversion.
- Fixed: Converting to ProRes from 4:2:2 videos such as DNxHR or FFV1 keeps all their color detail, and from 4:4:4 videos twice as much as before (ProRes 422 holds no more).
- Fixed: The right-hand edge of odd-width 10-bit 4:2:2 pictures decoded in software now shows its real color.
- Fixed: Seeking or stepping back while a 360° or 3D video is paused could leave the old picture on screen when the new one took a moment to decode.
- Fixed: A network video that remembered a 360° or 3D choice showed a black window when opened again.
- Fixed: Saving a frame of a 360° or 3D view of an HDR video now writes a real HDR HEIC when you choose it, and the PNG and copied picture are converted to standard range like other HDR frames.
- Fixed: A rotated video no longer appears sideways or upside down when viewed in 360°, 180° or 3D.
- Fixed: Sorting a playlist by episode no longer treats titles like "Step 1" or "Sleep 2" as episode numbers; they now go to the end in their old order.
- Fixed: A snapshot taken from Shortcuts or AppleScript now saves the view you see while a 360° or 3D video is on, the same picture Save Current Frame writes.
- Fixed: Save Current Frame and Copy Current Frame keep your rotation and crop when the 360° or 3D view is not ready to be captured.
- Fixed: Watching a file that is still being recorded no longer stops early if the system briefly interrupts reading it.
- Fixed: Disc images and files that are not video or music are no longer offered to Spotlight and Handoff, where opening them always failed.
- Fixed: After you choose another Video Track, streaming to a device checks that track when deciding whether the video needs converting.
- Fixed: Opening the Library, or playing a file from it, no longer freezes Reel while a network folder that is not there is looked for.
- Fixed: The Library no longer forgets the lengths of your other folders each time it opens or when you stop a scan.
- Fixed: Files copied in or deleted while the Library is still looking are now shown correctly.
- Fixed: Removing a folder during its scan no longer leaves the Library saying "looking" for good.
- Fixed: After you stop a scan, a folder added next is read in full.
- Fixed: A file renamed only in upper or lower case is no longer listed twice in the Library.
- Fixed: A DVD copied without its VIDEO_TS folder now plays.
- Fixed: Copying a DVD into an open Library no longer adds a second entry named VIDEO_TS.
- Fixed: Some older AVI files are no longer wrongly reported as damaged, and a half-downloaded AVI no longer keeps loading for a long time.
- Fixed: The Finder's Reel preview could crash in rare cases. It also no longer opens a text list of other files that was renamed to look like a video.
- Fixed: Holding Shift with the arrow keys in the Library now keeps extending the selection.
- Fixed: The up and down arrow keys in the Library grid now stay in the same column from one group to the next.
- Fixed: A video that is still being copied into the Library gets its picture once the copy is done.
- Fixed: A file that could not be played because its disk was ejected no longer stays marked as missing once the Library finds it again.
- Fixed: Reel could freeze at play or pause when a recently opened disc, or the video being played, was on a network share or sleeping disk that stopped answering.
- Fixed: Sleep the Mac and Quit Reel at the end of a playlist no longer go ahead while another window is playing (the end of that one counts instead), while a Chromecast or TV is still playing from Reel, or while a stream is being recorded (the notice comes when the recording is done); closing the window that shows the notice cancels it.
- Fixed: A subtitle from Find Subtitles Online is no longer added to the next video when the playlist moves on while the search is open.
- Fixed: In full screen the pointer no longer disappears over Reel's other windows.
- Fixed: While a video or stream is opening, the window shows a spinner on black instead of the welcome screen and your recent files.
- Fixed: Night Mode and Dialogue Boost chosen in the menu now apply to every open window at once.
- Fixed: The controls hide again after a sheet is closed with the keyboard.
- Fixed: A few messages now use the US spelling "canceled".
- Fixed: When a drive has gone away, a file that fails to open, or its Media Info, no longer risks freezing the window.
- Fixed: After Find Subtitles Online hands over to Sync Subtitles to Sound, keys such as Space no longer act on the video behind the sheet.
- Fixed: Stopping a cast now closes the connection to the Chromecast instead of leaving it open.
- Fixed: Closing a window that was showing a 360° or 3D video now frees its picture and stops its screen refresh timer.
- Fixed: Closing the Network window now frees what it had listed, so opening it again and again no longer uses more memory.
- Fixed: A live recording now carries on in a new part when the station changes its picture or sound format, or moves to other tracks such as for an ad, instead of leaving that stretch out or writing a file that does not play properly.
- Fixed: Export Animated GIF and Export Captions no longer report a cut-off result as finished when the original cannot be read to the end, for example when its drive is unplugged.
- Fixed: A waiting or running conversion no longer replaces a file that appeared under the same name after you started it; the new file gets the next free name.
- Fixed: Extract Audio or Export Clip of a stretch with no sound in it now says there is nothing to save instead of making an empty file.
- Fixed: Converting from the command line to a path that is a folder no longer replaces the folder.
- Fixed: Reel no longer quits when a recording cannot start its next file, for example because the recordings folder was renamed or removed. It now says so and keeps what was recorded before.
- Fixed: A Teletext subtitle or caption track line could stay on screen for good after you skipped to another part of the video.
- Fixed: Switching from closed captions to a subtitle track could leave one caption stuck on screen.
- Fixed: With 3D (spatial) video, the statistics could say software decoding when the Mac was decoding in hardware, or the other way around.

## 1.0.1 — 2026-12-21

- Added: Playing a file with Apple's own player now shows dropped and late picture counts in Playback Statistics, the same way the other engine does. The system gives that player no such counter for a file, so Reel counts the pictures itself while the statistics are being read, and attaches nothing when nobody is looking.
- Added: Playback Statistics has an "Audio underruns" row for the other engine: how many times, and for how many seconds, the sound ran dry while playing. Pauses, seeks, buffering and the end of the sound do not count.
- Added: The hardware report, the decode test and the playing-while-the-list-restarts measurement print the audio underrun count next to dropped and late pictures.
- Fixed: Converting a video that carries closed captions with the Apple H.264 preset stopped with "Invalid data found when processing input" at every picture size, not only tiny ones. The captions go to a sidecar file as before.
- Fixed: Moving the Chromecast or TV slider could start a whole new stream for a spot the stream still held, because the count of seconds made ran ahead of the segments actually stored. The rule now uses what the stream really holds.
- Fixed: Moving the Chromecast or TV slider to a spot near the end of a stream that had already made its whole file started a new stream for nothing. It now sends one seek.
- Fixed: The network report command on an HLS or other segmented stream counted only the playlist (a few hundred bytes) as received, and exited with an error code after reading a short video on demand to its end. It now counts the media that arrived and calls a complete read a success.
- Fixed: The native player's dropped-frame figure showed 0 when the system had not said; it is now left out unless something really measured it.

## 1.0.0 — 2026-12-19

- Changed: Reel is now version 1.0. Nothing else changes in this build: it is the same player as 0.1.49, which finished the long list of features added in December.

## 0.1.49 — 2026-12-19

- Fixed: Typing in the playlist search right after scrolling a long list no longer freezes the window for most of a second. The list now quietly starts over at the same place and with the same selection once scrolling has stopped.
- Fixed: Save Frame, Copy Frame and the snapshot command no longer turn or crop a 360° or 3D picture a second time with a turn that was set earlier. They write what the window shows.
- Fixed: Subtitles and the second subtitle track no longer ride up into the black bar above a wide picture when the control bar is showing. They stay inside the picture.
- Fixed: Search results in the playlist update when a playlist file or a disc names its tracks after the search was typed.
- Changed: Sorting a long playlist by name or episode order now reads each name only once, which makes it about twice as fast.
- Fixed: Scrolling a long playlist (thousands of files) no longer freezes the window; the list used to redraw every row each time a thumbnail or length arrived.
- Fixed: Typing in the playlist search, clearing it, and sorting a long playlist no longer lock up the window; the work now happens in the background and the newest text wins.
- Fixed: Moving to the next track no longer rebuilds the whole playlist, and the playlist opens in a fraction of the time and memory.

## 0.1.48 — 2026-12-19

- Added: A feature list in the project's docs folder names every menu item, setting and automation entry with its shortcut, what was decided against, and what has not been verified on real devices.
- Added: A whole-feature smoke script runs one real path for each feature group against generated files and local test servers, and prints one pass, fail or skip line for each.
- Added: Media Info can be printed as JSON from the command line, so the export can be checked without opening a window.
- Changed: A smart-folder rule with no text is ignored, and the editor says "Empty: ignored" next to it.
- Changed: Extract Audio now shows only the choices that apply to sound (format, quality, cut and sound track), instead of dimmed picture and subtitle choices.
- Changed: The Convert window lines its pop-up menus up on the same left edge, and keeps its buttons at the bottom.
- Changed: The pop-up menus in the Open Capture Device and Animated GIF windows line up on the left instead of floating in the middle of their columns.
- Changed: Edit Details is taller, so the cover picture is no longer cut off at the bottom, and its empty fields no longer repeat their label inside the field.
- Changed: Editing several files at once says "Not changed" in the fields you have not ticked, and uses "Revert" for the cover like the single-file window does.
- Changed: Tag names in Media Info are shown alike (Encoder, Title) however the file spells them.
- Changed: The Network settings call the buffering choice "Buffering" and no longer mention FFmpeg. The Online Subtitles section is titled "OpenSubtitles Account", and the search window points to Settings, Online Subtitles.
- Changed: Crossfade lengths in the Audio menu are written "2 Seconds", like the other timer menus. Conversion progress is written "35%", not "35 %".
- Changed: Convert shows each setting on a row with its own label (Size, Frame rate, Deinterlace, HDR) and the sheet is shorter.
- Changed: Stream to Network rows line up on the left, the position slider is dimmed until something is playing on the device, and the plan text says it once.
- Changed: Edit Details is taller for MP4 and MKV files, so the chapter list shows without scrolling past the cover.
- Changed: The README now states the requirements, how to build, test and ship, every diagnostic option, what goes on the network, what is stored where, and the known limits.
- Fixed: A Teletext subtitle page whose header was damaged in transmission no longer lets the lines of that other page leak into the subtitle that was showing.
- Fixed: After the picture clock jumps back without a seek (an ad splice, a joined recording), closed captions are timed on the new clock again instead of being stamped with the old, later time or held back until the old time comes around.
- Fixed: Typing a start time with twenty digits on the command line together with an earlier stop time crashed Reel while it wrote the error sentence.
- Fixed: Handing a long file list (for example from find through a lone dash) to an already running Reel was refused once the list passed one megabyte, which started a second copy of the app instead.
- Fixed: A damaged recording limit in the settings (a huge number of minutes or megabytes) no longer crashes the recorder when it turns the limit into time and bytes.
- Fixed: The list of recent network addresses and of recent discs shows at most twenty and ten entries, no matter how large a damaged or hand-edited saved list is, and never shows a login or token left in an old saved address.
- Fixed: In Edit Details a chapter time typed with a very long number no longer crashes, and a fraction that rounds up (59.9996) is written as 1:00 instead of the unreadable 0:59.1000.
- Fixed: The Library no longer crashes on an absurd length stored in its cache file.
- Fixed: The caption file Convert and Export Clip save beside a clip now holds only the captions inside the clip, on the clip's own clock, instead of the whole source's captions.
- Fixed: A clip's caption check now looks at the clip's own stretch of the video, not the start of the whole file, so a clip with captions keeps them and a clip without them no longer reports lost captions.
- Fixed: A different disc put at the same place no longer resumes the title number of the old one.
- Fixed: After a paused jump into the middle of a long caption, embedded text and Teletext subtitles show at once.
- Fixed: Two Teletext pages or a caption and its replacement no longer show on top of each other after a jump.
- Fixed: Export Captions error messages are plain sentences that start with "Could not export captions".
- Fixed: Cancelling Export Captions of a very long caption file now stops almost at once.
- Fixed: A GIF that fills the disk says "the disk is full" and never leaves a half-written file.
- Fixed: Converting a file that is cut short or changed while it is read is flagged as "Original unchanged" instead of looking fine.
- Fixed: Removing the destination folder during a conversion gives a plain message.
- Fixed: A reel:// link with a password but no user name in the address is now refused like any other link with a login.
- Fixed: A server that keeps hanging up on a stream no longer gets hammered with reconnects; Reel now waits longer between tries and gives up after a few.
- Fixed: Shuffled Next no longer slows down in very long playlists.
- Fixed: The next song prepared for gapless or crossfade now follows a change of sound output.
- Fixed: A rewind buffer packet that cannot be read back no longer makes playback loop over old video.
- Fixed: A damaged file can no longer crash Reel with an extreme seek on a growing file or a Video CD.
- Fixed: Audio CD tracks whose names start with the same number no longer share one track number.
- Fixed: A very thin crop no longer asks for an enormous GIF.
- Fixed: A huge or unusual picture size no longer crashes the bit-rate calculation when streaming a file.
- Fixed: A TV that sends its answer one byte at a time no longer holds a send for hours.
- Fixed: The crossfeed effect no longer clicks when it is switched off.
- Fixed: A subtitle track named Reinforced or Enforced is no longer taken for a forced subtitle track.
- Fixed: Open from Clipboard no longer repeats the start of the copied text in its tooltip.
- Fixed: Starting a stream on an address this Mac does not have now fails in a few seconds instead of nearly a minute.
- Fixed: Stopping a stream that is being rewound no longer races with its reader thread.
- Fixed: Videos in hidden folders are no longer offered to Spotlight and Handoff, where continuing them would be refused anyway.
- Fixed: A file with two video tracks no longer shows the first track the key picture gap of the second.
- Fixed: Odd-width 10-bit video in software decoding no longer shows a green stripe on its right edge.
- Fixed: A Chromecast answer that belongs to an earlier file no longer gets taken as the answer to the next load.
- Fixed: A network share that reports an empty or relative folder is no longer opened as the current folder.
- Fixed: Recording from a server that keeps hanging up on the stream no longer reconnects over and over without a pause; Reel waits longer between tries and ends the recording, keeping what arrived.
- Fixed: A list of paths on standard input is now limited to 20 megabytes in all, so a list Reel accepts always fits in the hand-over to an already running Reel.
- Fixed: A command-line address Reel refuses no longer repeats its user name or password in the error message.
- Fixed: When the sound output changes while the next song is prepared, that song also takes the new output's own sound delay.
- Fixed: The Stream to Network window no longer moves its tabs and buttons when you switch between Web Address, Chromecast and TV (DLNA). The text for TVs no longer runs into the rows below it.
- Fixed: A long line in the Playback Statistics panel, such as the live-stream rewind buffer, no longer pushes the panel out past the edges of a small window. It is shortened in the middle instead.
- Fixed: The Animated GIF window has enough room, so its buttons are no longer pressed against the bottom edge.
- Fixed: The Convert sheet no longer decodes pictures on the main thread to find out whether a video is interlaced; it looks while it reads the file.
- Fixed: Pausing a video right as it reached its end (with Loop or Repeat One on, or about to move to the next file) could start it playing again over the pause. A paused picture now stays paused.
- Fixed: Typing in the playlist search no longer makes a long playlist stand still; the matching rows are worked out once per change instead of several times for every redraw.
- Fixed: Long playlists draw faster, because each row no longer rebuilds the whole table of saved resume points to look up one entry.
- Fixed: Media Info opens faster for files with hundreds of chapters, because the chapter rows are now drawn only as they scroll into view.

## 0.1.47 — 2026-12-19

- Added: Shortcuts actions for Reel: open a file or address, play or pause, jump to a time, skip forward or back, next and previous item, set the volume, set the speed, take a snapshot, get what is playing, add to the playlist and go full screen. They act on the front player window and say plainly when nothing is open.
- Added: AppleScript support with a dictionary you can open in Script Editor: play, pause, stop, seek, step, next, previous, take a snapshot, open an address, and read or set volume, speed, position, full screen, mini player, audio track and subtitle track.
- Added: reel:// links that open a file or address, or play it from a chosen time, with strict checks on what a link may open.
- Added: "Open in Reel" in the Services menu for selected files and text.
- Added: Handoff and Spotlight now know about the video you are watching, for local files only.
- Added: Finder thumbnails and a space-bar preview for MKV, WebM, AVI, TS, OGV and similar videos the system cannot show itself.
- Added: View ▸ Mini Video Player, a small always-on-top picture in the video's own shape that remembers its width and corner and puts the window back as it was when you leave it.
- Added: the Playback Statistics panel shows how many commands came from Shortcuts, AppleScript, links and Services, and how many were refused.
- Fixed: automation could be asked to open any file on the Mac, such as a system text file; it now opens only media and playlists.
- Fixed: saving a snapshot from a script over a name that already exists could crash Reel; it now refuses and keeps the old file.
- Fixed: Handoff could crash Reel when the system asked for the current place in the video from a background queue.
- Fixed: a video title containing right-to-left text marks could disguise the name of a saved frame or snapshot; the marks are replaced.
- Fixed: running the Take Snapshot Shortcut twice at the same moment failed with a file-name error; each snapshot now gets its own file.
- Added: Audio ▸ Audio Effects with a manual Compressor (Gentle, Dialogue, Strong, Tight, or your own numbers in Settings), a Stereo Widener, Headphone Crossfeed and Karaoke (center cut); all off by default, with a Reset button, in both players.
- Added: When the sound is in your language and the file has a forced-subtitle track in that language, Reel now shows it by itself; a Settings switch turns this off, and the Subtitles menu says why a track was chosen.
- Added: Video ▸ Program lets you choose between the programs in a broadcast recording (named from the broadcast), remembers the choice for each file, and Media Info lists the programs.
- Added: Video ▸ Video Track lets you choose between several real picture tracks in one file (cover art and enhancement layers are left out), remembered for each video.
- Added: File ▸ Open from Clipboard opens a file path or a web or RTSP address from the clipboard; nothing else is ever run.
- Added: Playback ▸ At End of Playlist can put the Mac to sleep or quit Reel after the last video, after a 30-second notice with a Cancel button.
- Fixed: A single broken audio sample can no longer silence an audio effect for the rest of the video.
- Fixed: Switching an audio effect back on no longer replays sound it remembered from before.
- Added: Pause and rewind for live network streams. A live stream is now kept for the last 5 minutes (15 or 30 in Settings, or off), so you can pause, go back and catch up, and Go to Live (Control-Command-G, in the View menu) jumps to the newest picture.
- Added: A LIVE button on the control bar that shows how far behind the live edge you are, and a buffered band and live dot on the timeline.
- Added: Following a file that is still being written, such as a recording in progress. The timeline grows as the file does and says END at the newest picture.
- Added: Audio CDs open as an album, with track titles from the disc when it has them and numbered tracks when it does not. File, Open Disc and Playback ▸ Disc ▸ Disc Tracks list the tracks.
- Added: Video CDs and Super Video CDs play, with a track list in Playback ▸ Disc ▸ Disc Tracks. Damaged sectors are skipped and counted instead of stopping the track.
- Added: Browse Network can now mount SMB, NFS and AFP shares itself. The system asks for the sign-in, and Reel never sees or keeps the password.
- Changed: The statistics panel has new lines for the rewind buffer, a followed file, the disc and the CD sector reader.
- Fixed: A Video CD file name with stray characters after its number was taken as a track.
- Fixed: A share address with an IPv6 server and a port lost its port.
- Added: The Stream to Network window has a TV (DLNA) tab that sends the playing video to a TV or receiver on your network, with pause, seek and stop. Nothing is searched for or turned on until you press Send.
- Added: Casting to a Chromecast can continue with the next items of the playlist when a file ends, and the sheet shows what comes next.
- Added: The Cast sheet warns in plain words when the Chromecast model is known not to play the video, and converts it to H.264 for that device.
- Added: The statistics panel has a row for the encoder of a conversion or stream (media engine or CPU) and rows that say when a picture format is converted in software and why.
- Added: Convert has a Deinterlace choice of Automatic, Always or Never, and Automatic looks at the pictures of the file to decide.
- Added: A video with a key picture only every few seconds is converted for streaming instead of copied, and the sheet says why.
- Changed: Animated GIF, Stream and Cast now keep the shape of videos with non-square pixels.
- Changed: 4:4:4 and 4:2:2 video that the video chip does not decode is converted in software with the right colors and spread over several cores.
- Fixed: Converting a transport stream whose sound starts a fraction of a frame before its picture no longer shifts the sound by up to 10 ms.
- Fixed: Full-range and RGB video decoded in software showed squeezed levels or no stated color matrix.
- Fixed: The long random-action self-test no longer reports a false "open files trending up" when the system loads its graphics shader libraries for the first time late in a run.
- Fixed: The same self-test no longer reports a false "threads trending up" when a failed disc open leaves the player empty for part of a run.
- Changed: The self-test can now log exactly which open files, pipes and connections appear and which action caused them, for finding real leaks.
- Fixed: The song queued to play next now gets your Audio Effects too, so its first moments no longer sound different from the rest.
- Fixed: Edit Details is now refused for a file that is still being written and for a stream in the rewind buffer, with a plain reason.
- Fixed: Copy All in Media Info now lists the programs of a broadcast stream, like the window does.
- Fixed: Quitting Reel while sending to a TV or a Chromecast now stops the stream and tells the device, instead of leaving it waiting.
- Fixed: A remembered 360° choice for a network stream is no longer stored under a key that is shared by other servers or contains a token.
- Changed: The Audio and Subtitles panes in Settings have shorter notes so they fit their window; the Dolby Digital pass-through hint is now a tooltip, and the next-episode translation switch sits with the language choices.
- Added: The Media Info export (JSON) lists the programs of a broadcast capture and which picture is playing when a file has several.
- Changed: accessibility checks no longer run by default in the test suite.

## 0.1.46 — 2026-12-19

- Added: The Library has a list view next to the grid, with sortable columns for name, duration, resolution, codec, date added, last played, size and state, plus artist, album, track, year and genre for music; your column choice is remembered, and music can be grouped by album.
- Added: Smart folders in the Library: Unwatched, In Progress, Recently Added, Videos, Music, 4K and Up and HDR are built in, and you can make your own with rules for watched state, kind, resolution, HDR, codec, folder, date added and last played.
- Added: Scanning a Library folder shows a running count and can be paused, resumed or stopped, and folders that could not be read are counted in the footer.
- Added: Library files can be revealed in Finder, removed from the Library without touching the file (and restored from the Folders menu), and files that are no longer on disk are marked as missing instead of failing when played.
- Added: Edit Details can add, rename, retime and remove chapters in MKV and MP4 files, and edits WAV and AVI tags (these formats cannot hold cover art, and WAV and AVI cannot hold chapters).
- Added: Select several files in the Library and choose Edit Details to set the same fields on all of them, with a list of any file that could not be changed.
- Added: Media Info shows bit rate for each stream, HDR details (mastering display, brightest light levels, Dolby Vision profile and level), a Compare with playback line, and can copy as text or export as JSON.
- Added: The command line takes more options: mute, random order, no video, no audio, subtitle and audio delay, aspect, crop, rotate and deinterlace, and a lone dash reads a list of files from standard input. Each one is applied as soon as the video opens, or says why it cannot be.
- Added: The log window can filter by subsystem, follow or pause, and Export Log writes a report with a diagnostic header, a time range, secrets removed and file names left out unless you include them.
- Added: Importing keyboard shortcuts asks what to do with each conflict, export writes only the keys you changed, you can search by pressing a key, and the mouse and trackpad gestures are listed.
- Added: Choose AirPlay Destination now has a shortcut, Option-Command-A.
- Changed: An unknown command line option now prints one plain sentence and exits with an error.
- Fixed: A Library folder on a disk that was ejected no longer loses its files and saved durations; it is shown as offline and comes back when the disk does.
- Fixed: Reading the headers of damaged files for the Library no longer fills the log.
- Fixed: Saving chapters into an MP4 file was refused by the safety check.
- Fixed: Album tags in WAV and AVI files were not read back after saving.
- Fixed: Exported logs could lose a web address's host name when file names were left out, and large logs took many seconds to export.
- Added: Closed captions in the newer broadcast format (CEA-708): each caption service in a stream is listed in the Subtitles menu as "Closed Captions (Service 1, English)" and so on, with the language the broadcaster names, and shows its words where and when the broadcaster timed them.
- Added: Streams that carry both kinds of captions list both. Service 1 comes first in the menu, CC1 after it.
- Added: The other closed caption channels (CC2, CC4) and the caption text channels (T1 to T4) are listed when the stream really sends something on them. Data about programs that travels beside the captions no longer shows up as a channel.
- Added: Captions are also found in DVD recordings, in older cable recordings (SCTE 20), in AV1 video and in H.266 video, and in streams opened from the network.
- Added: Subtitles > Export Captions saves the chosen captions (or a loaded .scc or .mcc file) as a .srt or .vtt file. It runs in the background with progress and a Cancel item.
- Added: Settings > Subtitle Style > "Use the caption's own style" shows the colors, italics and underlines a caption asks for. It is off by default and never makes colors brighter in HDR.
- Added: Teletext subtitles in broadcast recordings now show. Reel decodes them itself, from the subtitle page the stream names.
- Added: A small helper that decides whether captions survive a conversion or a recording and writes a .srt beside the new file when they would not.
- Changed: Choosing CC1 no longer shows text that belongs to CC2, and text channels no longer show up as captions.
- Changed: Media Info lists every caption channel and service with its language.
- Fixed: After jumping back in a video, caption services showed their words at the old, later time.
- Fixed: A caption stream with only program data on its second field listed a CC3 that was empty.
- Fixed: A cancel-delay command in a 708 caption was held back behind the delay it should end.
- Added: Spatial videos (Apple's MV-HEVC, the kind the iPhone and Vision Pro record) now decode both eyes. Video ▸ Projection ▸ 3D View shows the left eye, the right eye, both side by side, top and bottom, or red/cyan or green/magenta glasses.
- Added: A spatial video still starts as an ordinary flat picture with the left eye, and the right eye is only decoded while you pick a mode that needs it.
- Added: 3D videos that only say so inside their video stream (the frame packing message of H.264 and HEVC files) are now recognized, with the layout shown as detected and changeable in the 3D Layout menu.
- Added: Cube map videos laid out as a row of six or a column of six faces now play, next to the usual three-by-two sheet.
- Added: Video ▸ Projection ▸ Little Planet shows a 360° video as a tiny planet you can turn.
- Added: Songs can level their volume by each song's own loudness or by the whole album's loudness. The choice is in Settings, and the statistics panel says which tag it takes.
- Added: Shuffle Whole Albums now keeps the albums together in every round of Repeat All, not only the first.
- Fixed: Subtitles in a 360° or 180° video now sit at the bottom of the window instead of the bottom of a smaller, letterboxed picture.
- Fixed: Ogg files made of several files in a row (a chain) now have one running time, the right total length, and a seek lands where you asked, also after the file has played through.
- Fixed: A cube map tagged in a layout Reel cannot show (such as a 4:3 cross) now plays flat and says why, instead of drawing the faces in the wrong places.
- Fixed: A damaged or hand-typed volume tag such as plus 99 decibels can no longer make a song absurdly loud when volume leveling is applied.
- Added: Convert, Export Clip, Record and Stream to Network say before they start whether closed captions will survive, and Convert and Export Clip keep a copy of them as a subtitle file beside the new video when the encoder would drop them.
- Added: Settings, Audio now has Volume leveling uses, which picks whether Normalize Volume reads the song's own ReplayGain tag or the album's.
- Added: Settings, Subtitles has a switch to look for closed captions in network streams. It is off by default, because it opens a second connection to the same address.
- Changed: Closed captions in MPEG-2 video now survive a copy into MP4, M4V and MOV files, which Convert had assumed would lose them.
- Fixed: Edit Details for several Library files at once now refuses discs, files being recorded or converted, and files another window has open, like the single-file version does.
- Fixed: The Library no longer opens a disc folder to read its details; a disc stays one item.
- Fixed: Media Info no longer shows a network address's password or query string in its location, name or exported report.
- Fixed: A CUE sheet that lists a track at an impossible time, such as a huge minute count, no longer crashes Reel. That track is skipped and the others still play.
- Fixed: A CUE sheet made on Windows that names its audio file with a full path now finds the file next to the sheet.
- Fixed: When a CUE sheet has two tracks at the same time or tracks out of order, the title and artist shown for the playing track now match the track, instead of drifting by one.
- Fixed: Edit Details no longer refuses a title or comment that contains a hidden zero character, and it now works on a file that is opened through a link (an alias or symbolic link) without turning the link into a copy.
- Fixed: A cover picture that is small on disk but enormous when opened, a trick used to freeze apps, is now refused at once with the usual sentence.
- Fixed: If Reel is closed in the middle of an Edit Details write, the leftover hidden copy beside the file is removed the next time that file is edited.
- Fixed: In the Library, a damaged list of folders, history, smart folders or removed files is now kept as a copy named .damaged instead of being overwritten when the next change is saved.
- Fixed: Adding a folder that is itself a DVD or Blu-ray now shows it as one item instead of an empty Library, and a DVD copied without its VIDEO_TS folder shows as one item instead of one entry per part.
- Fixed: Closing the Library window or removing a folder now stops a big scan of that folder at once instead of letting it run to the end.
- Fixed: A shortcut file that writes a shifted symbol such as plus with the Shift key listed now means the same shortcut that recording the key gives.
- Fixed: A paused 360 video whose picture never arrives now lets the display rest after a few seconds instead of waking sixty times a second.

## 0.1.45 — 2026-12-19

- Fixed: A playlist file with a very long, comma-filled title line no longer freezes the app for minutes while it is read.
- Fixed: Saving a playlist now keeps file names that start with a number sign or a space, that have a colon in the first folder name, or that contain odd line-break characters. A title with a hidden line break can no longer add an extra entry when the playlist is opened again.
- Fixed: Addresses shown in the Media Info window no longer reveal a token or key in the web address.
- Fixed: More kinds of secret values in a web address (Plex tokens, API keys, auth tokens, JWT, signed-link parts) are now hidden wherever an address is shown or logged.
- Fixed: Files that use hidden entity definitions after a long comment are now refused in feeds, device lists and XSPF playlists too.
- Fixed: Next and Previous no longer skip a file that was missing earlier but is on the disk now (a drive that came back).
- Fixed: A podcast feed can only list web episodes, never a camera, a multicast address or a file server.
- Fixed: A private podcast feed typed with a user name and password still opens after Reel is restarted. The login stays in the Keychain, never in the saved list.
- Fixed: Episodes that share the same ID in a feed are now separate rows, so marking one played no longer marks the other.
- Fixed: Servers found on the network over IPv6 now open instead of leaving "Connecting" on the screen forever.
- Fixed: Switching from a Dolby Digital track to another track while Pass Through is on now turns pass-through off for that track, so the equalizer, stereo mode and volume work again.
- Fixed: Choosing UTF-16 by hand for a subtitle file without a byte-order mark now reads the usual Windows (little-endian) files correctly instead of showing garbage.
- Fixed: A subtitle download that is sent on to another page of the subtitle service still works, and one that points anywhere else, drops to plain web or carries a login is refused.
- Fixed: A server found over a local IPv6 address keeps its network interface, so Reel can connect to it.
- Fixed: Closing a window or starting another video while a network stream was still starting no longer leaves the stream listening on the network.
- Fixed: A viewer that opens a stream connection and never reads can no longer hold one of the limited connection slots forever; stalled viewers are dropped after ten seconds.
- Fixed: When a Chromecast refuses a stream or disappears during casting, the stream that casting started is now stopped too.
- Fixed: A damaged DVD or Blu-ray folder is now checked in a separate helper first, so it is refused instead of crashing the app.
- Fixed: A video with a damaged end now converts everything that could be read instead of failing the whole conversion.
- Fixed: Quitting Reel while a conversion runs asks first, then cancels it and removes its half-written hidden file; recordings in progress are closed properly.
- Fixed: Exporting an animated GIF no longer overwrites the video it was made from when you pick the same file, and a canceled or failed export keeps the file you were replacing.
- Fixed: A finished GIF now appears all at once; a half-written one is never visible.
- Fixed: Converting onto a small or removable disk no longer says "not enough free space" when there is plenty.
- Fixed: Two conversions queued for the same file name, or one aimed at a file another queued conversion still has to read, no longer replace each other; the later one gets a numbered name.
- Fixed: A copy of a file with a damaged end no longer reports a false length problem.
- Fixed: A recording that reconnects to a stream that now carries different sound or picture formats stops and keeps what it had, instead of mixing them into one file.
- Fixed: Opening a busy port you chose for streaming now fails at once with a plain sentence.
- Changed: Reel now also closes cleanly when it is asked to quit by the system: conversions are canceled without leaving half-written files and recordings are finished so they open afterward.
- Added: Convert, Export Clip, GIF export and Stream to Network now apply the Video Adjustments sliders, rotate, flip, crop and Remove Black Bars the way the window shows them.
- Added: GIF export and Stream to Network draw the chosen subtitle and the second subtitle into the picture, and say plainly which tracks are not sent.
- Added: Convert has an Opus audio preset, a picture-rate limit, an option to turn HDR into standard range, and a deinterlace switch.
- Added: A recording can stop by itself after a time or a size you choose, and can start a new file every few minutes.
- Added: Open URL has a Record in Background button that saves a network stream without playing it, and File has Stop Background Recordings.
- Added: The list of recent network addresses keeps 20, and keeps any token in the Keychain instead of in the list.
- Fixed: Convert and GIF export no longer read untagged HD video with the wrong colors.
- Fixed: A GIF of a video stored sideways, such as a phone clip, now comes out upright.
- Fixed: A recent address with a plus sign or percent code in its token opens with the token unchanged.
- Added: Audio has a Downmix menu (Stereo, Dolby Surround-Compatible Stereo, Night Downmix) that is remembered for each video.
- Added: Each output device can have its own audio delay on top of the delay for the video, and the statistics show both.
- Added: The statistics show an Audio row with the codec, channels, sample rate and bit depth, and say whether the sound was decoded here or handed to the system.
- Added: DTS and Dolby TrueHD are decoded here with the right speaker layout, and the statistics say plainly that the output does not accept pass-through.
- Added: A Blu-ray asks which title to play, with the longest one chosen, and shows each title's length, chapters and angles.
- Added: Playback has Audio and Subtitles menus for a disc, and File has Open Recent Disc with the place where you stopped.
- Added: A stream with several qualities has a Quality menu under Video, and the statistics show which one plays.
- Added: Convert can keep only the sound in one language, and can convert several files or a whole playlist at once with the same choices.
- Added: Each conversion can be paused and resumed, and a finished batch shows how many worked, which failed and why.
- Added: File has Last 30 Seconds of a Stream, which keeps the last half minute of a network stream in memory and then records from 30 seconds ago.
- Fixed: A stream with several qualities now starts at the best one instead of the first one listed.
- Fixed: A conversion that was already being canceled can no longer be shown as paused.
- Fixed: With a native-engine video the statistics no longer claim an output delay that was not applied.
- Fixed: Copy All in Media Info no longer includes a login or a token from a web address, and neither does the log window.
- Fixed: The next song in a gapless queue now keeps the delay of the sound output and the stereo fold-down saved for it.
- Fixed: A shortcut you give to Output Earlier or Output Later now stays after the output or its delay changes, and recently opened discs no longer show up as commands in the shortcut list.
- Changed: While a 360 or 3D picture is shown, Convert, Export Clip, GIF export and Stream to Network keep the flat picture and ignore turns, crops and sliders saved from before.

## 0.1.44 — 2026-12-18

- Added: 360° and 180° videos now play as a picture you can look around in. Drag to turn, scroll or pinch to zoom, and press Option-Command-R to reset the view; a small compass shows where you are looking.
- Added: Video ▸ Projection lets you pick Flat, 360°, 180°, Cubemap or Fisheye 180° by hand, and Reel reads the file's own tags to choose for you.
- Added: 3D videos (side by side or top and bottom, full or half size) show one eye by default. You can switch to the other eye, red/cyan or green/magenta glasses, or both eyes side by side.
- Added: Save Frame and Copy Frame take the view you are looking at when a 360° video is playing. Reel remembers the projection, 3D choice and view for each video, and the statistics panel shows the projection, the view and the GPU time per picture.
- Changed: While a 360° or 3D picture is shown, Video Adjustments, rotate, flip and crop are off, and the menu says why. They work again as soon as you choose Flat.
- Added: Songs now show a Now Playing page with the album cover, title, artist, album, year, track number and a line like FLAC, 24-bit, 96 kHz, 2 ch. The Mini Player and Standard Music Window are in the View menu.
- Added: Songs play gaplessly into the next one, with an optional crossfade of 2 to 12 seconds, set in Settings under Music. The equalizer, stereo mode, volume leveling and the chosen sound output carry over to the next song.
- Added: Lyrics from a matching .lrc file or the song's own tags show beside the cover, and the current line follows the music.
- Added: CUE sheets open as a list of tracks inside one album file, and a folder of music opens in album order. Shuffle Whole Albums is in the Playback menu.
- Added: Audiobooks remember the speed you last listened at, and the statistics panel shows format, cover, track join and ReplayGain for music.
- Changed: ReplayGain tags in a song are used by Normalize Volume in the Audio settings. The statistics panel says whether they are in use.
- Changed: Music with no picture updates its clock ten times a second instead of thirty, which cuts wakeups while it plays.
- Fixed: After jumping inside an MP3, AAC, Vorbis, Opus or Ogg song, the first moments could sound wrong or be a fraction of a second off. They now play correctly.
- Fixed: Raw TrueHD and MLP files showed no length and could not be jumped within. They now show their length.
- Fixed: The music page and the Mini Player's control bar are no longer cut off in a very short window.
- Changed: A song with a saved resume point or audio delay now follows the one before it without a gap. If the next song in the list is missing, Reel passes over it and plays the one after.
- Added: Songs chosen in the Library open together as one queue on the music page. Media Info shows a song's ReplayGain, CUE sheet and lyrics.
- Fixed: A paused 360 video no longer keeps the processor awake; it now idles like a paused flat video.
- Added: Reel now understands command-line options such as start and stop time, volume, speed, tracks, loop, shuffle and window size, with a short Help page and a small helper script you can link yourself from Help, Install Command Line Tool.
- Added: Window, Library shows the videos and music in folders you add, as a grid of pictures grouped by folder, with search, sorting, watched marks and drag to the playlist. A DVD or Blu-ray folder shows as one item, and web addresses never appear in it.
- Added: Media Info now shows the full details of every track, the tags, chapters and cover picture, with Copy All. File, Edit Details lets you change title, artist, album, year, track, comment and cover safely.
- Changed: Edit Details says in one sentence why it cannot run on a live source, a web stream, a disc, a file being recorded or converted, a song queued as the next one, or a damaged file. The file is never touched when a check fails.
- Added: Help, Show Log opens a live, searchable log, and Help, Copy Diagnostic Report copies versions, hardware and settings without any file names. It lists the damage Reel skipped while playing as warnings.
- Fixed: In the Library, files with the same name in different folders now read differently to VoiceOver, because the folder is part of the spoken name.
- Fixed: Videos with damaged or missing pieces now keep playing. Reel skips the bad picture or sound instead of stopping the whole file, and the statistics panel shows a Damaged Data row.
- Fixed: AVI files with a damaged index now play normally, and videos with a very low frame rate start at once instead of after many seconds.
- Fixed: A file with no picture or sound in it, such as a download that was cut off early, now says so in one sentence. When the drive under a playing file is disconnected, Reel says so plainly.
- Changed: When the video chip cannot decode a damaged stream, Reel decodes the rest of the file in software. Playback continues instead of freezing on the last good picture.
- Fixed: A paused video no longer wakes the processor twenty times a second, which saves a little battery.
- Added: Keyboard shortcuts can be changed: in Help, Keyboard Shortcuts, choose Edit Shortcuts, click a shortcut and press the new keys. Every command in every menu is listed.
- Added: If a new shortcut is already used, Reel says by what and lets you replace it or cancel. Keys that belong to macOS, such as Command-Q, are refused with a reason.
- Added: Each shortcut can be set back to its default, all of them at once, or saved to a file and loaded again. The keys of the subtitle list and of the playlist can be changed in the same window, and shortcuts never fire while you type in a field.
- Added: An AirPlay button appears in the control bar when an AirPlay destination is found, and there is a new Playback, AirPlay menu. The playback statistics show where AirPlay is sending the picture and the sound.
- Added: For videos that Reel plays itself, AirPlay sends the sound. Playback, AirPlay, Convert for AirPlay makes a copy the picture can be sent from, with the other conversions in the Conversions window, and then plays it.
- Added: Closed captions hidden inside the picture data of TV recordings (H.264, HEVC and MPEG-2) show up in the Subtitles menu as Closed Captions (CC1) and, when present, CC3. Pop-on captions appear as timed lines and roll-up captions replace each other without flicker.
- Added: Caption files in the SCC and MCC formats open like any other subtitle file, by drop, Add Subtitle File, or the same name next to the video, and Finder offers Reel for them. CUE sheets can be opened with Reel from Finder too.
- Added: A Teletext or ARIB subtitle stream now appears in the Subtitles menu, switched off, with a short reason that this build cannot decode it. Media Info lists the closed captions in a video's picture data.
- Changed: The Convert sheet and the Stream to Network sheet say that closed captions inside the picture cannot be drawn into it or sent as captions.
- Added: The statistics panel shows a Captions row with how many pictures carry captions and what reading them costs. Damaged closed-caption data is skipped and counted with the other damaged data.
- Fixed: DVB subtitle pictures in broadcast recordings are now placed on a 720 by 576 picture, as the standard says, instead of sitting a fifth too high. A seek while paused shows the caption of the new position at once.

## 0.1.43 — 2026-12-18

- Fixed: A local file the system player calls ready but never plays, such as an MP3 inside an MP4, now moves to Reel's own player after a few seconds and plays, instead of staying on a still picture.
- Added: File ▸ Open Capture Device… plays a camera, a capture card, a microphone, or a screen or window. It shows as a live source with a live pill and no timeline, and it works with Save Frame and the statistics panel.
- Added: Playback ▸ Stream to Network… sends what is playing to other devices on your network, with no re-encoding when the video can be sent as it is. It stays off until you start it, shows a Streaming pill with a Stop button, and stops when you close the window.
- Added: Playback ▸ Cast to Chromecast… finds Chromecasts on your network and plays the stream on one, with pause, resume, volume and stop.
- Added: The statistics panel shows the capture device, its format and dropped frames, and, while streaming, the viewers, the mode and how much has been sent.
- Added: Reel asks for camera and microphone access only when you open a device. If access is off, one sentence and a button take you to the right page in System Settings.
- Added: Playback > Record now works on a camera, capture card, microphone or screen window. The picture goes through the hardware encoder and the sound is kept, into a movie in your recordings folder.
- Fixed: The Record mark, the Live pill, the Streaming pill, the sleep offer and the skip pill no longer cover each other in small windows. They move out of each other's way, and the statistics panel gives way when a window is too narrow for both.
- Fixed: Streaming a DVD or Blu-ray title now works. Dolby Digital from a disc is converted so every player can read it.
- Changed: The Stream to Network sheet now says when subtitles or the equalizer are not part of the stream.
- Added: Stream to Network now sends the sound of a camera, capture card or microphone, as AAC kept in step with the picture. A microphone alone streams as sound only.
- Added: The Cast to Chromecast sheet has a position slider and a time readout. A spot the stream still holds is one jump; any other spot starts a new stream there.
- Fixed: A stream that converts an HDR10 video now keeps its mastering display and light level information.
- Changed: Next and the end of a file skip playlist entries whose file is missing, and say how many were skipped. A list with nothing left to play stops instead of looping.
- Added: File, Export Animated GIF… turns the A–B range (up to 30 seconds) into a looping GIF. Pick the width and frame rate, see a size estimate first. HDR videos are refused with a sentence, and Video menu changes are not applied.
- Added: Playback Statistics shows a Conversion row while a conversion or GIF export runs, with the speed and whether the hardware is used.
- Changed: When the native player cannot reach the sound of a stream, the note names every audio feature that is on, not only Night Mode and Dialogue Boost.
- Changed: Stream to Network and the Chromecast sheet say when Video menu changes (rotate, flip, crop, picture) are not part of the stream.

## 0.1.42 — 2026-12-18

- Added: Open URL now plays web video and audio, HLS, internet radio, RTSP cameras, FTP, multicast and playlists of stations. It keeps recent addresses with logins and tokens hidden, and tells you plainly when an address type is not supported.
- Added: A stream that drops reconnects on its own and says so in the middle of the picture. You can choose Low Latency, Normal or Long buffering in Settings, Network.
- Added: Internet radio shows the station and the current song in the window title and in the statistics panel.
- Added: A server that asks for a user name and password shows a sign-in sheet. Passwords are kept only if you tick Remember, and only in the Keychain.
- Added: File, Browse Network looks for media servers (UPnP and DLNA), file servers and cameras on your network, and plays what you pick. Nothing is searched until you say so.
- Added: File, Open Podcast Feed subscribes to a podcast and plays its episodes, and remembers which ones you finished.
- Added: The statistics panel shows the network speed, how much is buffered and how many times the connection came back.
- Added: File, Open now accepts a stream description file (SDP), so a camera or broadcast described that way plays like any other file.
- Added: A ten-band equalizer with a preamp and twelve presets. Open it from Audio, Equalizer; your own presets can be saved, and the switch keeps your curve.
- Added: Normalize Volume brings every video toward the same loudness (minus 16 by default, with a choice in Settings). It reads the loudness tags in a file or measures sampled stretches, and remembers the result for each video.
- Added: Stereo Mode in the Audio menu: Stereo, Mono, Left Only, Right Only, or Swap Left and Right. It works on every left and right pair of surround sound too.
- Added: Choose the sound output in the Audio menu or in Settings, including a new Audio tab. The list updates when a device is plugged in or removed, and Reel never changes the Mac's own default.
- Added: Pass Through to Receiver sends Dolby Digital and Digital Plus to a receiver untouched. It stays off unless a connected device lists them, and it was never heard through a real receiver.
- Added: The statistics panel shows the equalizer, stereo mode, and measured loudness with the applied gain.
- Added: A second subtitle track. Pick it in Subtitles, Second Subtitle Track; it sits at the top of the picture (or above the main subtitles) and never covers the main subtitles, the statistics or the control bar.
- Added: Subtitles, Text Encoding. Reel now works out the text encoding of subtitle files by itself (Cyrillic, Greek, Hebrew, Arabic, Japanese, Korean, Chinese and more), and you can pick another one if it guesses wrong.
- Added: Subtitles, Find Subtitles Online. It stays off until you add your own OpenSubtitles API key in Settings, and it tells you what it sends before the first search.
- Added: File, Open Playlist and Save Playlist As for M3U, M3U8, PLS and XSPF files, also by double-click or drop.
- Added: In the Playback menu: Stop After Current, Play Next, Add to Queue, Sort Playlist and Clear Playlist. The playlist panel has a search field.
- Added: Reel now plays DVD-Video and Blu-ray discs that are not copy-protected, from a VIDEO_TS or BDMV folder, a disc image (.iso), or a disc in a drive. Drop one on the window, use File > Open, or pick it from Open Recent.
- Added: A Disc submenu in the Playback menu with Play Main Title, a Titles list with lengths, Previous and Next Title, and Angle. Each title keeps its own resume position and bookmarks.
- Added: Chapters, audio languages and subtitles from a disc show up in the usual menus. The statistics panel has a Disc row that says whether the picture is decoded in hardware or software.
- Added: A DVD's own menu now shows over the picture with its buttons outlined. Arrow keys move the choice, Return presses it, and the mouse hovers and clicks; each button is also read out by VoiceOver as Button 1, Button 2 and so on.
- Added: Playback > Disc has Disc Menu, Title Menu and Go Up, which turn on when the disc has them. A new Settings choice, Open a DVD at, lets a disc start at its menu instead of the main title.
- Added: File ▸ Convert… turns any video into a smaller or more compatible file using this Mac's hardware encoders. Keep Quality only changes the container, with nothing re-encoded.
- Added: Presets for Apple devices (HEVC or H.264), smaller files (1080p or 720p), editing (ProRes) and audio only (AAC, Apple Lossless, FLAC or MP3), each with an estimated size.
- Added: HDR stays HDR when converting to HEVC, and converting HDR to H.264 tone-maps it to a normal picture.
- Added: Convert can cut to the A–B loop or to typed start and end times, pick which sound and subtitle tracks to keep, and draw a subtitle into the picture.
- Added: File ▸ Export Clip… saves the A–B loop or the part between two bookmarks, and File ▸ Extract Audio… saves one sound track without re-encoding when it can.
- Added: File ▸ Show Conversions lists every conversion with progress, time left, speed, Cancel and Show in Finder. Conversions run one at a time in the background, and a notification tells you when one finishes.
- Added: Playback ▸ Start Recording (⇧R) saves what is playing from now until you stop it, with a red mark in the corner. Live streams are copied untouched, and copy-protected streams cannot be recorded.
- Added: Settings ▸ Export chooses the recording folder, the live file type and how conversions notify you.
- Added: Reel checks every converted file by opening it again, and says plainly when a track cannot go into the chosen file type.
- Added: Convert applies the rotation, mirror and crop you set in the Video menu to the new file. The sheet says plainly when Video Adjustments sliders are not applied.
- Changed: Music files played a little faster or slower now use the system's music-quality pitch correction. Pitch stays put at every speed.
- Changed: A disc that is copy-protected now says so in one plain sentence and does not play. Reel never tries to unlock one.
- Changed: Settings now has a sidebar with the panes grouped as General, Picture and Sound, Subtitles, and Files and Network. All eleven panes fit the window.
- Fixed: A server that cannot resume a download no longer replays the first seconds of a file after a drop.
- Fixed: Translate Subtitles and Sync Subtitles to Sound said a text track in an MP4 could not be read when the native player was in use.
- Fixed: Opening a whole disc again goes back to the title you left, at the place you left it, instead of starting the main title over.
- Fixed: Converting, exporting a clip or recording a DVD or Blu-ray title now works. Chapters from the disc are kept in the new file, and a recording of a DVD no longer stops with "Invalid argument".
- Fixed: A playlist file that lists a disc title keeps the title number when it is saved and read back.
- Fixed: Subtitles in MP4 files could not be copied into a Matroska file; they are now converted to SRT.
- Fixed: Recording or converting a web stream that is also playing could drop the playing window's connection details. It no longer does.
- Fixed: A disc always plays with the extended engine, also when Settings says Always Native.
- Fixed: A DVD menu's buttons now follow the picture when it is rotated, mirrored or cropped.

## 0.1.41 — 2026-12-17

- Added: a Video menu with Video Adjustments (Option-Command-V). Brightness, contrast, saturation, hue and gamma sliders change the picture live, with a switch to compare, a Reset for each slider and a few presets.
- Added: Sharpen, Denoise and Deband filters in Video Adjustments. They are off until you move them.
- Added: Video, Rotate Right and Rotate Left, Flip Horizontal and Flip Vertical, with keys. The window changes shape to match and subtitles stay upright.
- Added: Video, Crop with 16:9, 4:3, 1.85:1, 2.39:1 and 1:1, and Remove Black Bars, which finds the bars itself and leaves dark scenes alone.
- Added: Video, Deinterlace now lets you choose Automatic, On or Off, and the Bwdif or Yadif method.
- Added: a Video processing line in Playback Statistics that says whether the picture is untouched or adjusted on the graphics chip.
- Added: Reel remembers the adjustments, rotation and crop for each video. A Video tab in Settings can apply one look to every video and forget the saved ones.
- Fixed: a translation or a spoken-words subtitle that stopped answering could leave Reel waiting forever. It now gives up after a time limit and says so.
- Fixed: a video that could not open in the middle of a playlist stopped the whole list. It is now skipped.
- Fixed: a menu item's short reason could stay on screen after the reason had changed. It now updates.
- Fixed: when the speech service was slow to answer, Sync Subtitles said there was no speech model for the language. It now says the service is not answering and asks again by itself.
- Fixed: Picking another sound track could leave Sync Subtitles saying no speech model was installed. The menu now follows the track you picked.

## 0.1.40 — 2026-12-17

- Fixed: if the picture of the last video was slow to clear, the next video could fail to open at all. It now waits one second at most and opens anyway.
- Fixed: a video changing in one window could be held up by another window's picture being cleared. Each window now waits only for its own.
- Fixed: a subtitle file opened as if it were a video showed an empty player. It now says Reel does not recognize it.
- Fixed: Open Another on the can't-play card opened a new window and left the old one behind. It now uses the same window.
- Fixed: files that could not be opened were added to Open Recent. Only files that open are added now.
- Fixed: a file Reel cannot read said only that it could not open it, and a web address that could not be reached sounded like a missing file. Each now says what is wrong in plain words.
- Fixed: the Keyboard Shortcuts list could include keys that belong to the system or to other apps, such as full screen, window tiling and Services. It lists only Reel's own now.
- Fixed: the short reason for a command that is off did not show for commands inside Bookmarks, A–B Loop, Speed and Sleep Timer. It does now.

## 0.1.39 — 2026-12-17

- Added: Help has a new Keyboard Shortcuts window (Command-/) that lists every key, menu shortcut and trackpad gesture, grouped by menu, with a search box.
- Added: What's New now lists the newest version first and groups each version into Added, Changed and Fixed.
- Added: when a menu item is off, pointing at it now shows a short reason, such as "Open a video first".
- Added: a video that cannot be opened now says why in plain words and has an Open Another button.
- Changed: the bookmark commands moved into Playback, Bookmarks. Their keys are the same.
- Changed: the loop start, loop end and clear commands moved into Playback, A–B Loop. Their keys are the same.
- Changed: Go to Time moved up next to the skip and frame commands. It is still Command-J.
- Changed: Back 1 Minute and Forward 1 Minute are now called Skip Back 1 Minute and Skip Forward 1 Minute, like the other skip commands.
- Changed: Save Current Frame is now Save Current Frame As, so it matches the other Save commands. It is still Command-S.
- Changed: Playback Statistics moved up beside the playlist and transcript in the View menu, and now reads Show or Hide Playback Statistics.
- Changed: the Subtitles menu now lists Off and the subtitle tracks first, and the Audio menu lists the audio tracks before Next Audio Track.
- Changed: the Find commands for the transcript are now grouped together at the end of the transcript items in the View menu.
- Changed: the gesture switches and several notes in Settings now use the same words as the menus and the shortcut list.
- Changed: the welcome screen button is now Open URL…, like the menu item.
- Fixed: the Now Playing card kept showing a video after you removed it from the playlist. It now clears.
- Fixed: closing a window while its video was still opening could leave that video playing with no window. It now stops.
- Fixed: going to the next video in a playlist sometimes made a second picture surface, which used extra memory and threads. It now always reuses the first.

## 0.1.38 — 2026-12-17

- Changed: Remove Bookmark is now Option-Command-B. Option-Command-D hides the Dock on every Mac, so it never reached Reel.
- Fixed: two windows playing the same video could erase each other's bookmarks. Each change now starts from the bookmarks that are saved.
- Fixed: a bookmark named with just its time showed the time twice. It now shows the time once.
- Fixed: holding down the bookmark keys made VoiceOver read a long queue of messages. It now speaks the first and the latest.
- Fixed: a damaged bookmark list with a huge time could close Reel, and a huge one could hold up opening a video. Both are ignored now.
- Fixed: bookmarks on a web video were lost when its link was signed again with a new key or expiry. They now stay with the video.
- Fixed: Go to Time did not understand full-width, Arabic or Hindi digits, or a decimal comma. It now takes 1,5m and the same times typed on those keyboards.
- Fixed: Sync Subtitles refused subtitles that were exactly ten minutes off, by a few hundredths of a second. It now applies them.
- Fixed: subtitles that begin minutes into the film made Sync say that part of the file fits elsewhere and listen for longer. It now treats them like any other fix.
- Fixed: closing a video could, rarely, leave it marked as playing, and a late play or jump could start it again. A closed video now stays closed.

## 0.1.37 — 2026-12-17

- Added: Go to Time in the Playback menu (Command-J). Type a time like 1:23:45, 83:45, 5025 or 1h23m, or start with plus or minus to jump from where you are.
- Added: bookmarks. Add Bookmark (Command-D) marks the moment, Add Bookmark with Name asks for a name, and the Bookmarks menu lists them and jumps to one.
- Added: Next Bookmark and Previous Bookmark, Remove Bookmark, Remove All Bookmarks and Export Bookmarks in the Playback menu. Export writes a chapters file or a spreadsheet file.
- Added: bookmarks show as small orange markers above the timeline. Pointing at one shows its name, and VoiceOver can list them and jump to them.
- Added: bookmarks are kept for each video, even if you rename or move the file, and they come back the next time you open it.
- Changed: Sync Subtitles to Sound now finds subtitles that are off by up to ten minutes. Before, it gave up past one minute.
- Changed: syncing no longer touches the subtitle delay you set by hand. The fix is kept apart from your delay, so you can still nudge it up to a minute either way.
- Fixed: Undo after a second sync now keeps the first fix remembered for the next time you open the video.
- Fixed: a translation carried over from the last episode, asked for while a sync was running, was refused and forgotten. It now starts when the sync ends.
- Fixed: choosing Generate then Translate in one go did not hold the subtitle turn while Reel looked up the languages, so a sync could slip in.

## 0.1.36 — 2026-12-17

- Fixed: syncing subtitles a second time now looks at the timing you see. It finds nothing to fix when they are already right, and it counts a delay you set by hand.
- Fixed: Undo after a second sync now goes back to the first sync instead of to no fix at all.
- Fixed: a subtitle file that you edited or replaced kept the old sync fix because the name was the same. The fix now comes back only for the same subtitles.
- Fixed: a translation of synced subtitles ran at the wrong speed. It now keeps the fix.
- Fixed: choosing the video's own subtitle track again after syncing it showed it at the wrong speed. Reel now shows the synced copy.
- Fixed: the times in the transcript list, in what VoiceOver reads and in a copied transcript ignored the sync and the subtitle delay. They now match when each line is shown.
- Fixed: saving synced subtitles after a large shift to earlier left empty lines stacked at the very start. Lines that end before the video begins are now left out.
- Fixed: choosing another sound track did not check whether Reel has a speech model for its language, so Sync could stay unavailable or available by mistake.
- Changed: when a video has several sound tracks, the Sync window now says which one it listened to.
- Changed: a speed fix that is not a standard film speed is no longer called high confidence on the first listen. Reel listens to more of the video before it applies one.
- Changed: Sync, Generate Subtitles and Translate Subtitles now take turns in a window, and the Subtitles menu says so. Before, one could switch the subtitle in use and stop another.
- Changed: the line in the Sync window about matching by when speech starts and stops is shorter, so it always fits.

## 0.1.35 — 2026-12-16

- Added: Subtitles > Sync Subtitles to Sound listens to a few stretches of the sound on your Mac and fixes subtitles that are late, early, or run too fast or slow. It then offers Keep or Undo, and it never changes your subtitle file.
- Added: after a sync you can save the corrected subtitles as a new file, and Reel remembers the fix for that video and subtitle.
- Added: the statistics panel shows the applied sync.
- Fixed: Generate Subtitles and Sync could stop with an error about overlapping audio on some videos. They now run on every video.
- Fixed: a quick second jump in the transcript after a long one stopped the list from following the playing line.
- Fixed: scrolling the transcript by hand during a long jump let the jump pull the list away. Your scrolling now wins.
- Fixed: when several lines arrived above your place at once, the transcript moved only half as far as it should. It now keeps your place.
- Fixed: Command-A did nothing in the transcript. It now selects every line.
- Changed: VoiceOver now reads "line 5 of 200" on each transcript line and offers actions to jump to the playing, first and last line and between matches.

## 0.1.34 — 2026-12-16

- Fixed: jumping far in the transcript, as when you click a search match or press Follow, could hold up the picture for a moment on a 4K film. It now builds a few lines at a time and stays smooth.
- Fixed: Escape in the transcript search closed the whole panel. It now clears the search first, then leaves the field, then closes the panel.
- Fixed: lines that arrive while subtitles are being generated or translated moved your place and cleared the selected line. Your selection, search position and view now stay where they were.
- Fixed: choosing another subtitle track left the Follow button and its pause from the old track. Following now starts again for the new track.
- Fixed: changing the subtitle delay while paused did not move the playing line. It now moves at once.
- Fixed: closing the transcript or playlist with the pointer over it kept the controls on screen. They now hide again.
- Fixed: the search field shrank to a sliver in the narrowest panel. It now hides the count and arrows first and keeps room to type.
- Fixed: the playing line in the transcript read dimmer than the others. It is now the brightest, with a colored marker and tint.
- Fixed: searching for an emoji did not find it with a skin tone. It now does.
- Fixed: the statistics panel could show the previous file's numbers for a moment after you opened another file. It now clears at once.

## 0.1.33 — 2026-12-16

- Added: View > Show Transcript lists the subtitles you are watching, follows the line being spoken, and jumps there when you click a line. It shares the side slot with the playlist.
- Added: search the transcript, with the matches counted, and press Return or Command-G for the next one.
- Fixed: holding the volume key made VoiceOver read out every step. It now reads the first and the last.
- Fixed: center messages stayed on screen while a menu was open. They now go away on time.
- Fixed: long center messages touched the window edges in the smallest window. They now keep a margin.
- Fixed: Continue Watching faded its edge when nothing was cut off. It now fades only when a card is.
- Fixed: a translation that was stopped by another one at the same moment showed a framework error. It now says so in words.

## 0.1.32 — 2026-12-16

- Fixed: Traditional Chinese subtitles, and subtitles tagged Norwegian, are now recognized as such, so translating from or into them finds the right language.
- Fixed: when Reel could not translate a single line, it saved the untranslated text as if it were a translation. It now says that nothing could be translated.
- Fixed: choosing Off or another subtitle track while subtitles were still being generated for a translation was undone when the translated lines arrived. Your choice now stays.
- Fixed: after you edited a subtitle file, Reel still offered the translation of the old version. It now offers a translation only for the file as it is.
- Fixed: Japanese, Chinese and Thai sentences that span several subtitle lines were split in the middle of a word. They now split between words.
- Fixed: stopping a translation and starting another one right away could fail with an error about a canceled translation. The new one now starts cleanly.
- Fixed: long messages in the middle of the window, such as the one after a finished translation, disappeared before you could read them. They now stay long enough to read.
- Fixed: short messages in the middle of the window, such as the volume, were as wide as the longest ones. They now fit their words.
- Changed: the lines that explain why Translate Subtitles is unavailable are shorter, so they no longer make the Subtitles menu very wide.
- Changed: the message when a video has no speech to translate now says so plainly.
- Changed: the Translate Subtitles window uses the same size of language pickers as the Generate Subtitles window, and the pill that offers to keep watching has the same height as the Skip pill.
- Changed: when more videos in Continue Watching are past the edge, they now fade out instead of being cut off in the middle of a title.

## 0.1.31 — 2026-12-16

- Added: Subtitles ▸ Translate Subtitles… turns the subtitle track you are watching into another language, entirely on your Mac. It works on a track inside the video, a file you loaded, or one Reel generated, and the words are never sent anywhere.
- Added: a small window shows the language of the subtitles (taken from the track, or worked out from its text), the language you want, and whether that pair is already on your Mac. The language you want starts as your preferred subtitle language from Settings, else your Mac's language.
- Added: if a language pair is not on your Mac, the window says so and offers to download it through the system's own download window. Nothing is ever downloaded until you press the button.
- Added: the result is added as a new track such as "English (translated from Japanese)". Reel starts at the place you are watching, so translated lines show within seconds, then does the rest.
- Added: tracks made of pictures (such as DVD and Blu-ray subtitles) cannot be translated, and the menu says why.
- Added: a sentence that is split over several subtitle lines is translated as one sentence, and the result is shared back across the same lines in proportion, so the timing, the number of lines and their order never change. Speaker dashes, music notes and bracketed sound descriptions such as [door slams] are kept, and lines that are only music or numbers are left alone.
- Added: while translating, the menu shows "Translating… 42%" with a Cancel item, and the statistics panel shows a Translation row with the language pair and the speed.
- Added: a translation is saved for that video, so reopening the file (even renamed or moved) offers it at once.
- Added: Subtitles ▸ Save Translated Subtitles As… writes a SubRip or WebVTT file wherever you choose, and Remove Translated Subtitles deletes it. The subtitle delay and the Subtitle Style settings apply to it like to any other track.
- Added: a video with no subtitles at all can be generated and translated in one step: choose Translate Subtitles…, and Reel makes the subtitles from the sound first and starts translating by itself as soon as they are ready.
- Added: Settings ▸ Subtitles has a switch (off) to translate the next episode's matching track the same way you translated the last one, when that language pair is already on your Mac. With the switch off, the next episode simply starts with the original track.
- Fixed: stopping a second run of Generate Subtitles, or a second run that failed, left only the few lines made so far where a complete list had been. The complete list now comes back.
- Fixed: choosing Off or another subtitle track right after pressing Generate was undone a moment later, when the first generated lines arrived and switched themselves on. Your choice now stays; the new track waits in the menu.
- Fixed: generating subtitles for a very long recording got slower and slower, because the whole transcript was cut into lines again after every few words. A six-hour sound took more than six minutes of full processor time and now takes about two seconds.
- Fixed: a video whose sound stops long before the picture does (a cut-off or damaged file) was announced as having complete subtitles. Reel now says where the sound stops and that the subtitles cover what could be heard.
- Fixed: the saved copies of generated subtitles were never cleaned up and grew with every video. Reel now keeps the 200 most recently used and removes the oldest, and it ignores a saved file that is far too big or holds lines with impossible times, so a damaged file can no longer leave a line on screen for ever.
- Fixed: saving subtitles (Save Generated Subtitles As…, or the saved copy) with a line whose time was not a proper number could stop Reel. Such times are now written as zero or the longest time the file format holds.

## 0.1.30 — 2026-12-16

- Added: Subtitles ▸ Generate Subtitles… writes subtitles for a video that has none by listening to its sound with the speech recognition built into your Mac. Nothing leaves your Mac: the sound, the words and the file name are never sent anywhere.
- Added: pick the language the people speak. It starts with the language of the audio track you are listening to, else your Mac's language.
- Added: reel starts at the place you are watching, so the first subtitles appear within seconds, then fills in the rest of the video, much faster than the video plays. Generating does not slow down the picture or sound.
- Added: a track called Generated (English), or the language you chose, shows up in the Subtitles menu as soon as the first lines exist. It works like any other subtitle: the subtitle delay and the Subtitle Style settings apply, and Reel remembers the choice for the video and for the next episodes.
- Added: while it works the menu shows how far it is ("Generating… 42%") with a Cancel item, and a short message tells you when it is done or why it could not finish.
- Added: if the language's model is not on your Mac yet, the window says so and offers to download it. Nothing is ever downloaded without you pressing the button.
- Added: when Reel finishes generating subtitles it keeps them for that video, so the next time you open the same file (even renamed or moved) the Generated track is offered at once. Subtitles ▸ Remove Generated Subtitles deletes them, and Subtitles ▸ Save Generated Subtitles As… saves a subtitle file (SubRip or WebVTT) wherever you choose. Reel never puts a file next to your video by itself.
- Added: while subtitles are being generated, the statistics panel shows a Subtitles row such as "generating on device · 3.2× real time".
- Fixed: the volume jumped by a fifth of the whole range for every tiny scroll step of a mouse with smooth scrolling (a driver or high-resolution wheel that sends small steps), so scrolling up or down over the picture slammed the volume to maximum or zero. Small steps now move the volume in proportion, like a trackpad does; a notched wheel is unchanged.
- Fixed: Reel did not recognize episode numbers written as "Show E05", "Show Ep 5" or "Show EP07", fansub numbers with a version such as "Show - 06v2", or four-digit numbers such as "One Piece - 1002", so those episodes did not get the sound delay, subtitle delay and picture size you set on the last one. They do now. Years and picture sizes (2019, 1080p) are still not taken for episode numbers.
- Fixed: shows whose name starts with a number, such as "24" or "9-1-1", lost their name when Reel decided which files belong together, so two different shows in one folder were treated as one series and shared their timing and picture settings. Each show now keeps its own.

## 0.1.29 — 2026-12-16

- Fixed: with a mouse that has a notched wheel, one sideways click (or one shift-scroll) could jump the video by as much as 30 seconds. A sideways wheel click now always moves exactly 5 seconds, and the wheel still changes the volume up and down.
- Fixed: a sideways wheel click on a video whose length is not known, such as a live stream, showed a "+5 s" message although nothing could move. It now does nothing and says nothing.
- Fixed: a pinch or a volume scroll that was still going when the playlist moved on to the next video carried on into the new video: the zoom of the old picture was applied to the new one and saved as its picture size (and for that folder's next episodes too), and the volume kept moving. A gesture now ends when another video opens.
- Changed: when you open a file from a folder that is not the next episode, such as the extras that sit next to a film, it now takes only your audio and subtitle language choices from the last file. The timing, picture size and speed you set on one file are carried only to the next or previous file of a playlist and to files with the same series name and an episode or part number. Choices you made more than 30 days ago are no longer carried at all.
- Changed: the Window, Gestures, Engine and Subtitles tabs of Settings are laid out in titled groups with their explanations below each group, so every tab looks alike and nothing is crowded. The Gestures tab now says that a mouse wheel moves 5 seconds a click and that the three-finger swipe needs the matching trackpad setting in System Settings.

## 0.1.28 — 2026-12-16

- Added: the next episode starts the way you left the last one. When you open a video that has no choices of its own from a folder where you recently watched another one (or when the playlist moves on to the next episode), Reel gives it the audio track, subtitles, sound and subtitle timing and picture size you chose on the last episode. Tracks are matched by what they are, not by their place in the list: the same language, the same sound layout (5.1 or stereo), full subtitles for full subtitles and forced ones for forced ones, and a commentary track is only chosen again if a commentary was what you chose. If the new video has nothing like it, your language settings decide and nothing is said. When something was carried, one short message tells you, such as "Using English 5.1 and English subtitles from the last episode". Choices you made for a video itself always win. Settings ▸ Playback has a switch for it (on) and another to carry the playback speed too (off). Reel keeps this for the last 200 folders, filed under a code instead of the folder name.
- Added: trackpad gestures over the picture. Scroll sideways with two fingers to move through the video (a time shows in the center while you do, and the video lands exactly where your fingers lift; coasting afterwards does nothing), scroll up and down with two fingers to change the volume, pinch to zoom the picture from 50 to 300 percent (it clicks into place at 100 percent), double-tap with two fingers to switch between Fit and Fill, and swipe with three fingers to go to the next or previous video of a playlist (off until you turn it on). Each has its own switch in the new Gestures tab of Settings. Gestures never act over the control bar, the playlist or statistics panel, or the skip buttons, while you type, or while you drag the window or the timeline, and every one has a menu item and a key as before.
- Changed: Settings has two new tabs, Window and Gestures. Remember window size, Open several files as one playlist, Pause when minimized, the statistics switch, Interface HDR brightness and Hide controls after moved from the crowded Playback tab to Window, so every tab fits without scrolling.
- Fixed: when a video in Continue Watching has been deleted, Reel removed its saved picture in the part of the program that draws the window; it now does that in the background, like every other picture operation, so a slow disk cannot make the welcome screen stutter.

## 0.1.27 — 2026-12-16

- Fixed: the welcome screen could freeze for a long time when a video in Continue Watching, or a recent file, lived on a network share or disk that had stopped answering. Reel now looks for those files in the background and gives up after two seconds, so the window always opens at once and the cards for files that do answer appear a moment later.
- Fixed: Continue Watching tried over and over to read the length of a file that could not be opened, which kept the disk and the processor busy for as long as the welcome screen was showing. A file like that is now tried once.
- Fixed: the same video reached through two paths (for example through a shortcut link) showed as two Continue Watching cards. It is now one card, and the picture saved for a video that has been deleted is removed.
- Fixed: one video that never answered could keep the pictures of every card behind it from appearing. Each picture now has its own time limit.
- Fixed: the Skip Intro or Skip Credits button could end up on top of the Playback Statistics panel or the playlist panel in a small window. It now moves beside or above them, or stays away when there is no room (the Playback menu item and the K key still work).

## 0.1.26 — 2026-12-16

- Added: Continue Watching on the welcome screen. Up to eight videos you have started but not finished (watched at least 2 percent and no more than 95 percent) show as cards with a picture from the spot where you stopped, the name, a progress bar and how long is left, such as "32 min left". Click a card to carry on, or right-click it for "Start from Beginning" and "Remove from Continue Watching". The arrow keys move between cards. The row is hidden when "Resume where playback stopped" is off, and Settings ▸ Playback has a switch to hide it on its own.
- Added: Skip Intro, Skip Recap and Skip Credits. When a chapter is named like an intro, opening, recap, previously-on or credits chapter, a button appears in the lower right while that chapter plays, and clicking it (or pressing K, also in the Playback menu) jumps to the end of the chapter. At the end of the last chapter of an episode it offers Next Episode instead. Skipping credits right at the end waits for nothing, a skip can be undone for 5 seconds, and the timeline shows these chapters with a faint teal tint. Settings ▸ Playback can skip intros and recaps, or credits, by itself, with a "Watch Intro" button for a few seconds instead.
- Fixed: with the sound set to play more than a second later than the picture, jumping to another spot or restarting the sound left that long a stretch of silence. The sound now starts right at the new spot, with no gap, and the jump takes no longer than before.
- Fixed: the Sleep Timer did not pause a video when the Mac went to sleep before the time ran out and woke up after it; the video started playing again on wake. It is now paused.
- Fixed: the Sleep Timer's End of Current Video now stops at the end of an A-B loop instead of looping on.
- Fixed: pressing Keep Watching several times added the time several times. It now adds it once.
- Fixed: stepping the volume with the arrow keys could end a hair away from the level it should reach (for example 29.99 percent), and the slider could not be set to exactly 100 percent. The levels are now exact and the slider snaps to 100 percent.
- Fixed: for videos that cannot be played louder than 100 percent (streams the system player handles), the volume slider no longer offers the boost range; it stops at 100 percent and a message explains why.

## 0.1.25 — 2026-12-16

- Added: the volume can go above 100%, up to 200%. The volume slider now runs to 200% (a small tick marks 100%, and the slider turns orange above it, at the same size as before), the up and down arrow keys keep going past 100%, the center message shows the level ("150%"), and Reel remembers it. Louder than 100% adds the extra gain to the sound itself and a limiter keeps everything below full scale, so it never clips; at 100% and below nothing changes. Playback Statistics has a "Volume boost" row with the gain being applied, and Dolby Digital tracks are decoded by Reel while the volume is above 100%.
- Added: Playback ▸ Sleep Timer with Off, 15, 30, 45, 60 and 90 minutes, and End of Current Video. When it runs out, the volume fades out over the last 10 seconds, every window pauses (nothing closes), the volume comes back to your setting and a message says so. A minute before, a message warns you, and a key press or click in that minute shows a "Keep Watching" button that adds the same amount again. The menu shows a checkmark on the running choice and the time left on its own line. End of Current Video stops at the end of the video instead of going on to the next one in the playlist. The timer is for the whole app, carries on across a playlist, and starts off again every time Reel is opened.
- Fixed: with the sound set to play later than the picture (a positive audio delay), jumping to another spot, or turning Night Mode, Dialogue Boost or the volume boost on or off, left up to that delay of silence at the start of the new spot. The sound now starts at once.
- Fixed: in the system player, Night Mode carried the loudness of the scene before a jump into the scene after it, so a quiet scene after a loud one stayed too soft for almost a second. It now starts fresh after every jump, like the other player does.
- Fixed: Night Mode and Dialogue Boost silently did nothing for streams that the system player cannot process (HLS) and for files without sound; the Audio menu now says so.
- Fixed: a single damaged sample of absurd size in a stream could pull Night Mode down so far that the sound was almost silent for seconds (in the worst case for a long time). It is now treated like any other very loud sample.
- Fixed: the "Night mode" row in Playback Statistics showed the gain of sound that had been prepared up to a couple of seconds ahead, so it moved before the scene did. It now shows the gain of the sound you are hearing, and while paused it says when the number only appears during playback.

## 0.1.24 — 2026-12-16

- Added: Night Mode in the Audio menu (also in Settings ▸ Engine). Quiet passages come up and loud ones are held down, so a movie with whispered dialogue and loud explosions can be watched at low volume, and nothing leaves above full scale. It works the same in both players, applies to the video that is playing at once, and is remembered for every video.
- Added: Dialogue Boost in the Audio menu (also in Settings ▸ Engine). On surround sound (3.0, 5.1, 7.1 and so on) the center channel, where most speech sits, is raised by 5 dB; on a stereo downmix it is raised before the channels are folded together. Stereo and mono tracks have no center channel, so the menu says that and nothing changes.
- Added: with either switch on, Playback Statistics shows a "Night mode" row with the gain it is applying right now and a "Dialogue boost" row with what it found, and the decode test command prints the same.
- Changed: while Night Mode or Dialogue Boost is on, Dolby Digital and Digital Plus tracks are decoded by Reel instead of the system so the processing can apply; they go back to the system decoder when both are off.
- Fixed: subtitles built into MKV files (SRT and WebVTT) lost words after a "<" sign: "a < b and c > d" showed as "a  d", and a speaker label such as "<Name>:" disappeared. They now show as written. Text in angle brackets in embedded SSA/ASS and MP4 timed-text subtitles is no longer removed either.
- Fixed: opening a subtitle file by itself while its video is already playing in another window put that video in a second window; the subtitle now joins the window that has it, and that window comes forward.
- Fixed: a folder whose name ends like a video ("Season 1.mkv") is no longer treated as a video when it is dropped or opened with other files.
- Fixed: a file opened in the instant the Mac was going to sleep could stay frozen after waking; and a window that closed while the Mac was waking could still be called back.

## 0.1.23 — 2026-12-16

- Fixed: after opening many files in one session, the Mac could briefly spawn dozens of extra background threads whenever you came back from an idle display. Reel now listens for sleep and wake once for the whole session instead of once per opened file.
- Fixed: opening a subtitle file by itself (File ▸ Open, a drop on an empty window, or a double-click in the Finder) while nothing is playing no longer does nothing. If a video with a matching name sits next to it, that video opens with the subtitle; otherwise Reel tells you to open a video first.
- Fixed: subtitle text containing angle brackets now shows as written. Lines like "a < b", "I <3 you", "<Name>: hello" or "<unknown>" used to lose words or disappear entirely (a WebVTT line of just "<3" was dropped). Real formatting tags (italic, bold, font, WebVTT voices and colors) are still removed.
- Fixed: picture subtitles (DVD and Blu-ray style) with a large negative delay, such as −12 s, now appear on time instead of a few seconds late.
- Fixed: choosing a new aspect ratio (or moving to the next file of a playlist) while in full screen now reshapes the window when you leave full screen; before, the window kept the old shape.
- Changed: dropping or opening more than 10 files at once with "Open several files as one playlist" turned off now opens one window with a playlist and says so, instead of opening a separate window for every file.
- Changed: Reel no longer checks the display's HDR brightness once a second for a window you cannot see (minimized, hidden or closed); it starts again the moment the window is back.

## 0.1.22 — 2026-12-16

- Fixed: the playback statistics panel no longer covers the subtitle. When the panel reaches down to the subtitle the text moves to the right of it; in a window too small for that, the panel shows fewer rows (or hides) instead.
- Fixed: with two windows playing at the same time, the media keys, AirPods and the Control Center card no longer switch back and forth between them every second. The window you started playing most recently keeps them.

## 0.1.21 — 2026-12-15

- Changed: the Interface HDR setting now covers the whole player interface, not just a few highlights. On an HDR display every label, time readout, title, button and icon, the timeline, the hover preview, center messages, the statistics panel, the playlist panel, error and empty states, borders and the welcome screen are drawn brighter than white at the level you chose, and colored marks keep their color.
- Changed: with Maximum, every part of the interface now uses the display's full HDR brightness; Subtle and Bright still fade in with the controls and still switch off with Reduce Motion, Reduce Transparency, Increase Contrast or Low Power Mode. With Off, or on a display without HDR, nothing looks different from before.
- Changed: the setting is now called "Interface HDR brightness" in Settings ▸ Playback. Subtitles, the video itself, the system's own menus and the title bar are deliberately not affected.

## 0.1.20 — 2026-12-15

- Added: Interface HDR highlights have a new Maximum level, and it is now the setting in use. The timeline, play button, active controls, HDR badge and the other highlights sit at the display's full HDR brightness at all times: no fade when the controls appear, no dimming after a moment, and Low Power Mode or the Reduce Motion, Reduce Transparency and Increase Contrast settings no longer turn them down. Colored highlights keep their color at that brightness. Off, Subtle and Bright are still in Settings ▸ Playback.

## 0.1.19 — 2026-12-15

- New: View ▸ Fill Window crops a video to fill the window, and Zoom In / Zoom Out magnify it in small steps (⌘+ and ⌘−).
- New: View ▸ Aspect Ratio fixes videos whose shape is wrong (16:9, 4:3, 2.39:1, 1.85:1). Fit is still the default, and each video remembers its own choice.
- New: surround sound (5.1 and 7.1) can now play as Spatial Audio on the built-in speakers and AirPods, and goes out as separate channels to a surround receiver.
- New: hovering the timeline shows the chapter's name above the time, and the statistics panel shows which chapter you are in.
- New: the statistics panel shows the sound's layout, the output device and the picture framing.
- The media keys, AirPods, Control Center and the Lock Screen now control the window you played most recently, show a picture from the video, and keep the right position after seeking, changing speed or waking the Mac.
- Chapter ticks on the timeline no longer crowd together, and chapter lists that are out of order, duplicated or past the end of the movie no longer produce odd ticks or menu entries.
- The stereo downmix of loud surround mixes no longer distorts.
- 7.1 surround channels are labeled correctly for the system, and layouts with more than 8 channels keep surround as 7.1 instead of collapsing to stereo.

## 0.1.18 — 2026-12-15

- Dolby Digital and Digital Plus audio with front and two surround channels now plays all four channels.
- Moving the audio well ahead of the picture (for example −3 s or −5 s) no longer freezes playback for a second and a half at the start and after every seek.
- An audio-only MP4 holding MP3 no longer sticks on "Loading"; it plays. Any file the system player never opens now falls back to Reel's own player after a few seconds.
- The welcome window's recent list hides files that were moved or deleted, and files on a drive that comes back are listed again without relaunching.

## 0.1.17 — 2026-12-15

- Playing, pausing or seeking while your Mac goes to sleep no longer leaves playback frozen or throws you back to the earlier spot when it wakes.
- Quitting Reel with ⌘Q while a video plays now remembers your place for next time.
- Finder aliases to videos now play.
- Dropping a file with no extension onto the window now plays it, like File ▸ Open does. Dropping only a subtitle file on an empty window is refused instead of ignored.
- For audio files, Actual Size, Half Size, Double Size, Fit to Screen, Previous/Next Frame and Picture in Picture are now dimmed. The size items are also dimmed in full screen.
- Finder's Open With and the Dock icon now recognize more video, audio and subtitle formats Reel can play.
- Turning on "Show playback statistics" in Settings now shows it in windows that are already open.
- Open Recent no longer lists files that have been moved or deleted.

## 0.1.16 — 2026-12-15

- Transport-stream (.ts) videos no longer fail to start when you reopen them or skip around quickly.
- Subtitles built into a video now still show when you shift them earlier by several seconds.
- Subtitle text no longer slides off the top of a small window when the size and margin are at their largest.

## 0.1.15 — 2026-12-15

- Fixed a rare freeze when skipping around in MKV, WebM, AVI and similar files.
- Fixed pressing Play at the end of an MP4 or MOV sometimes jumping back to the start instead of the spot you had just chosen.
- In small windows the playlist panel now always shows at least two full rows, and subtitles no longer cover it.
- FLV videos now start from their first frame instead of skipping the first second or so.
- Mirrored videos now show, thumbnail and save as mirrored instead of upside down.
- Subtitles with no duration no longer stay on screen forever.
- Subtitle files with one bad character no longer turn into garbled text.

## 0.1.14 — 2026-12-15

- When a video that started in the basic player is handed to the extended player partway through, it now keeps your place, your chosen audio track and your subtitle choice, including Off.
- Damaged Dolby Vision files no longer have each decoding error counted twice.
- Hand-edited preference files with impossible numbers no longer cause odd volume, subtitle sizes or skip times.
- The volume or speed pill no longer lands on top of the statistics panel.
- In a narrow window, subtitles no longer cover the playlist footer.
- Panels have a soft edge shadow so they stand out over bright white video.

## 0.1.13 — 2026-12-15

- Switching files in the same window no longer occasionally leaves a black picture.
- Closing one window can no longer resize the picture in another.
- A video that Picture in Picture is showing is no longer reused for the next file.
- A closed player no longer restarts itself when the Mac wakes from sleep.
- Damaged Dolby Vision files fall back to the other decoder more reliably.

## 0.1.12 — 2026-12-15

- After your Mac sleeps and wakes, playback picks up where it stopped, with sound and picture together.
- Switching headphones or speakers, or a display change, no longer interrupts playback or leaves the picture frozen.
- Opening many files in a row no longer makes Reel pile up background threads.
- The last picture of the previous video never flashes when the next file opens.
- A video that needs its picture reset now recovers by itself instead of being reported as a broken file.
- Dolby Vision files with blank padding in their video data are now recognized correctly.
- If the app's window changes while the bright interface highlights are on, the old window no longer stays in the brighter display mode.
- Test runs and diagnostic commands no longer leave scratch settings files behind in your Library.

## 0.1.11 — 2026-12-15

- On HDR displays, the timeline, play button, active buttons and the HDR badge now glow brighter than white. Text and panels stay as they were, and the video itself is not changed.
- Choose Off, Subtle or Bright for these highlights in Settings ▸ Playback. They turn off by themselves with Reduce Motion, Reduce Transparency, Increase Contrast and Low Power Mode.
- The HDR report now includes the interface highlight setting and what the display offered.

## 0.1.10 — 2026-12-15

- Dolby Vision in MKV files now plays through macOS's own Dolby Vision decoder, for the color and brightness the file intends. If the system cannot take a file, Reel falls back to its previous way of playing it.
- A new Settings switch, "Use the macOS Dolby Vision decoder for MKV files", lets you go back to the previous behavior.
- HDR10+ scene-by-scene details are now passed on to the display.
- Playback Statistics and the HDR report now say how HDR is being shown, including the Dolby Vision profile.
- A Dolby Vision file whose colors cannot be shown correctly now says so on screen instead of silently looking wrong.
- Fixed: subtitle pictures that began before a seek point now show right after seeking.
- Fixed: sound comes back at the right spot after the system resets audio output, such as when headphones are unplugged.
- Fixed: slow-motion playback and frame stepping no longer confuse the player's health check.

## 0.1.9 — 2026-12-15

- Reel now requires macOS 27 or later.
- MKV, AVI, WebM and TS files now play through the newer macOS 27 playback path for video and sound.
- The control bar sits on a soft shadow under lighter glass instead of a gray slab.
- The playing item in the playlist is easier to read, and Playback Statistics is grouped into clearer sections.
- Volume, speed and delay messages are smaller and cover less of the picture.
- Fixed: an unreadable file sitting next to a video can no longer freeze the player.
- Fixed: oversized subtitle files are ignored instead of slowing the player to a crawl.
- Fixed: Reel's own test and diagnostic runs no longer touch your settings or recent files.

## 0.1.8 — 2026-12-15

- VoiceOver now describes every control, and the timeline and volume can be adjusted with it.
- The control bar fits narrow windows, with the extra controls in a "More" menu.
- Controls stay readable over bright video, and follow Reduce Motion, Increase Contrast, Reduce Transparency and Differentiate Without Color.
- A focused button or slider now handles Space and the arrow keys itself, so one key press never does two things. Escape closes the playlist panel before leaving full screen.
- Fixed: MPEG-TS recordings that opened without video or could not be seeked.
- Fixed: Previous and Next step through the folder again when "queue the folder" is off.
- Fixed: Previous in shuffle no longer repeats the file you just left.
- Fixed: folder queuing keeps the first 1,000 files in order, follows linked videos, and no longer mistakes a folder for an episode.
- Fixed: a saved playlist can no longer bring back folders or files that are not media.

## 0.1.7 — 2026-12-15

- New playlist panel (⇧⌘L): thumbnails, drag to reorder, drop in files or folders, Shuffle and Repeat.
- Opening one episode now queues the rest of its folder in order. You can turn this off in Settings.
- Your last multi-file playlist comes back after relaunch.
- Interlaced video (DVDs, broadcast recordings, 1080i) is now deinterlaced automatically in the extended player, at full motion smoothness.
- Playback Statistics shows a Deinterlacing row, and saved frames and previews of interlaced video are no longer combed.
- Fixed: a loop that ends at the end of the file no longer shows Play while it plays, or restarts at 0:00.
- Fixed: a remembered audio delay is kept when a file switches to the extended player.
- Fixed: rotated videos open in a correctly shaped window.
- Fixed: Save Current Frame gives long or unusual titles a valid file name.
- Fixed: timeline previews recover after a file goes missing and comes back.
- Fixed: the delay shortcuts stay off when no video is open.

## 0.1.6 — 2026-12-15

- Hover over the timeline to see a preview frame and the time at that spot.
- Save Current Frame (⌘S) writes a full-size PNG, or a 10-bit HEIC for HDR video. Copy Current Frame is ⌥⌘C.
- A–B loop: ⌘[ sets the start, ⌘] sets the end, ⌘\ clears it. The loop is marked on the timeline.
- Shift subtitles earlier or later with Z and X (Shift-Z resets). The shift is remembered for each video.
- Shift the sound against the picture with ⌥[ and ⌥] in 0.05-second steps, for files in the extended player.
- New Subtitle Style settings: text color, background (none, box or outline), position, and a live preview.
- Fixed: videos recorded sideways or upside down on a phone now play upright in the extended player, with the right window shape.
- Fixed: Dolby Digital sound going silent after switching between two tracks the system could not play.
- Fixed: Dolby tracks that change format partway through no longer drop out or play at the wrong pitch.
- Fixed: the preferred audio language no longer picks a commentary track over the main one.
- Fixed: language preferences now match more spellings of the same language.

## 0.1.5 — 2026-12-15

- Dolby Digital and Dolby Digital Plus sound in MKV and TS files now goes to macOS's own decoder, so Atmos can be spatialized where the Mac supports it.
- If the system can't play a Dolby track, Reel quietly switches to its own decoder at the same spot.
- Playback Statistics shows which audio path is in use.
- Language preferences now work for MP4 and MOV files.
- Subtitles ▸ Off now stays off, even when the system would turn subtitles on, and the subtitle menu shows what is actually displayed.
- Fixed: a row in Settings was cut off.
- Fixed: chapter titles now show for files that carry them only on the chapters.
- Fixed: subtitle files saved in older Western encodings keep their accented lines.
- Fixed: subtitle files that belong to other videos with similar names are no longer picked up.
- Fixed: drawing shapes in styled subtitles no longer show up as text, and lines with < or > keep their text.
- Fixed: the HDR Test Pattern window no longer holds on to memory after it is closed.

## 0.1.4 — 2026-12-14

- Reel remembers your audio and subtitle choices for each video.
- You can set a preferred audio language and subtitle language in Settings, or keep subtitles off.
- New windows open at the size and place you last used.
- Fixed: What's New no longer cuts off a note that runs onto a second line.
- Fixed: What's New shows the version and date correctly however the release heading is typed.

## 0.1.3 — 2026-12-14

- Added Help ▸ HDR Test Pattern: four brightness bands and a plain answer to whether your display is giving Reel HDR.
- Added Copy Report in that window, which collects the display and playback details to paste into a message.
- Scrubbing through videos in the extended player is smoother and more responsive, and jumping around no longer stalls the interface.
- Fixed: unmuting at zero volume now brings the sound back.
- Fixed: dragging the timeline while the next video starts no longer jumps the new video.
- Fixed: Next Chapter works before the first chapter begins.
- Fixed: long-lasting subtitles no longer vanish during busy dialogue.
- Fixed: saved resume points are forgotten when the video has been replaced by a shorter one.

## 0.1.2 — 2026-12-14

- Playback Statistics now counts late frames and frames the system dropped for files in the extended player.
- Reel now runs with Apple's hardened security mode, and its bundled video libraries are checked on every build.
- Fixed: pressing Play at the end of a video now starts it over reliably.
- Fixed: Previous Chapter in the first chapter now jumps back to the start.
- Fixed: resume positions now forget the oldest videos first, instead of sometimes dropping the one just saved.
- Fixed: switching videos quickly no longer loses where you left off.
- Fixed: dropping a video together with a picture or text file now plays only the video.
- Added a brightness measurement for troubleshooting HDR (run Reel with --hdr-capture and a file) that compares Reel's picture with Apple's player.

## 0.1.1 — 2026-12-14

- Help ▸ What's New shows what changed in each version.
- Fixed the first frames of AV1 videos being lost or repeated when hardware decoding wasn't available.
- Fixed long subtitle lines disappearing after you skip ahead inside them.
- Fixed videos restarting from the beginning when Reel switched players partway through.

## 0.1.0 — 2026-11-11

- Plays almost any video: MKV, AVI, WebM, MP4, MOV, transport streams and more.
- Uses your Mac's hardware video decoding whenever it can, so playback stays smooth and cool.
- HDR video plays at the full brightness your display can show, and standard video stays standard.
- Playback Statistics shows what is really happening: hardware or software decoding, dropped frames, and live processor use.
- Subtitles, audio tracks, chapters, playlists, picture in picture and media keys all work.
- Fixed: HDR video was held below full brightness, and some HDR files were shown as standard video.
- Fixed: AV1 video in MKV files used the processor instead of the Mac's video hardware.
- Safer with untrusted files: streams and playlists from the internet cannot read files on your Mac, stalled connections time out, and damaged files no longer hang or crash playback.
- New app icon: a strip of glass film with three colored frames.
