# Store screenshot tools

Used for the Duo and Watch sets in `../Screenshots/Duo` and `../Screenshots/Watch` (December 2026). Everything shown is invented: artists, albums, songs, lyrics and covers. That keeps the screenshots clear of Guideline 5.2.1.

1. `python3 content.py library.json` writes the invented library.
2. `swiftc -O covers.swift -o drawcovers && ./drawcovers library.json covers` draws the album covers.
3. `ffmpeg -f lavfi -i anullsrc=r=44100:cl=stereo -t 300 -b:a 64k silent.mp3` makes the audio, which is silent.
4. `python3 server.py library.json covers silent.mp3 4599` runs a small Subsonic mock that reports itself as Navidrome.
5. Copy the repo to a scratch folder and run `python3 patch_store.py <copy>`. The patch:
   - sets the shot bundle ids (`com.verodrome.app.shot`, `com.verodrome.app.shot.watchkitapp`);
   - skips the Siri prompt and LRCLIB, and turns on Song Info;
   - adds the env hooks below.

   Build the copy for the simulator.
6. Install it on a fresh simulator. Launch once with `SIMCTL_CHILD_VERODROME_SHOT_LOGIN="http://127.0.0.1:4599|demo|demo"` and let the sync finish.
7. `snap.sh <udid> <display> <out.png> KEY=VALUE…` relaunches the app with those env values and saves a screenshot once the screen stops changing.

Env hooks:

- `VERODROME_SHOT_PLAY=<album title>`: play the album from track 1.
- `VERODROME_SHOT_SEEK=<seconds>`: jump to this position in the track.
- `VERODROME_SHOT_OPEN=player`: open the full player.
- `VERODROME_SHOT_LYRICS=1`: show lyrics in the player.
- `VERODROME_SHOT_ALBUM=<title>`: push that album's page on Home.
- `VERODROME_SHOT_TAB=<RootTabItem>`: open on this tab.
- `VERODROME_SHOT_TABS=a,b,c`: set the visible tabs.
- `VERODROME_SHOT_HISTORY=A|B|C`: fill Recently Played, oldest first.
- `VERODROME_SHOT_WATCH=playlists|recentlyPlayed|favorites|recentlyAdded|nowPlaying`: open this screen in the Watch app.
