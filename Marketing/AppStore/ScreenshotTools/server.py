"""Tiny Subsonic XML mock that serves the invented library. Usage: server.py <library.json> <coversdir> <silent.mp3> <port>"""
import json, os, random, sys, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
from xml.sax.saxutils import quoteattr, escape

LIB = json.load(open(sys.argv[1])); COVERS = sys.argv[2]; MP3 = open(sys.argv[3], "rb").read(); PORT = int(sys.argv[4])
songs = {s["id"]: s for s in LIB["songs"]}
albums = {a["id"]: a for a in LIB["albums"]}
artists = {a["id"]: a for a in LIB["artists"]}
starred_songs = set(LIB["starredSongs"]); starred_albums = set(LIB["starredAlbums"])
playlists = {p["id"]: p for p in LIB["playlists"]}
lock = threading.Lock()
log = open(os.path.join(os.path.dirname(sys.argv[1]), "server.log"), "a", buffering=1)

def attrs(d): return " ".join(f'{k}={quoteattr(str(v))}' for k, v in d.items() if v is not None)
def song_attrs(s):
    d = {"id": s["id"], "parent": s["albumId"], "isDir": "false", "title": s["title"], "album": s["album"], "artist": s["artist"],
         "track": s["track"], "year": s["year"], "genre": s["genre"], "coverArt": s["albumId"], "size": 7_000_000,
         "contentType": "audio/mpeg", "suffix": "mp3", "duration": s["duration"], "bitRate": 320,
         "path": f'{s["artist"]}/{s["album"]}/{s["track"]:02d} {s["title"]}.mp3', "playCount": s["playCount"],
         "discNumber": 1, "created": "2026-03-01T10:00:00Z", "albumId": s["albumId"], "artistId": s["artistId"], "type": "music",
         "userRating": s["userRating"] or None}
    if s["id"] in starred_songs: d["starred"] = "2026-05-01T10:00:00Z"
    return attrs(d)
def album_attrs(a):
    dur = sum(songs[i]["duration"] for i in a["songs"])
    d = {"id": a["id"], "name": a["name"], "title": a["name"], "album": a["name"], "artist": a["artist"], "artistId": a["artistId"],
         "coverArt": a["id"], "songCount": len(a["songs"]), "duration": dur, "created": a["created"], "year": a["year"], "genre": a["genre"],
         "isDir": "true", "playCount": 12}
    if a["id"] in starred_albums: d["starred"] = "2026-05-01T10:00:00Z"
    return attrs(d)
def wrap(body=""):
    return ('<?xml version="1.0" encoding="UTF-8"?>\n<subsonic-response xmlns="http://subsonic.org/restapi" status="ok" '
            f'version="1.16.1" type="navidrome" serverVersion="0.65.0 (mock)" openSubsonic="true">{body}</subsonic-response>')
def err(code, msg):
    return ('<?xml version="1.0" encoding="UTF-8"?>\n<subsonic-response xmlns="http://subsonic.org/restapi" status="failed" '
            f'version="1.16.1" type="navidrome" serverVersion="0.65.0 (mock)" openSubsonic="true"><error code="{code}" message={quoteattr(msg)}/></subsonic-response>')

def album_list(kind, size, offset):
    al = list(LIB["albums"])
    if kind == "newest": al.sort(key=lambda a: a["created"], reverse=True)
    elif kind == "recent": al = [albums[i] for i in LIB["recentAlbums"]]
    elif kind == "random": random.shuffle(al)
    elif kind == "starred": al = [a for a in al if a["id"] in starred_albums]
    elif kind == "frequent": al = [albums[i] for i in LIB["recentAlbums"]] + [a for a in al if a["id"] not in LIB["recentAlbums"]]
    else: al.sort(key=lambda a: a["name"].lower())
    return al[offset:offset + size]

