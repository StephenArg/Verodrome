"""Invented library for store screenshots. Every name, title and lyric here is made up."""
import json, random, sys
random.seed(1993)

ARTISTS = [
    "Saltwater Radio", "The Lantern Club", "Odette Marsh", "Paper Comet", "Sable Rivers",
    "Lumen Drift", "Tidepool Hymns", "Neon Arcadia", "Wren Avery", "Midnight Greenhouse",
    "Cassia Bloom", "Aster & Oak", "Mint Static", "Juniper Vale", "Hollow Orchard", "Velvet Atlas",
]
GENRES = ["Dream Pop", "Ambient", "Chamber Pop", "Downtempo", "Indie Folk", "Synthwave", "Lo-Fi", "Jazz"]

# (title, artist, genre, year, cover style, palette, cover text?)
ALBUMS = [
    ("Coastal Hours", "Saltwater Radio", "Dream Pop", 2025, "sunset", 0, None),
    ("Honeycomb Hours", "The Lantern Club", "Chamber Pop", 2024, "dots", 1, "HONEYCOMB HOURS"),
    ("Night Swim", "Odette Marsh", "Ambient", 2025, "night", 2, None),
    ("Paper Planets", "Paper Comet", "Indie Folk", 2023, "rings", 3, None),
    ("Weather Diaries", "Sable Rivers", "Indie Folk", 2024, "arches", 4, None),
    ("Soft Machines", "Lumen Drift", "Downtempo", 2025, "topo", 5, "SOFT MACHINES"),
    ("Tidal Letters", "Tidepool Hymns", "Ambient", 2025, "waves", 6, "Tidal Letters"),
    ("Neon Arcade", "Neon Arcadia", "Synthwave", 2025, "synth", 7, "NEON ARCADE"),
    ("Barometer", "Wren Avery", "Chamber Pop", 2025, "bauhaus", 8, None),
    ("Floating Toward the Coast", "Midnight Greenhouse", "Dream Pop", 2022, "arches", 9, None),
    ("Faraway Comet", "Cassia Bloom", "Ambient", 2023, "hills", 10, None),
    ("Falling Past the Lighthouse", "Aster & Oak", "Indie Folk", 2024, "petals", 11, "Falling Past the Lighthouse"),
    ("Floating Beneath the Pines", "Mint Static", "Lo-Fi", 2024, "rings", 12, None),
    ("Glass Harbor", "Saltwater Radio", "Dream Pop", 2022, "waves", 13, None),
    ("Lantern Weather", "The Lantern Club", "Chamber Pop", 2021, "orb", 14, None),
    ("Slow Satellites", "Juniper Vale", "Ambient", 2025, "night", 15, None),
    ("Orchard Light", "Hollow Orchard", "Indie Folk", 2023, "hills", 16, None),
    ("Atlas of Small Rooms", "Velvet Atlas", "Jazz", 2024, "bauhaus", 17, None),
    ("Summer Static", "Mint Static", "Lo-Fi", 2025, "stripes", 18, None),
    ("Blue Hour Postcards", "Odette Marsh", "Dream Pop", 2023, "sunset", 19, None),
    ("Pocket Constellations", "Paper Comet", "Indie Folk", 2025, "dots", 20, None),
    ("Riverglass", "Sable Rivers", "Ambient", 2022, "topo", 21, None),
    ("Afterglow Machines", "Lumen Drift", "Synthwave", 2024, "synth", 22, None),
    ("Moss & Mirrors", "Juniper Vale", "Chamber Pop", 2023, "petals", 23, None),
    ("Kite Season", "Wren Avery", "Indie Folk", 2024, "stripes", 24, None),
    ("Greenhouse Radio", "Midnight Greenhouse", "Downtempo", 2025, "orb", 25, None),
    ("Velvet Hours", "Velvet Atlas", "Jazz", 2022, "arches", 26, None),
    ("Bloom Sequence", "Cassia Bloom", "Downtempo", 2025, "rings", 27, None),
    ("The Quiet Shore", "Aster & Oak", "Indie Folk", 2021, "sunset", 28, None),
    ("Arcade Rain", "Neon Arcadia", "Synthwave", 2023, "night", 29, None),
    ("Paper Lanterns", "Hollow Orchard", "Lo-Fi", 2024, "dots", 30, None),
    ("Undertow Waltz", "Tidepool Hymns", "Chamber Pop", 2023, "waves", 31, None),
]

FEATURED = {
    "Coastal Hours": ["Long Way to the Water", "Saltlight", "Harbor Lights at Noon", "Driftwood Letters",
                      "Sea Glass Summer", "Undertow", "Paper Boats", "Low Tide Radio", "Lighthouse Keeper",
                      "Coastal Hours"],
    "Honeycomb Hours": ["Golden Hour Hum", "Beeswax Candles", "Honeycomb Hours", "Slow Sunday",
                        "The Lantern Club", "Amber Afternoon", "Porch Light", "Sweet Static"],
    "Night Swim": ["Night Swim", "Moon Pool", "Silver Wake", "Underwater Stars", "Breathing Slow",
                   "Deep End", "Pale Blue Hour", "Floating Home", "Last Lap"],
    "Neon Arcade": ["Insert Coin", "Neon Arcade", "Highscore Heart", "Pixel Rain", "Night Drive 1987",
                    "Continue?", "Cabinet Glow", "Game Over, Darling"],
}
WORDS_A = ["Paper", "Silver", "Quiet", "Golden", "Velvet", "Slow", "Little", "Hollow", "Distant", "Glass",
           "Amber", "Copper", "Lantern", "Winter", "Summer", "Morning", "Midnight", "Electric", "Soft", "Blue"]
