<p align="center">
  <img src="docs/images/verodrome-logo.png" width="240" height="240" alt="Verodrome logo" />
</p>

# Verodrome

Verodrome is a native iPhone, iPad and CarPlay music player for your self-hosted music server. It works with Navidrome, Ampache and other Subsonic-compatible servers. It keeps a local copy of your library so browsing is fast, and it can play your music offline.

## Features

### Servers & accounts

- Works with **Navidrome**, **Ampache** and **Subsonic-compatible** servers, including legacy Subsonic auth. The server type is detected when you sign in.
- On Navidrome 0.65 and later you can sign in with an **API key** instead of your password.
- **Multiple accounts**: add several servers and switch between them. Each account has its own accent color.
- **Merge Libraries** (off by default): browse, search and shuffle the music of all your accounts as one library. Favorites, ratings, plays and playlist changes go to the server each song comes from.
- Signs you out automatically if your credentials are changed or stop working on the server.
- Supports Navidrome's new library IDs (v0.64+), with an automatic migration that keeps your downloads.

### Library

- A local **SwiftData library cache** with quick and full sync, plus background sync. Sync progress can show on Home.
- Browse **Artists, Albums, Songs, Genres, Playlists, Podcasts, Internet Radio, Favorites, Downloads, Shared links** and **Directories** (Subsonic servers only).
- **Customizable library**: reorder or hide categories.
- **Layouts**: 3- or 2-column grids, with or without titles, or a list.
- **Sorting**: A–Z, Z–A, symbols first, duration, highest rated, most played, recently played, recently added, oldest added, random, and smart playlists first. You can also show only downloaded items.
- Filter any list as you type, and jump through long lists with an A–Z scrubber.
- Albums with several **discs** list each disc in its own section, and play from the first disc to the last.
- **Artist pages** show popular tracks, from whichever source your server uses. You can favorite and rate artists on Navidrome and Ampache; other Subsonic servers support favorites only.
- **Duplicate resolver** merges songs, albums and artists the server returned more than once.

### Home & search

- **Customizable Home**: Recently Played, Recently Added, Favorites, Playlists, Podcasts, Radios, Genres and Random Albums. Reorder or hide any section; empty sections hide themselves.
- **Search** your local library and the server together, with recent searches saved.

### Player

- A full-screen player and a mini player. On iPad, an inspector panel beside your library shows the player controls, queue and lyrics.
- **Gestures**: swipe the artwork to change tracks, double-tap to switch between artwork and lyrics, and hold the left or right side for 0.5× or 2× speed.
- **Sound animations** (off by default): five animations that move with the music (bars, ring, wave, pulse and seismograph), shown in place of the artwork or on a double-tap. You choose which ones are in the mix, and whether they are drawn in a color picked from the cover, one color of your choice, or colors that blend into one another.
- **Mini Skips**: hold the skip buttons to jump through a track in steps of 3–30 seconds, with a short play at each stop.
- **Playback speed** from 0.5× to 2×, or **Random** speed.
- **Sleep timer**, up to 23 h 59 m.
- **10-band equalizer** (32 Hz – 16 kHz).
- **Gapless playback**, **crossfade** with an adjustable length, and **Replay Gain**.
- An optional background that **takes its colors from the album art**.
- **Customize Player**: reorder or hide the buttons in the bottom row, and show or hide the heart, rating stars, song info, artist, album title and icons. Fewer buttons are drawn larger.
- **Listening screens** (iPhone, on by default): leave the full-screen player alone while music plays, or turn the phone sideways, and a full-screen view takes over. Eight to choose from, each with an upright and a sideways layout: cover, clock, turning record, sound animation and drifting colors, and three that follow the lyrics (cover wall, night sky and turntable). Pick one, or let several take turns. Back, pause and next work right on the screen and can be hidden, the screens can be kept to a phone on its side, and a sideways one can be set to stay until the phone is turned upright.
- Favorite, rate, add to playlist, start a radio, share, or go to the album or artist straight from the player.
- **Combined heart and + button** (off by default): one tap makes the song a favorite, and the next opens your playlists with the heart beside them. The sleep timer gets a button of its own.
- AirPlay and audio output picker.

### Queue & radio

- Drag to reorder. Songs you add with **Add to Queue** go in their own section and leave the queue after they play.
- The queue is saved and restored when you reopen the app. **Clear** on the queue screen empties it, and so does **Clear Queue** in Playback settings.
- **Continue on another device** (Navidrome and other Subsonic servers that store a queue): stop on one device, open Verodrome on another, and tap **Resume** to pick up at the same song and position. Turn it off in Playback settings.
- **Shuffle All** across the whole library, or only your downloads.
- **Song radio**: start a radio of similar songs from the server, from any song or from the player.
- **Auto radio continuation**: when a queue is nearly finished, Verodrome adds similar songs so the music keeps playing. If there aren't enough similar results, it fills in with artists from matching genres.

### Lyrics

- **Synced (timestamped) and plain lyrics** from your server.
- **Word-by-word lyrics**: each word lights up as it is sung, when the server sends word timings (Navidrome does for lyrics files that have them, such as enhanced LRC and TTML). Turn it off in Now Playing settings.
- **LRCLIB fallback**: when the server has no lyrics, Verodrome looks them up on lrclib.net.
- Lyrics are saved for offline use. You can show the cover art for a moment before lyrics fade in.