def handle(method, q):
    g = lambda k, d=None: q.get(k, [d])[0]
    if method in ("ping", "getLicense"):
        return wrap('<license valid="true"/>' if method == "getLicense" else "")
    if method == "getOpenSubsonicExtensions":
        return wrap('<openSubsonicExtensions name="songLyrics" versions="1"/><openSubsonicExtensions name="formPost" versions="1"/>')
    if method == "getMusicFolders": return wrap('<musicFolders><musicFolder id="1" name="Music"/></musicFolders>')
    if method == "getGenres":
        body = ""
        for gname in LIB["genres"]:
            als = [a for a in LIB["albums"] if a["genre"] == gname]
            body += f'<genre songCount="{sum(len(a["songs"]) for a in als)}" albumCount="{len(als)}">{escape(gname)}</genre>'
        return wrap(f"<genres>{body}</genres>")
    if method in ("getArtists", "getIndexes"):
        byletter = {}
        for a in sorted(LIB["artists"], key=lambda a: a["name"].lower().removeprefix("the ")):
            key = a["name"].removeprefix("The ")[0].upper(); byletter.setdefault(key, []).append(a)
        tag = "artists" if method == "getArtists" else "indexes"
        body = ""
        for letter, arr in byletter.items():
            body += f'<index name="{letter}">'
            for a in arr:
                als = [x for x in LIB["albums"] if x["artistId"] == a["id"]]
                body += f'<artist {attrs({"id": a["id"], "name": a["name"], "albumCount": len(als), "coverArt": als[0]["id"] if als else None})}/>'
            body += "</index>"
        return wrap(f'<{tag} ignoredArticles="The">{body}</{tag}>')
    if method == "getArtist":
        a = artists.get(g("id"));
        if not a: return err(70, "not found")
        als = [x for x in LIB["albums"] if x["artistId"] == a["id"]]
        return wrap(f'<artist {attrs({"id": a["id"], "name": a["name"], "albumCount": len(als), "coverArt": als[0]["id"]})}>' +
                    "".join(f"<album {album_attrs(x)}/>" for x in als) + "</artist>")
    if method in ("getAlbumList2", "getAlbumList"):
        kind = g("type", "alphabeticalByName"); size = int(g("size", "10")); offset = int(g("offset", "0"))
        if kind == "byGenre": al = [a for a in LIB["albums"] if a["genre"] == g("genre")][offset:offset + size]
        else: al = album_list(kind, size, offset)
        tag = "albumList2" if method == "getAlbumList2" else "albumList"
        return wrap(f"<{tag}>" + "".join(f"<album {album_attrs(a)}/>" for a in al) + f"</{tag}>")
    if method == "getAlbum":
        a = albums.get(g("id"))
        if not a: return err(70, "not found")
        return wrap(f"<album {album_attrs(a)}>" + "".join(f"<song {song_attrs(songs[i])}/>" for i in a["songs"]) + "</album>")
    if method == "getSong":
        s = songs.get(g("id"))
        return wrap(f"<song {song_attrs(s)}/>") if s else err(70, "not found")
    if method == "getPlaylists":
        body = ""
        for p in LIB["playlists"]:
            dur = sum(songs[i]["duration"] for i in p["songs"])
            body += f'<playlist {attrs({"id": p["id"], "name": p["name"], "songCount": len(p["songs"]), "duration": dur, "owner": "demo", "public": "false", "created": "2026-02-01T10:00:00Z", "changed": "2026-11-20T10:00:00Z", "coverArt": songs[p["songs"][0]]["albumId"]})}/>'
        return wrap(f"<playlists>{body}</playlists>")
    if method == "getPlaylist":
        p = playlists.get(g("id"))
        if not p: return err(70, "not found")
        dur = sum(songs[i]["duration"] for i in p["songs"])
        return wrap(f'<playlist {attrs({"id": p["id"], "name": p["name"], "songCount": len(p["songs"]), "duration": dur, "owner": "demo", "public": "false", "created": "2026-02-01T10:00:00Z", "changed": "2026-11-20T10:00:00Z", "coverArt": songs[p["songs"][0]]["albumId"]})}>' +
                    "".join(f"<entry {song_attrs(songs[i])}/>" for i in p["songs"]) + "</playlist>")
    if method in ("getStarred2", "getStarred"):
        tag = "starred2" if method == "getStarred2" else "starred"
        return wrap(f"<{tag}>" + "".join(f"<album {album_attrs(albums[i])}/>" for i in starred_albums) +
                    "".join(f"<song {song_attrs(songs[i])}/>" for i in LIB["starredSongs"] if i in starred_songs) + f"</{tag}>")
    if method == "getRandomSongs":
        n = min(int(g("size", "10")), len(songs))
        return wrap("<randomSongs>" + "".join(f"<song {song_attrs(s)}/>" for s in random.sample(LIB["songs"], n)) + "</randomSongs>")
    if method in ("getSimilarSongs", "getSimilarSongs2"):
        n = min(int(g("count", "50")), 50)
        return wrap("<similarSongs>" + "".join(f"<song {song_attrs(s)}/>" for s in random.sample(LIB["songs"], n)) + "</similarSongs>")
    if method == "getTopSongs":
        name = g("artist"); ss = [s for s in LIB["songs"] if s["artist"] == name][:10]
        return wrap("<topSongs>" + "".join(f"<song {song_attrs(s)}/>" for s in ss) + "</topSongs>")
    if method in ("search3", "search2"):
        qq = (g("query", "") or "").strip('"').lower()
        ar = [a for a in LIB["artists"] if qq in a["name"].lower()][:20]
        al = [a for a in LIB["albums"] if qq in a["name"].lower()][:20]
        ss = [s for s in LIB["songs"] if qq in s["title"].lower()][:20]
        return wrap("<searchResult3>" + "".join(f'<artist id="{a["id"]}" name={quoteattr(a["name"])}/>' for a in ar) +
                    "".join(f"<album {album_attrs(a)}/>" for a in al) + "".join(f"<song {song_attrs(s)}/>" for s in ss) + "</searchResult3>")
    if method == "getLyricsBySongId":
        lines = LIB["lyrics"].get(g("id"))
        if not lines: return wrap("<lyricsList/>")
        s = songs[g("id")]
        return wrap(f'<lyricsList><structuredLyrics displayArtist={quoteattr(s["artist"])} displayTitle={quoteattr(s["title"])} lang="eng" synced="true" offset="0">' +
                    "".join(f'<line start="{t}">{escape(x)}</line>' for t, x in lines) + "</structuredLyrics></lyricsList>")
    if method == "getLyrics": return wrap("<lyrics/>")
    if method == "getPodcasts": return wrap("<podcasts/>")
    if method == "getPodcastEpisodes": return wrap("<podcast/>")
    if method == "getInternetRadioStations": return wrap("<internetRadioStations/>")
    if method == "getShares": return wrap("<shares/>")
    if method == "getMusicDirectory":
        return wrap('<directory id="1" name="Music">' + "".join(f'<child id="{a["id"]}" parent="1" isDir="true" title={quoteattr(a["name"])} coverArt="{a["id"]}"/>' for a in LIB["albums"]) + "</directory>")
    if method in ("star", "unstar"):
        with lock:
            for i in q.get("id", []):
                (starred_songs.add if method == "star" else starred_songs.discard)(i)
            for i in q.get("albumId", []):
                (starred_albums.add if method == "star" else starred_albums.discard)(i)
        return wrap()
    if method in ("scrobble", "setRating", "updatePlaylist", "deletePlaylist", "savePlayQueue", "updateShare", "deleteShare"):
        return wrap()
    if method == "getPlayQueue": return wrap()
    if method == "createPlaylist": return wrap('<playlist id="pl99" name="New Playlist" songCount="0" duration="0" owner="demo" public="false"/>')
    log.write(f"UNKNOWN {method} {dict(q)}\n")
    return wrap()

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def send(self, code, body, ctype, extra=None):
        self.send_response(code); self.send_header("Content-Type", ctype); self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items(): self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD": self.wfile.write(body)
    def do_HEAD(self): self.do_GET()
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0); body = self.rfile.read(n).decode() if n else ""
        self.route(parse_qs(body, keep_blank_values=True))
    def do_GET(self): self.route({})
    def route(self, extra):
        u = urlparse(self.path); q = parse_qs(u.query, keep_blank_values=True)
        for k, v in extra.items(): q.setdefault(k, []).extend(v)
        path = u.path
        if not path.startswith("/rest/"):
            log.write(f"404 {self.command} {path}\n"); return self.send(404, b"not found", "text/plain")
        method = path[len("/rest/"):].removesuffix(".view")
        log.write(f"{method} {u.query[:120]}\n")
        if method == "getCoverArt":
            cid = q.get("id", [""])[0]
            if cid.startswith("pl"): cid = songs[playlists[cid]["songs"][0]]["albumId"] if cid in playlists else "al1"
            if cid.startswith("s") and cid in songs: cid = songs[cid]["albumId"]
            if cid.startswith("ar"):
                al = [a for a in LIB["albums"] if a["artistId"] == cid]; cid = al[0]["id"] if al else "al1"
            p = os.path.join(COVERS, f"{cid}.jpg")
            if not os.path.exists(p): return self.send(404, b"", "text/plain")
            return self.send(200, open(p, "rb").read(), "image/jpeg")
        if method in ("stream", "download"):
            rng = self.headers.get("Range")
            if rng and rng.startswith("bytes="):
                a, _, b = rng[6:].partition("-"); a = int(a or 0); b = int(b) if b else len(MP3) - 1; b = min(b, len(MP3) - 1)
                return self.send(206, MP3[a:b + 1], "audio/mpeg", {"Content-Range": f"bytes {a}-{b}/{len(MP3)}", "Accept-Ranges": "bytes"})
            return self.send(200, MP3, "audio/mpeg", {"Accept-Ranges": "bytes"})
        try:
            body = handle(method, q)
        except Exception as e:
            log.write(f"ERROR {method} {e!r}\n"); body = err(0, str(e))
        self.send(200, body.encode(), "text/xml; charset=utf-8")

ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