WORDS_B = ["Harbor", "Satellites", "Gardens", "Rooms", "Letters", "Signals", "Rivers", "Weather", "Lights",
           "Postcards", "Orchards", "Comets", "Mirrors", "Kites", "Tides", "Radios", "Echoes", "Fields",
           "Windows", "Engines"]
TEMPLATES = ["{a} {b}", "The {a} {b}", "{b} in {c}", "{a} {b}", "Where the {b} Go", "{a} Hour", "Under {a} {b}",
             "{b} at Dusk", "{a} {b}", "Ode to {b}", "Last of the {b}"]
PLACES = ["June", "Lisbon", "the Rain", "Bloom", "Autumn", "the Valley", "Blue", "the Evening"]

def title():
    t = random.choice(TEMPLATES)
    return t.format(a=random.choice(WORDS_A), b=random.choice(WORDS_B), c=random.choice(PLACES))

artists = [{"id": f"ar{i+1}", "name": n} for i, n in enumerate(ARTISTS)]
artist_id = {a["name"]: a["id"] for a in artists}
albums, songs = [], []
sid = 0
for i, (name, artist, genre, year, style, palette, text) in enumerate(ALBUMS):
    aid = f"al{i+1}"
    titles = FEATURED.get(name)
    if not titles:
        n = random.randint(8, 11)
        seen = set(); titles = []
        while len(titles) < n:
            t = title()
            if t not in seen and t != name:
                seen.add(t); titles.append(t)
    track_ids = []
    for t_i, t in enumerate(titles):
        sid += 1
        s = {"id": f"s{sid}", "title": t, "track": t_i + 1, "duration": random.randint(158, 292),
             "albumId": aid, "album": name, "artistId": artist_id[artist], "artist": artist,
             "genre": genre, "year": year, "suffix": "mp3", "bitRate": 320,
             "playCount": random.randint(0, 40), "userRating": random.choice([0, 0, 3, 4, 5])}
        songs.append(s); track_ids.append(s["id"])
    albums.append({"id": aid, "name": name, "artistId": artist_id[artist], "artist": artist, "genre": genre,
                   "year": year, "coverArt": aid, "style": style, "palette": palette, "text": text,
                   "songs": track_ids, "created": f"2026-{1 + (len(ALBUMS) - i) % 11:02d}-{1 + i % 27:02d}T10:00:00Z"})

song_by_title = {s["title"]: s for s in songs}
def pick(n, exclude=()):
    pool = [s["id"] for s in songs if s["id"] not in exclude]
    return random.sample(pool, n)

playlists = [
    {"id": "pl1", "name": "Sunday Morning", "songs": pick(24)},
    {"id": "pl2", "name": "Evening Drive", "songs": pick(18)},
    {"id": "pl3", "name": "Focus Flow", "songs": pick(30)},
    {"id": "pl4", "name": "Rainy Day Records", "songs": pick(21)},
    {"id": "pl5", "name": "Late Night Neon", "songs": pick(16)},
    {"id": "pl6", "name": "Coffee & Vinyl", "songs": pick(27)},
    {"id": "pl7", "name": "Long Walks", "songs": pick(19)},
]
starred_songs = [song_by_title[t]["id"] for t in ["Long Way to the Water", "Night Swim", "Golden Hour Hum",
                                                  "Neon Arcade", "Sea Glass Summer", "Moon Pool"]] + pick(14)
starred_albums = ["al1", "al3", "al8", "al12"]
# Most recently played first.
recent_albums = ["al1", "al3", "al4", "al5", "al2", "al12", "al10", "al11", "al8", "al14"]
newest = ["al6", "al7", "al8", "al9", "al18", "al2", "al11", "al4", "al16", "al22", "al25", "al28"]
order = newest + [a["id"] for a in albums if a["id"] not in newest]
for a in albums:
    k = order.index(a["id"])
    a["created"] = f"2026-{12 - k // 3:02d}-{28 - (k % 3) * 9:02d}T10:00:00Z"

lyrics = {song_by_title["Long Way to the Water"]["id"]: [
    (0, "Salt on the window, the radio low"),
    (9000, "Gulls on the wire with nowhere to go"),
    (17500, "You said the summer was ours to keep"),
    (25500, "I folded it small and I let it sleep"),
    (34000, "It's a long way to the water"),
    (40000, "When the evening's getting late"),
    (46500, "It's a long way to the water"),
    (53000, "But I'd walk it anyway"),
    (61000, "Shells in my pockets, sand in my shoes"),
    (69500, "Every bright morning is borrowed from you"),
    (78000, "The tide keeps the time that we lost on the shore"),
    (86500, "I'm learning to want it a little bit more"),
]}

lib = {"artists": artists, "albums": albums, "songs": songs, "playlists": playlists,
       "starredSongs": starred_songs, "starredAlbums": starred_albums, "recentAlbums": recent_albums,
       "genres": GENRES, "lyrics": {k: v for k, v in lyrics.items()}}
json.dump(lib, open(sys.argv[1], "w"), indent=1)
print(len(artists), "artists", len(albums), "albums", len(songs), "songs")
