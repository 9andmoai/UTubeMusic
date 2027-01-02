import importlib.util
import json
from pathlib import Path
import sys
import threading
import types
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Python"))
import visitors as known

known.location = lambda: None  # Never write to this computer's home folder.
spec = importlib.util.spec_from_file_location("music_engine", Path(__file__).resolve().parents[1] / "Python/music_engine.py")
engine = importlib.util.module_from_spec(spec)
spec.loader.exec_module(engine)
ID = "AbCdEf123_-"


class EngineTests(unittest.TestCase):
    def setUp(self):
        known._known = {}

    def test_youtube_and_music_links(self):
        for value in [ID, "youtu.be/" + ID, "https://music.youtube.com/watch?v=" + ID,
                      "https://www.youtube.com/watch?v=" + ID + "&list=anything", "https://youtube.com/shorts/" + ID]:
            with self.subTest(value=value): self.assertEqual(engine.video_id(value), ID)

    def test_reject_lookalike_hosts_and_unsupported_urls(self):
        for value in ["https://youtube.com.evil.example/watch?v=" + ID, "https://evil.example/" + ID,
                      "https://youtube.com@evil.example/watch?v=" + ID, "file:///etc/passwd",
                      "https://youtube.com/playlist?list=123", "https://youtube.com/watch?v=short"]:
            with self.subTest(value=value), self.assertRaises(ValueError): engine.video_id(value)

    def format(self, **values):
        return {"vcodec": "none", "acodec": "mp4a.40.2", "ext": "m4a", "protocol": "https",
                "url": "https://r1.googlevideo.com/videoplayback?expire=123", "abr": 128, **values}

    def info(self, formats):
        return {"id": ID, "title": "Song", "uploader": "Artist", "duration": 180, "formats": formats}

    def test_choose_aac_only_and_keep_audio_metadata(self):
        formats = [self.format(abr=64), self.format(abr=128), self.format(ext="webm", acodec="opus", abr=160),
                   self.format(vcodec="avc1", abr=999)]
        output = engine.select_audio(self.info(formats))
        self.assertEqual(output["bitrate"], 128)
        self.assertEqual(output["song"]["artist"], "Artist")

    def test_original_language_and_dynamics_win_over_dubs_and_drc(self):
        dubs = [self.format(format_id="140-8", language="mr", language_preference=-1, abr=129.478),
                self.format(format_id="140-23", language="en", language_preference=10, abr=129.475),
                self.format(format_id="139-23", language="en", language_preference=10, abr=48.8)]
        self.assertEqual(engine.select_audio(self.info(dubs))["audio_format_id"], "140-23")
        levels = [self.format(format_id="140-drc", abr=129.5), self.format(format_id="140", abr=129.5), self.format(format_id="139", abr=48.8)]
        self.assertEqual(engine.select_audio(self.info(levels))["audio_format_id"], "140")

    def resolve_with(self, refused, size=4_000_000, requests=1):
        """Each entry of refused describes one new visitor: is it cut off after the first megabyte?"""
        class HTTPError(Exception):
            def __init__(self, status): self.status = status
        visitors, info = [], self.info([self.format(filesize=size)])
        class FakeYDL:
            def __init__(self, options): self.refused = refused[len(visitors)]; self.closed = False; self.params = dict(options); visitors.append(self)
            def close(self): self.closed = True
            def extract_info(self, query, download): return info
            def urlopen(self, request):
                self.range = request.headers["Range"]
                if self.refused: raise HTTPError(403)
                return Mock()
        engine.swap_session()
        self.addCleanup(engine.swap_session)
        modules = {"yt_dlp": types.SimpleNamespace(YoutubeDL=FakeYDL), "certifi": types.SimpleNamespace(where=lambda: "ca.pem"),
                   "yt_dlp.networking": types.SimpleNamespace(Request=lambda url, headers, extensions: types.SimpleNamespace(url=url, headers=headers)),
                   "yt_dlp.networking.exceptions": types.SimpleNamespace(HTTPError=HTTPError),
                   "music_catalog": types.SimpleNamespace(playback_metadata=lambda *args: {})}
        with patch.dict(sys.modules, modules):
            results = [json.loads(engine.dispatch(json.dumps({"op": "resolve", "id": ID}))) for _ in range(requests)]
        return results, visitors

    def test_replaces_a_visitor_that_is_cut_off_and_keeps_a_good_one(self):
        results, visitors = self.resolve_with([True, True, False], requests=3)
        self.assertTrue(all(result["ok"] for result in results))
        self.assertEqual([visitor.closed for visitor in visitors], [True, True, False])
        self.assertEqual(visitors[0].range, "bytes=3999998-3999999")
        self.assertEqual(visitors[0].params["extractor_args"], {"youtube": {"player_client": ["visionos"], "skip": ["hls", "dash"]}})

    def test_stops_looking_for_a_better_visitor_and_skips_the_check_without_a_size(self):
        results, visitors = self.resolve_with([True] * 5)
        self.assertTrue(results[0]["ok"]); self.assertEqual(len(visitors), 5)
        results, visitors = self.resolve_with([True], size=None)
        self.assertTrue(results[0]["ok"]); self.assertEqual(len(visitors), 1)

    def test_bot_check_is_explained_without_the_original_error(self):
        class FakeYDL:
            def __init__(self, options): self.params = dict(options)
            def close(self): pass
            def extract_info(self, query, download): raise RuntimeError("Sign in to confirm you’re not a bot. token=abc")
        engine.swap_session()
        with patch.dict(sys.modules, {"yt_dlp": types.SimpleNamespace(YoutubeDL=FakeYDL), "certifi": types.SimpleNamespace(where=lambda: "ca.pem")}):
            result = json.loads(engine.dispatch(json.dumps({"op": "resolve", "id": ID})))
        self.assertEqual(result, {"ok": False, "error": engine.BOT_CHECK})
        self.assertIsNone(engine._session)

    def test_a_call_that_stopped_answering_never_shares_its_visitor(self):
        stuck, release, visitors = threading.Event(), threading.Event(), []
        info = self.info([self.format()])
        class FakeYDL:
            def __init__(self, options): self.params = dict(options); self.users = 0; self.shared = False; self.closed = False; visitors.append(self)
            def close(self): self.closed = True
            def extract_info(self, query, download):
                self.users += 1; self.shared |= self.users > 1
                if len(visitors) == 1 and not stuck.is_set():
                    stuck.set(); release.wait(10)
                self.users -= 1
                return info
        engine.swap_session()
        self.addCleanup(engine.swap_session)
        request = json.dumps({"op": "resolve", "id": ID})
        modules = {"yt_dlp": types.SimpleNamespace(YoutubeDL=FakeYDL), "certifi": types.SimpleNamespace(where=lambda: "ca.pem"),
                   "music_catalog": types.SimpleNamespace(playback_metadata=lambda *args: {})}
        with patch.dict(sys.modules, modules):
            first = threading.Thread(target=engine.dispatch, args=(request,))
            first.start(); self.assertTrue(stuck.wait(10))
            self.assertTrue(json.loads(engine.dispatch(request))["ok"])
            self.assertEqual(len(visitors), 2); self.assertIs(engine._session.ydl, visitors[1])
            release.set(); first.join(10)
            self.assertIs(engine._session.ydl, visitors[0], "The visitor that finished last is kept")
            self.assertTrue(json.loads(engine.dispatch(request))["ok"])
        self.assertEqual(len(visitors), 2)
        self.assertEqual([v.closed for v in visitors], [False, True])
        self.assertFalse(any(v.shared for v in visitors))

    def play(self, fails=lambda params: False):
        """A downloader that YouTube tells who it is, as the real one does."""
        made, info = [], self.info([self.format(format_id="140")])
        answer = {"playerConfig": {"audioConfig": {"trackAbsoluteLoudnessLkfs": -9}},
                  "streamingData": {"adaptiveFormats": [{"itag": 140, "mimeType": "audio/mp4", "approxDurationMs": "180500"}]}}
        class Extractor:
            def _extract_player_response(self, client, video, visitor_data=None): return answer
        class FakeYDL:
            def __init__(self, options): self.params = dict(options); self.extractor = Extractor(); self.asked = []; made.append(self)
            def get_info_extractor(self, key): return self.extractor
            def close(self): pass
            def extract_info(self, query, download):
                asked = self.params["extractor_args"]["youtube"]; self.asked.append(asked)
                if fails(asked): raise RuntimeError("Not available")
                self.extractor._extract_player_response("visionos", ID, visitor_data=asked.get("visitor_data", [f"new-{len(made)}"])[0])
                return info
        engine.swap_session()
        self.addCleanup(engine.swap_session)
        metadata = Mock(return_value={})
        modules = {"yt_dlp": types.SimpleNamespace(YoutubeDL=FakeYDL), "certifi": types.SimpleNamespace(where=lambda: "ca.pem"),
                   "music_catalog": types.SimpleNamespace(playback_metadata=metadata)}
        def ask(**values):
            with patch.dict(sys.modules, modules):
                return json.loads(engine.dispatch(json.dumps({"op": "resolve", "id": ID, **values})))
        return ask, made, metadata, answer

    def test_a_known_visitor_plays_without_the_watch_page(self):
        ask, made, metadata, answer = self.play()
        self.assertTrue(ask(links_only="1")["ok"])
        self.assertNotIn("player_skip", made[0].asked[0], "YouTube has to introduce a visitor first")
        self.assertEqual(known.get("stream"), "new-1")
        self.assertTrue(ask(links_only="1")["ok"])
        self.assertEqual(made[0].asked[1]["player_skip"], ["webpage", "configs", "initial_data"])
        self.assertEqual(made[0].asked[1]["visitor_data"], ["new-1"])
        self.assertIs(metadata.call_args.args[2], answer)
        for request in ({}, {"op": "preview", "links_only": "1"}):
            self.assertTrue(ask(**request)["ok"])
            self.assertNotIn("player_skip", made[0].asked[-1], "Saved titles and chapters come from the watch page")
        engine.swap_session()  # The app starts again.
        self.assertTrue(ask(links_only="1")["ok"])
        self.assertEqual(made[1].asked[0]["visitor_data"], ["new-1"]); self.assertEqual(len(made), 2)

    def test_everything_is_read_when_the_links_alone_do_not_work(self):
        ask, made, _, _ = self.play(fails=lambda asked: "player_skip" in asked)
        known.put("stream", "stale")
        self.assertTrue(ask(links_only="1")["ok"])
        self.assertEqual(["player_skip" in d.asked[0] for d in made], [True, False])
        self.assertEqual(known.get("stream"), "new-2")

    def test_a_slow_connection_is_not_blamed_on_the_visitor(self):
        ask, made, _, _ = self.play(fails=lambda asked: True)
        known.put("stream", "good")
        with patch.object(engine.time, "monotonic", side_effect=[0, 20]):
            self.assertFalse(ask(links_only="1")["ok"])
        self.assertEqual(len(made), 1); self.assertEqual(known.get("stream"), "good")
        self.assertFalse(ask(links_only="1")["ok"])  # No connection at all: both ways fail at once.
        self.assertEqual(len(made), 3); self.assertEqual(known.get("stream"), "good")

    def test_search_asks_for_the_visible_fields_and_falls_back(self):
        class Extractor:
            def _download_json(self, url, video, query=None): return query
        for trimmed_result, attempts in (([{"id": ID}], 1), ([], 2)):
            made = []
            class FakeYDL:
                def __init__(self, options): self.params = dict(options); self.extractor = Extractor(); made.append(self)
                def __enter__(self): return self
                def __exit__(self, *args): pass
                def get_info_extractor(self, key): return self.extractor
                def extract_info(self, query, download):
                    self.query = self.extractor._download_json("https://www.youtube.com/youtubei/v1/search", "x", query={"key": "1"})
                    return {"_type": "playlist", "entries": trimmed_result if "$fields" in self.query else [{"id": ID}, {"id": ID}]}
            with patch.dict(sys.modules, {"yt_dlp": types.SimpleNamespace(YoutubeDL=FakeYDL)}):
                found = engine.find_songs({"quiet": True}, "ytsearch21:Song")
            self.assertEqual(len(made), attempts); self.assertEqual(len(found), attempts)
            self.assertEqual(made[0].query, {"key": "1", "$fields": engine.SEARCH_FIELDS})
            self.assertEqual(made[-1].query.get("$fields"), engine.SEARCH_FIELDS if attempts == 1 else None)

    def test_no_fake_m4a_for_unsupported_format(self):
        for fmt in [self.format(ext="webm", acodec="opus"), self.format(protocol="m3u8_native"), self.format(has_drm=True), self.format(vcodec="h264")]:
            with self.subTest(fmt=fmt), self.assertRaises(ValueError): engine.select_audio(self.info([fmt]))

    def test_source_and_header_validation(self):
        for url in ["http://r1.googlevideo.com/a", "https://googlevideo.com.evil.example/a", "https://evil.example/a"]:
            with self.subTest(url=url), self.assertRaises(ValueError): engine.select_audio(self.info([self.format(url=url)]))
        info = self.info([self.format(http_headers={"User-Agent": "test", "Cookie": "secret", "Authorization": "secret"})])
        result = engine.select_audio(info)
        self.assertEqual(result["headers"], {"User-Agent": "test"})

    def test_live_is_rejected(self):
        for flag in [{"is_live": True}, {"live_status": "is_upcoming"}]:
            with self.subTest(flag=flag), self.assertRaises(ValueError): engine.select_audio({**self.info([self.format()]), **flag})

    def broadcast(self, status="is_live"):
        """What YouTube really answers for a broadcast: sound and pictures in separate lists."""
        pieces = {"protocol": "m3u8_native", "ext": "mp4", "acodec": None, "url": "https://manifest.googlevideo.com/api/manifest/hls_playlist/index.m3u8"}
        return {**self.info([self.format(**{**pieces, "format_id": "233", "abr": None}), self.format(**{**pieces, "format_id": "234", "abr": None}),
                             self.format(**{**pieces, "format_id": "232", "vcodec": "avc1", "acodec": "none"})]),
                "duration": None, "live_status": status}

    def test_only_the_sound_of_a_broadcast_is_used(self):
        output = engine.select_sound(self.broadcast(), live=True)
        self.assertEqual((output["audio_format_id"], output["live"], output["bytes"]), ("234", True, 0))
        self.assertFalse(engine.select_sound(self.broadcast("post_live"), live=True)["live"])
        for status, live in [("is_live", False), ("is_upcoming", True)]:
            with self.subTest(status=status), self.assertRaises(ValueError): engine.select_sound(self.broadcast(status), live)
        pictures = self.broadcast()
        pictures["formats"] = pictures["formats"][2:]
        with self.assertRaises(ValueError): engine.select_sound(pictures, live=True)
        elsewhere = self.broadcast()
        for fmt in elsewhere["formats"]: fmt["url"] = "https://evil.example/index.m3u8"
        with self.assertRaises(ValueError): engine.select_sound(elsewhere, live=True)

    def test_a_broadcast_that_ended_plays_its_recording(self):
        recording = {**self.info([self.format(format_id="140")]), "live_status": "was_live", "was_live": True}
        output = engine.select_sound(recording, live=True)
        self.assertEqual(output["audio_format_id"], "140"); self.assertNotIn("live", output)

    def test_lists_of_pieces_are_read_only_for_broadcasts(self):
        asked, info = [], self.broadcast()
        class FakeYDL:
            def __init__(self, options): self.params = dict(options)
            def close(self): pass
            def extract_info(self, query, download):
                asked.append(self.params["extractor_args"]["youtube"]["skip"])
                return info
        engine.swap_session()
        self.addCleanup(engine.swap_session)
        metadata = Mock(return_value={})
        modules = {"yt_dlp": types.SimpleNamespace(YoutubeDL=FakeYDL), "certifi": types.SimpleNamespace(where=lambda: "ca.pem"),
                   "music_catalog": types.SimpleNamespace(playback_metadata=metadata)}
        with patch.dict(sys.modules, modules):
            result = json.loads(engine.dispatch(json.dumps({"op": "resolve", "id": ID, "live": "1"})))
            self.assertTrue(result["ok"]); self.assertTrue(result["live"]); self.assertEqual(result["song"]["duration"], 0)
            metadata.assert_not_called()
            info = {**self.info([self.format()])}
            self.assertTrue(json.loads(engine.dispatch(json.dumps({"op": "resolve", "id": ID})))["ok"])
        self.assertEqual(asked, [["dash"], ["hls", "dash"]], "The same visitor must go back to whole files for music")

    def recording(self, **more):
        """A long recording has one large file and, for both qualities, a list of short pieces."""
        pieces = {"protocol": "m3u8_native", "ext": "mp4", "acodec": None, "abr": None}
        host = "https://manifest.googlevideo.com/"
        return {**self.info([self.format(format_id="140"), self.format(**{**pieces, "format_id": "233", "url": host + "low"}),
                             self.format(**{**pieces, "format_id": "234", "url": host + "usual"}),
                             self.format(**{**pieces, "format_id": "232", "vcodec": "avc1", "acodec": "none", "url": host + "video"})]), "duration": 9726, **more}

    def test_long_recordings_offer_short_pieces_in_both_qualities(self):
        self.assertEqual([(p["url"][-5:], p["codecs"]) for p in engine.sound_pieces(self.recording())], [("usual", "mp4a.40.2"), ("m/low", "mp4a.40.5")])
        self.assertEqual(engine.sound_pieces(self.info([self.format()])), [])
        dubbed = self.recording()
        original = dubbed["formats"][2]
        original["language_preference"] = 10
        dubbed["formats"].insert(0, {**original, "format_id": "234-1", "url": "https://manifest.googlevideo.com/dubbed", "language_preference": -1})
        self.assertEqual([p["url"][-5:] for p in engine.sound_pieces(dubbed)], ["usual"], "Another language must not be mixed in")
        elsewhere = self.recording()
        for fmt in elsewhere["formats"]: fmt["url"] = "https://evil.example/list"
        self.assertEqual(engine.sound_pieces(elsewhere), [])

    def test_pieces_come_only_when_asked_for_and_the_whole_file_stays(self):
        asked, info = [], self.recording()
        class FakeYDL:
            def __init__(self, options): self.params = dict(options)
            def close(self): pass
            def extract_info(self, query, download):
                asked.append(self.params["extractor_args"]["youtube"]["skip"])
                return info
        engine.swap_session()
        self.addCleanup(engine.swap_session)
        modules = {"yt_dlp": types.SimpleNamespace(YoutubeDL=FakeYDL), "certifi": types.SimpleNamespace(where=lambda: "ca.pem"),
                   "music_catalog": types.SimpleNamespace(playback_metadata=lambda *args: {"loudness_db": 2})}
        with patch.dict(sys.modules, modules):
            long = json.loads(engine.dispatch(json.dumps({"op": "resolve", "id": ID, "pieces": "1"})))
            short = json.loads(engine.dispatch(json.dumps({"op": "resolve", "id": ID})))
        self.assertEqual(asked, [["dash"], ["hls", "dash"]])
        self.assertEqual((long["audio_format_id"], len(long["pieces"]), long["loudness_db"]), ("140", 2, 2))
        self.assertEqual(long["url"], short["url"]); self.assertNotIn("pieces", short)

    def test_each_search_scope_asks_youtube_differently(self):
        queries = []
        # Search results name only live_status. A looked-up link also has is_live.
        rows = [{"id": "aaaaaaaaaaa", "title": "On air", "live_status": "is_live", "duration": None}, {"id": "bbbbbbbbbbb", "title": "Talk", "duration": 60},
                {"id": "ccccccccccc", "title": "Later", "live_status": "is_upcoming"}]
        class FakeYDL:
            def __init__(self, options): pass
            def __enter__(self): return self
            def __exit__(self, *args): pass
            def extract_info(self, query, download=False):
                queries.append(query)
                return {**rows[0], "is_live": True} if "watch?v=" in query else {"_type": "playlist", "entries": rows}
        def ask(query="News", **values):
            return json.loads(engine.dispatch(json.dumps({"op": "search", "query": query, **values})))
        with patch.dict(sys.modules, {"yt_dlp": types.SimpleNamespace(YoutubeDL=FakeYDL), "certifi": types.SimpleNamespace(where=lambda: "ca.pem")}):
            found = {scope: [(s["title"], s.get("live")) for s in ask(**({"scope": scope} if scope else {}))["songs"]] for scope in (None, "talk", "live")}
            link = ask("https://www.youtube.com/live/" + ID, scope="talk")
            refused = ask("https://www.youtube.com/live/" + ID)
        self.assertEqual(found, {None: [("Talk", None)], "talk": [("On air", True), ("Talk", None)], "live": [("On air", True)]})
        self.assertEqual(queries[0], "ytsearch21:News 音楽"); self.assertEqual(queries[1], "ytsearch21:News")
        self.assertEqual(queries[2], "https://www.youtube.com/results?search_query=News&sp=EgJAAQ%3D%3D")
        self.assertEqual(link["songs"][0]["live"], True)
        self.assertFalse(refused["ok"]); self.assertIn("ラジオ", refused["error"])

    def test_only_the_radio_tab_learns_the_channel_and_asks_in_japanese(self):
        row, languages = {"id": "bbbbbbbbbbb", "title": "Talk", "duration": 60, "channel": "Station", "channel_id": "UC" + "a" * 22,
                          "thumbnails": [{"url": "https://i.ytimg.com/vi/bbbbbbbbbbb/hq720.jpg", "width": 720, "height": 720}]}, []
        class FakeYDL:
            def __init__(self, options): languages.append(options.get("extractor_args", {}).get("youtube"))
            def __enter__(self): return self
            def __exit__(self, *args): pass
            def get_info_extractor(self, name): return types.SimpleNamespace(_download_json=None)
            def extract_info(self, query, download=False): return {"_type": "playlist", "entries": [row]}
        with patch.dict(sys.modules, {"yt_dlp": types.SimpleNamespace(YoutubeDL=FakeYDL), "certifi": types.SimpleNamespace(where=lambda: "ca.pem")}):
            music, talk = (json.loads(engine.dispatch(json.dumps({"op": "search", "query": "News", **values})))["songs"][0] for values in ({}, {"scope": "talk"}))
        self.assertNotIn("show", music)
        self.assertEqual(talk["show"], {"id": "UC" + "a" * 22, "kind": "channel", "title": "Station", "subtitle": "", "thumbnail": None})
        self.assertEqual(languages, [None, {"lang": ["ja"]}])
        self.assertIsNone(engine.channel({"channel_id": "UC1", "channel": "Station"}))

    def test_channel_lists_broadcasts_first_and_then_the_newest_recordings(self):
        ident, pages = "UC" + "a" * 22, []
        icon, banner = "https://yt3.googleusercontent.com/icon=s900", "https://yt3.googleusercontent.com/banner=w1060"
        tabs = {"streams": [{"id": "live0000001", "title": "On air", "live_status": "is_live", "timestamp": 9}, {"id": "later000001", "title": "Later", "live_status": "is_upcoming"},
                            {"id": "old00000001", "title": "Last week", "duration": 60, "timestamp": 1}],
                "videos": [{"id": "new00000001", "title": "Today", "duration": 30, "timestamp": 5}, {"id": "old00000001", "title": "Last week", "duration": 60, "timestamp": 1},
                           {"id": "members0001", "title": "No length", "timestamp": 6}]}
        class FakeYDL:
            def __init__(self, options): pass
            def __enter__(self): return self
            def __exit__(self, *args): pass
            def get_info_extractor(self, name): return types.SimpleNamespace(extract_relative_time=lambda text: text)
            def extract_info(self, url, download=False):
                pages.append(url)
                tab = url.rsplit("/", 1)[1]
                if tab not in tabs: raise RuntimeError("This channel does not have a tab")
                return {"channel": "Station", "entries": tabs[tab], "thumbnails": [{"url": banner, "width": 1060, "height": 175}, {"url": icon, "width": 900, "height": 900}]}
        def ask(): return json.loads(engine.dispatch(json.dumps({"op": "follow_feed", "kind": "channel", "id": ident})))
        with patch.dict(sys.modules, {"yt_dlp": types.SimpleNamespace(YoutubeDL=FakeYDL), "certifi": types.SimpleNamespace(where=lambda: "ca.pem")}):
            both = ask()
            del tabs["streams"]
            recorded = ask()
            del tabs["videos"]
            nothing = ask()
        self.assertEqual(pages[0], f"https://www.youtube.com/channel/{ident}/streams")
        self.assertEqual([(s["id"], s.get("live")) for s in both["songs"]], [("live0000001", True), ("new00000001", None), ("old00000001", None)])
        self.assertEqual(both["songs"][0]["artist"], "Station")
        self.assertEqual(both["follow"], {"id": ident, "kind": "channel", "title": "Station", "subtitle": "", "thumbnail": icon})
        self.assertEqual([s["id"] for s in recorded["songs"]], ["new00000001", "old00000001"])
        self.assertFalse(nothing["ok"])
        with self.assertRaises(ValueError): engine.channel_feed({}, "https://evil.example/")

    def test_japanese_ages_are_understood(self):
        extractor = types.SimpleNamespace(extract_relative_time=lambda text: text)
        engine.read_japanese_ages(types.SimpleNamespace(get_info_extractor=lambda name: extractor))
        read = {"3 日前": "3 day ago", "11 か月前 に配信済み": "11 month ago に配信済み", "2 時間前": "2 hour ago", "5 分前": "5 minute ago",
                "1 週間前": "1 week ago", "4 年前": "4 year ago", "3 days ago": "3 days ago"}
        for text, expected in read.items():
            with self.subTest(text=text): self.assertEqual(extractor.extract_relative_time(text), expected)

    def test_prefers_music_metadata(self):
        song = engine.song({"id": ID, "title": "Uploaded title", "track": "Song title", "artist": "Artist", "uploader": "Channel", "duration": None})
        self.assertEqual(song["title"], "Song title"); self.assertEqual(song["artist"], "Artist"); self.assertEqual(song["duration"], 0)

    def test_search_contract_and_error_does_not_leak_tokens(self):
        queries = []
        class FakeYDL:
            def __init__(self, options): pass
            def __enter__(self): return self
            def __exit__(self, *args): pass
            def extract_info(self, query, download=False):
                queries.append(query)
                if "failure" in query: raise RuntimeError("secret token=abc media URL")
                return {"_type": "playlist", "entries": [{"id": ID, "title": "Song", "duration": 15}, None, {"id": "bad"}]}
        with patch.dict(sys.modules, {"yt_dlp": types.SimpleNamespace(YoutubeDL=FakeYDL), "certifi": types.SimpleNamespace(where=lambda: "ca.pem")}):
            result = json.loads(engine.dispatch(json.dumps({"op": "search", "query": "Song"})))
            self.assertTrue(result["ok"]); self.assertEqual(len(result["songs"]), 1)
            engine.dispatch(json.dumps({"op": "search", "query": "TaylorSwift"}))
            self.assertTrue(queries[-1].startswith("ytsearch21:TaylorSwift"))
            error = engine.dispatch(json.dumps({"op": "search", "query": "failure"}))
            self.assertNotIn("secret", error); self.assertFalse(json.loads(error)["ok"])

    def test_search_pages_use_raw_offsets_and_lookahead_even_when_entries_are_filtered(self):
        calls = []
        class FakeYDL:
            def __init__(self, options): self.options = options
            def __enter__(self): return self
            def __exit__(self, *args): pass
            def extract_info(self, query, download=False):
                calls.append((query, self.options.copy()))
                start = self.options.get("playliststart", 1) - 1
                return {"_type": "playlist", "entries": [
                    {"id": f"{i:011d}", "title": "Song", "is_live": i == 2} for i in range(start, min(start + 21, 43))]}
        with patch.dict(sys.modules, {"yt_dlp": types.SimpleNamespace(YoutubeDL=FakeYDL), "certifi": types.SimpleNamespace(where=lambda: "ca.pem")}):
            first = json.loads(engine.dispatch(json.dumps({"op": "search", "query": "Song"})))
            second = json.loads(engine.dispatch(json.dumps({"op": "search", "query": "Song", "offset": "20"})))
            last = json.loads(engine.dispatch(json.dumps({"op": "search", "query": "Song", "offset": "40"})))
        self.assertEqual(first["next_offset"], 20); self.assertEqual(len(first["songs"]), 19)
        self.assertTrue(first["has_more"]); self.assertTrue(second["has_more"])
        self.assertFalse(last["has_more"]); self.assertEqual(len(last["songs"]), 3)
        self.assertEqual(calls[1][1]["playliststart"], 21); self.assertEqual(calls[1][1]["playlistend"], 41)
        self.assertEqual(calls[1][0], "ytsearch41:Song 音楽")
        self.assertEqual(len({s["id"] for p in [first, second, last] for s in p["songs"]}), 42)

    def test_invalid_search_offset_is_rejected(self):
        with patch.dict(sys.modules, {"yt_dlp": types.SimpleNamespace(YoutubeDL=object), "certifi": types.SimpleNamespace(where=lambda: "ca.pem")}):
            for offset in [-1, 1000, "bad"]:
                result = json.loads(engine.dispatch(json.dumps({"op": "search", "query": "Song", "offset": offset})))
                self.assertFalse(result["ok"])

    def test_official_audio_fallback_requires_explicit_age_gate_and_playback_opt_in(self):
        class DownloadError(Exception): pass
        alternate = "official123"
        finder = Mock(return_value=alternate)
        ydl = Mock()
        with patch.dict(sys.modules, {"yt_dlp.utils": types.SimpleNamespace(DownloadError=DownloadError),
                                      "music_catalog": types.SimpleNamespace(find_official_audio=finder)}):
            for enabled, message in [(False, "Sign in to confirm your age"), (True, "Sign in to confirm you're not a bot"),
                                     (True, "The read operation timed out"), (True, "Not available in your country")]:
                ydl.extract_info.side_effect = DownloadError(message)
                with self.assertRaises(DownloadError):
                    engine.resolve_playback(ydl, ID, enabled)
            finder.assert_not_called()
            ydl.extract_info.side_effect = [DownloadError("Sign in to confirm your age"),
                                            {**self.info([self.format()]), "id": alternate, "age_limit": 0}]
            result = engine.resolve_playback(ydl, ID, True)
            self.assertEqual(result["audio_source_id"], alternate)
            self.assertEqual(result["song"]["id"], alternate)
            finder.assert_called_once_with(ID)
            ydl.extract_info.side_effect = [DownloadError("Sign in to confirm your age"),
                                            {**self.info([self.format()]), "id": alternate, "age_limit": 0}]
            preview = engine.resolve_playback(ydl, ID, True, engine.preview_window)
            self.assertEqual((preview["audio_source_id"], preview["preview_start"]), (alternate, 72))

    def test_official_audio_rejects_an_age_restricted_or_mismatched_alternative(self):
        class DownloadError(Exception): pass
        finder = Mock(return_value="official123")
        ydl = Mock()
        with patch.dict(sys.modules, {"yt_dlp.utils": types.SimpleNamespace(DownloadError=DownloadError),
                                      "music_catalog": types.SimpleNamespace(find_official_audio=finder)}):
            for info in [self.info([self.format()]), {**self.info([self.format()]), "id": "official123", "age_limit": 18}]:
                ydl.extract_info.side_effect = [DownloadError("This video is age-restricted"), info]
                with self.assertRaisesRegex(ValueError, "年齢確認"):
                    engine.resolve_playback(ydl, ID, True)
            finder.return_value = None
            ydl.extract_info.reset_mock(side_effect=True)
            ydl.extract_info.side_effect = DownloadError("Sign in to confirm your age")
            with self.assertRaisesRegex(ValueError, "年齢確認"):
                engine.resolve_playback(ydl, ID, True)
            self.assertEqual(ydl.extract_info.call_count, 1)

    def test_preview_uses_named_chorus_and_respects_chapter_end(self):
        result = engine.preview_window({"duration": 200, "chapters": [
            {"title": "Pre-Chorus", "start_time": 30},
            {"title": "サビ", "start_time": 48, "end_time": 58}]})
        self.assertEqual(result, {"preview_start": 48, "preview_end": 58, "preview_kind": "chorus"})

    def test_preview_fallback_short_unknown_and_invalid_chapters(self):
        for duration, start, end in [(200, 80, 95), (20, 5, 20), (7, 0, 7), (None, 0, 15)]:
            result = engine.preview_window({"duration": duration, "chapters": [None,
                {"title": "サビ前", "start_time": 2}, {"title": "Chorus", "start_time": float("nan")},
                {"title": "Chorus", "start_time": -1}]})
            self.assertEqual((result["preview_start"], result["preview_end"]), (start, end))
            self.assertNotEqual(result["preview_kind"], "chorus")
        self.assertEqual(engine.preview_window({"duration": 30, "chapters": [
            {"title": "Chorus", "start_time": 100}]} )["preview_start"], 12)

    def test_preview_resolves_without_download_or_lower_quality(self):
        calls = []
        info = self.info([self.format(abr=64), self.format(abr=128)])
        class FakeYDL:
            def __init__(self, options): self.params = dict(options); calls.append(options)
            def __enter__(self): return self
            def __exit__(self, *args): pass
            def close(self): pass
            def extract_info(self, query, download):
                calls.append((query, download)); return info
        engine.swap_session()
        self.addCleanup(engine.swap_session)
        with patch.dict(sys.modules, {"yt_dlp": types.SimpleNamespace(YoutubeDL=FakeYDL), "certifi": types.SimpleNamespace(where=lambda: "ca.pem")}):
            result = json.loads(engine.dispatch(json.dumps({"op": "preview", "id": ID})))
        self.assertTrue(result["ok"]); self.assertEqual(result["bitrate"], 128)
        self.assertEqual(result["song"], engine.song(info)); self.assertTrue(calls[0]["skip_download"])
        self.assertFalse(calls[1][1]); self.assertEqual(result["preview_end"] - result["preview_start"], 15)


if __name__ == "__main__": unittest.main()