### Explicit content

- **Explicit detection from lyrics**, with Conservative, Average or Loose sensitivity and an editable word list.
- Explicit badges on songs, an option to **hide explicit songs**, and optional highlighting of explicit words in lyrics.

### Playlists

- Create and rename playlists, and add, remove or bulk-edit songs.
- Add-to-playlist marks songs that are already in a playlist. Changes show right away and are undone with a warning if the server rejects them.
- **Favorite playlists**, reorderable with a long-press drag.
- **Auto-download** playlists, so songs added later are downloaded too.
- Songs that no longer exist on the server are removed automatically.

### Downloads, caching & offline

- **Download** songs, albums and playlists for offline listening, over Wi-Fi only or any connection. Waiting downloads can be started over cellular with **Download Now**.
- **Auto-download Newest** downloads the latest additions to your library to the device.
- **Smart queue prefetch** caches the songs before and after the one playing, so skips start instantly. You choose how many songs ahead and behind, and the cache limit (250 MB – 20 GB, or unlimited).
- **Transcode lossless** (FLAC, WAV…) to MP3 at 320, 256 or 192 kbps or AAC at 256, 192 or 128 kbps, with separate settings for Wi-Fi, cellular and downloads. This needs server-side transcoding (for example ffmpeg on Navidrome). A server that can't make AAC sends MP3 instead.
- Cover art is cached and can be downloaded with your music.
- **Offline Mode** plays only what's on the device and makes no network requests. Plays and library edits made offline are sent when you reconnect.
- The Storage and Downloads screens show how much space each kind of data uses, with buttons to clear downloads, cached audio and artwork.

### Scrobbling & ratings

- Reports plays to your server, with a choice of when a play counts: at start, 25%, halfway or 4 minutes, 75%, at the end, or never.
- **Live playback status**: the server's now-playing list shows the song, whether it is paused, and where you are in it (Navidrome and other servers with OpenSubsonic playback reports). Turn it off in Playback settings.
- Star ratings with a draggable control, and favorites for songs, albums, artists and playlists.

### Sharing

- Create share links for songs, albums and playlists, with a description, an expiry date and an option to allow downloads.
- Manage or delete your links in the **Shared** section of the library.

### CarPlay

- Home, Recents, Search and Library tabs, with Shuffle All, Playlists, Artists, Albums, Songs, Genres, Favorites, Downloads, Podcasts, Recently Added and Recently Played.
- An A–Z index beside long lists. In a large library, each letter also opens a list of its own.
- Now Playing buttons for favorite, add to playlist, radio, shuffle, and repeat or repeat one.
- Hold Next or Previous for Mini Skips, or for double and half speed.

### Siri, Shortcuts & deep links

- App Shortcuts for play/pause, next, previous, shuffle, **play album / playlist / artist by name**, favorite the current song, and toggle Offline Mode.
- `verodrome://` URLs to play, search, or open a section such as Home, Albums, Playlists, Downloads, Radios or Settings.

### Personalization

- Light, dark or system theme, and a custom **accent color** for each account.
- **30 app icons** to choose from.
- **Customizable tab bar**.
- Choose what swiping left or right does on song rows and on playlist rows.
- Haptic feedback, which you can turn off.
- iPad layout with a sidebar.

### Diagnostics

- **Event Log** with severity filters and export, for troubleshooting playback and sync.
- **Give Feedback** opens a private chat with the maintainer, without an account and anonymous unless you give a name. Settings also links to GitHub, Discord and Buy Me a Coffee.

## Requirements

- iOS / iPadOS 17+
- Xcode 16+
- A Navidrome (verified with v0.66), Ampache or Subsonic-compatible server

## Setup

```bash
git clone https://github.com/StephenArg/Verodrome.git
cd Verodrome
open Verodrome.xcodeproj
```

Choose your development team in the Verodrome target's Signing & Capabilities settings, then build and run on a device or simulator.

> **Note:** `Verodrome.xcodeproj` is committed and is the source of truth. `project.yml` is out of date, so don't run `xcodegen generate`; it would rewrite the project file. Add new source files to the project in Xcode.

## Architecture

| Target | Role |
|--------|------|
| `VerodromeKit` | Networking (Subsonic, Ampache, Navidrome native API, LRCLIB), SwiftData storage, player, downloads, sync |
| `Verodrome` | SwiftUI UI, CarPlay, App Intents |
| `VerodromeKitTests` | Unit tests for parsers, storage, queue, cache policy, downloads and player behavior |

Run the tests in Xcode with **Cmd+U**.

---

If you want to discuss future work on Verodrome (new features, bug fixes, style changes, feedback in general) you can join the [discord](https://discord.com/invite/ghjJG56EUS).

---

<a href="https://buymeacoffee.com/vero.fide">Buy me a coffee</a> ☕️

<img src="docs/images/buymeacoffee-qr.png" width="150" height="150" alt="Buy Me a Coffee QR code" />

## License

Copyright (c) 2026 Vero Fide LLC

Licensed under the [Apache License, Version 2.0](LICENSE). See [NOTICE](NOTICE) for attribution.
