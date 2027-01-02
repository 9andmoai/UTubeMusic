import importlib.util
from pathlib import Path
import unittest
from unittest.mock import Mock, patch
import types
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Python"))
import visitors

visitors.location = lambda: None  # Never write to this computer's home folder.
spec = importlib.util.spec_from_file_location("catalog", Path(__file__).resolve().parents[1] / "Python/music_catalog.py")
catalog = importlib.util.module_from_spec(spec); spec.loader.exec_module(catalog)


class CatalogTests(unittest.TestCase):
    def test_album_browse_id_wins_over_audio_playlist_id(self):
        value = catalog.item({"browseId": "MPREb_album", "playlistId": "OLAK5uy_audio", "title": "Album", "artists": [{"name": "Artist"}]})
        self.assertEqual(value["kind"], "album"); self.assertEqual(value["id"], "MPREb_album")
        self.assertEqual(catalog.item({"browseId": "VLPL12345", "author": "Creator"})["subtitle"], "Creator")
        self.assertIsNone(catalog.item({"browseId": "UCartist"}))

    def test_collection_links_reject_lookalike_hosts_and_private_library(self):
        self.assertEqual(catalog.collection_ref("https://music.youtube.com/playlist?list=OLAK5uy_test"), "OLAK5uy_test")
        self.assertEqual(catalog.collection_ref("https://music.youtube.com/browse/MPREb_album"), "MPREb_album")
        for value in ["https://music.youtube.com.evil.test/playlist?list=PL123", "https://user:pass@youtube.com/playlist?list=PL123", "http://youtube.com/playlist?list=PL123", "LL", "../secret"]:
            with self.subTest(value=value), self.assertRaises(ValueError): catalog.collection_ref(value)

    def fake(self, tracks=None, count=None):
        class Session:
            def __enter__(self): return self
            def __exit__(self, *args): pass
            def request(self, *args, **kwargs): pass
        class API:
            def __init__(self, **kwargs): self.language = kwargs["language"]; self.params = "?alt=json"
            def get_home(self, limit):
                return [{"title": "Public", "contents": [{"browseId": "MPREb_album"}, {"browseId": "UCartist"}, {"browseId": "MPREb_album"}]}]
            def search(self, query, filter, limit):
                if self.language != "en": raise AssertionError("Pinned parser needs English filtered-search metadata")
                return [{"browseId": f"VLPL{i:05d}", "title": "Playlist"} for i in range(min(limit, 45))]
            def get_playlist(self, ident, limit):
                return {"title": "Original", "tracks": tracks or [], "trackCount": count or len(tracks or [])}
        return patch.dict(sys.modules, {"requests": types.SimpleNamespace(Session=Session), "certifi": types.SimpleNamespace(where=lambda: "ca.pem"), "ytmusicapi": types.SimpleNamespace(YTMusic=API)})

    def test_lyrics_require_the_exact_recording_and_preserve_timing(self):
        line = types.SimpleNamespace(text="Demo", start_time=1250, end_time=2000)
        invalid = types.SimpleNamespace(text="Skip", start_time=2000, end_time=1000)
        ident = "01234567890"
        api = Mock(params="")
        api.get_watch_playlist.return_value = {"tracks": [{"videoId": "different01"}], "lyrics": "MPLYt_demo"}
        self.assertIsNone(catalog.song_lyrics(api, ident))
        api.get_lyrics.assert_not_called()
        api.get_watch_playlist.return_value["tracks"][0]["videoId"] = ident
        api.get_lyrics.return_value = {"lyrics": [invalid, line], "hasTimestamps": True, "source": "Demo source"}
        self.assertEqual(catalog.song_lyrics(api, ident),
                         {"lines": [{"text": "Demo", "start": 1.25, "end": 2.0}], "source": "Demo source"})
        api.get_lyrics.assert_called_once_with("MPLYt_demo", timestamps=True)

    def test_lyrics_ask_only_for_what_is_shown(self):
        ident, sent = "01234567890", []
        def tab(**values): return {"tabRenderer": values}
        def answer(row, *tabs):
            queue = tab(content={"musicQueueRenderer": {"content": {"playlistPanelRenderer": {"contents": [row]}}}})
            return {"contents": {"singleColumnMusicWatchNextResultsRenderer": {"tabbedRenderer": {"watchNextTabbedResultsRenderer": {"tabs": [queue, *tabs]}}}}}
        song = {"playlistPanelVideoRenderer": {"videoId": ident}}
        page = {"browseEndpoint": {"browseId": "MPLYt_demo"}}
        api = Mock(params="?alt=json")
        def send(endpoint, body): sent.append(api.params); return reply
        api._send_request.side_effect = send
        for reply, expected in [(answer(song, tab(endpoint=page)), (ident, "MPLYt_demo")),
                                (answer({"playlistPanelVideoWrapperRenderer": {"primaryRenderer": song}}, tab(endpoint=page)), (ident, "MPLYt_demo")),
                                (answer(song, tab(endpoint=page, unselectable=True)), (ident, None))]:
            self.assertEqual(catalog.lyrics_page(api, ident), expected)
        api.get_watch_playlist.assert_not_called()
        self.assertEqual(sent, ["?alt=json&$fields=" + catalog.WATCH_FIELDS] * 3); self.assertEqual(api.params, "?alt=json")
        reply = {"contents": {}}
        api.get_watch_playlist.return_value = {"tracks": [{"videoId": ident}], "lyrics": "MPLYt_old"}
        self.assertEqual(catalog.lyrics_page(api, ident), (ident, "MPLYt_old"), "An unknown layout is read the long way")

    def test_a_refused_shortcut_asks_for_everything(self):
        api, sent = Mock(params="?alt=json"), []
        def ask():
            sent.append(api.params)
            if "$fields" in api.params: raise RuntimeError("Server returned HTTP 400")
            return "everything"
        self.assertEqual(catalog.trimmed(api, "contents", ask), "everything")
        self.assertEqual(sent, ["?alt=json&$fields=contents", "?alt=json"])

    def test_the_player_answer_replaces_a_request_for_loudness_and_length(self):
        answer = {"playerConfig": {"audioConfig": {"trackAbsoluteLoudnessLkfs": -15.99}},
                  "streamingData": {"adaptiveFormats": [{"itag": 140, "mimeType": "audio/mp4", "approxDurationMs": "213573"}]}}
        with patch.dict(sys.modules, {"requests": None}):
            result = catalog.playback_metadata("01234567890", "140", answer)
            self.assertAlmostEqual(result["loudness_db"], -8.99); self.assertEqual(result["audio_duration"], 213.573)
            for incomplete in (None, {}, {**answer, "streamingData": {}}, {**answer, "playerConfig": {}}):
                self.assertIsNone(catalog.known_metadata(incomplete, "140"))

    def test_youtube_music_introduces_a_visitor_only_once(self):
        visitors._known = {}
        self.addCleanup(lambda: setattr(visitors, "_known", {}))
        class API:
            made = []
            def __init__(self, **kwargs): self.params = ""; self.made.append(self)
            def get_search_suggestions(self, query):
                if query == "broken": raise RuntimeError("Server returned HTTP 400")
                self.__dict__.setdefault("base_headers", {"X-Goog-Visitor-Id": "music-1"}); return [query]
        helpers = types.SimpleNamespace(initialize_headers=dict)
        with self.fake(), patch.dict(sys.modules, {"ytmusicapi": types.SimpleNamespace(YTMusic=API), "ytmusicapi.helpers": helpers}):
            for query in ("a", "b"):
                self.assertEqual(catalog.dispatch({"op": "suggestions", "query": query})["suggestions"], [query])
            self.assertEqual(API.made[1].base_headers, {"X-Goog-Visitor-Id": "music-1"})
            self.assertEqual(API.made[1].params, "&prettyPrint=false")
            with self.assertRaises(RuntimeError): catalog.dispatch({"op": "suggestions", "query": "broken"})
        self.assertIsNone(visitors.get("music"), "A visitor that may be the problem is replaced")

    def test_visitors_survive_a_restart_for_a_week(self):
        import tempfile
        self.addCleanup(lambda: setattr(visitors, "_known", {}))
        with tempfile.TemporaryDirectory() as folder, patch.object(visitors, "location", lambda: folder + "/visitors.json"):
            visitors._known = None; self.assertIsNone(visitors.get("stream"))
            visitors.put("stream", "one"); visitors._known = None
            self.assertEqual(visitors.get("stream"), "one")
            later = visitors.time.time() + visitors.LIFETIME
            with patch.object(visitors.time, "time", return_value=later): self.assertIsNone(visitors.get("stream"))
            visitors.put("stream", None); visitors._known = None
            self.assertIsNone(visitors.get("stream"))
            Path(folder, "visitors.json").write_text("[broken")
            visitors._known = None; self.assertIsNone(visitors.get("stream"))

    def test_lyrics_with_no_timing_are_returned_as_text(self):
        api = Mock(params="")
        api.get_watch_playlist.return_value = {"tracks": [{"videoId": "01234567890"}], "lyrics": "MPLYt_demo"}
        api.get_lyrics.return_value = {"lyrics": "Demo", "hasTimestamps": False}
        self.assertEqual(catalog.song_lyrics(api, "01234567890"), {"text": "Demo", "source": None})

    def test_official_audio_uses_catalog_identity_and_rejects_ambiguous_editions(self):
        api = Mock()
        source = {"videoId": "AbCdEf123_-", "title": "Song", "length": "4:36",
                  "videoType": "MUSIC_VIDEO_TYPE_OMV", "artists": [{"id": "artist-id", "name": "Artist"}]}
        api.get_watch_playlist.return_value = {"tracks": [source]}
        official = {"videoId": "official123", "title": "Ｓｏｎｇ", "duration_seconds": 262,
                    "videoType": "MUSIC_VIDEO_TYPE_ATV", "album": {"id": "album"}, "artists": source["artists"]}
        cover = {**official, "videoId": "cover123456", "artists": [{"id": "cover-id", "name": "Artist"}]}
        live = {**official, "videoId": "live1234567", "title": "Song (Live)"}
        distant = {**official, "videoId": "other123456", "duration_seconds": 90}
        api.search.return_value = [cover, live, distant, official]
        self.assertEqual(catalog.official_audio_candidate(api, source["videoId"]), official["videoId"])
        api.search.return_value.append({**official, "videoId": "other123456", "duration_seconds": 281})
        self.assertIsNone(catalog.official_audio_candidate(api, source["videoId"]))

    def test_official_audio_prefers_a_catalog_counterpart_for_the_exact_source(self):
        api = Mock()
        source = {"videoId": "AbCdEf123_-", "videoType": "MUSIC_VIDEO_TYPE_OMV",
                  "counterpart": {"videoId": "official123", "videoType": "MUSIC_VIDEO_TYPE_ATV"}}
        api.get_watch_playlist.return_value = {"tracks": [source]}
        self.assertEqual(catalog.official_audio_candidate(api, source["videoId"]), "official123")
        self.assertIsNone(catalog.official_audio_candidate(api, "different01"))
        api.search.assert_not_called()

    def test_artist_feed_keeps_the_source_order_and_removes_duplicate_tracks(self):
        api = Mock()
        first = {"videoId": "00000000001", "title": "First", "artists": [{"name": "Artist"}]}
        second = {"videoId": "00000000002", "title": "Second", "duration_seconds": 190}
        api.get_artist.return_value = {"name": "Artist", "songs": {"results": [first, first, second]}}
        result = catalog.follow_feed(api, "artist", "UC" + "a" * 22)
        self.assertEqual([track["id"] for track in result["songs"]], [first["videoId"], second["videoId"]])
        self.assertEqual(result["songs"][1]["artist"], "Artist")
        self.assertEqual(result["songs"][1]["duration"], 190)

    def test_podcast_feed_resolves_publisher_and_preserves_episode_order(self):
        api = Mock()
        author = {"id": "UC" + "p" * 22, "name": "BBC News"}
        first = {"videoId": "00000000001", "title": "New", "duration": "1 hr 2 min 3 sec"}
        second = {"videoId": "00000000002", "title": "Old", "duration": "10:09"}
        api.get_podcast.return_value = {"title": "News", "author": author, "episodes": [first, first, second]}
        result = catalog.follow_feed(api, "podcast", "MPSPPL12345")
        self.assertEqual(result["publisher"]["id"], author["id"])
        self.assertEqual([s["id"] for s in result["songs"]], [first["videoId"], second["videoId"]])
        self.assertEqual([s["duration"] for s in result["songs"]], [3723, 609])

    def test_lengths_are_read_in_japanese_too(self):
        rows = [{"videoId": f"{i:011d}", "title": "Talk", "duration": text} for i, text in enumerate(["1 時間 6 分", "56 分", "45 秒", "1 hr 2 min"])]
        self.assertEqual([s["duration"] for s in catalog.episodes(rows, "Station", None)], [3960, 3360, 45, 3720])

    def test_channels_show_their_picture_instead_of_the_wide_banner(self):
        ident, icon = "UC" + "p" * 22, "https://yt3.googleusercontent.com/icon=w544-h544"
        banner = [{"url": "https://yt3.googleusercontent.com/banner=w1920-h800", "width": 1920, "height": 800}]
        api = Mock(params="")
        api.get_channel.return_value = {"title": "Station", "thumbnails": banner, "episodes": {"results": [{"videoId": "00000000001", "title": "New", "duration": "5 min"}]}}
        api._send_request.return_value = {"header": {"musicVisualHeaderRenderer": {"foregroundThumbnail": {"musicThumbnailRenderer": {"thumbnail": {"thumbnails": [{"url": icon, "width": 544, "height": 544}]}}}}}}
        feed = catalog.follow_feed(api, "publisher", ident)
        self.assertEqual(feed["follow"]["thumbnail"], icon); self.assertEqual(feed["songs"][0]["thumbnail"], icon)
        for kind in ("publisher", "channel"):
            self.assertEqual(catalog.respond(api, None, {"op": "follow_cover", "id": ident, "kind": kind})["cover"], icon)
        api.get_podcast.return_value = {"title": "News", "thumbnails": [{"url": "https://yt3.googleusercontent.com/cover=w544-h544", "width": 544, "height": 544}]}
        self.assertIn("/cover", catalog.respond(api, None, {"op": "follow_cover", "id": "MPSPPL12345", "kind": "podcast"})["cover"])
        for request in ({"id": ident, "kind": "artist"}, {"id": "MPSPPL12345", "kind": "channel"}, {"id": ident, "kind": "podcast"}):
            with self.subTest(request=request), self.assertRaises(ValueError): catalog.respond(api, None, {"op": "follow_cover", **request})
        api._send_request.return_value = {}
        self.assertIsNone(catalog.channel_icon(api, ident))

    def test_creator_names_are_read_from_every_shape(self):
        self.assertEqual(catalog.names({"name": "Station", "id": "UC1"}), "Station")
        self.assertEqual(catalog.names([{"name": "A"}, {"name": None}, {"name": "B"}]), "A / B")
        self.assertEqual(catalog.names(None), "")

    def test_charts_keep_the_popular_order_without_duplicates(self):
        rows = {"JP": [{"title": "デイリー トップ - 日本", "playlistId": "PLdaily01"}, {"title": "人気のミュージック ビデオ トップ 100", "playlistId": "PLtop0100"}, {"title": "関係ない一覧", "playlistId": "PLother01"}],
                "ZZ": [{"title": "世界で人気の曲", "playlistId": "PLworld01"}, {"title": "デイリー トップ - 日本", "playlistId": "PLdaily01"}]}
        api = type("Api", (), {"get_charts": lambda self, country: {"videos": rows[country]}})()
        self.assertEqual([entry["id"] for entry in catalog.chart_section(api)["items"]], ["PLtop0100", "PLdaily01", "PLworld01"])
        self.assertIsNone(catalog.chart_section(object()))

    def test_public_home_filters_artists_and_deduplicates(self):
        with self.fake(): result = catalog.dispatch({"op": "home"})
        self.assertEqual(len(result["sections"][0]["items"]), 1)

    def test_collection_search_pages(self):
        with self.fake():
            first = catalog.dispatch({"op": "catalog_search", "kind": "playlists", "query": "mix"})
            second = catalog.dispatch({"op": "catalog_search", "kind": "playlists", "query": "mix", "offset": "20"})
            last = catalog.dispatch({"op": "catalog_search", "kind": "playlists", "query": "mix", "offset": "40"})
        self.assertTrue(first["has_more"]); self.assertTrue(second["has_more"]); self.assertFalse(last["has_more"])
        self.assertEqual(second["items"][0]["id"], "PL00020"); self.assertEqual(len(last["items"]), 5)

    def test_collection_preserves_order_filters_unavailable_and_reports_exclusions(self):
        tracks = [{"videoId": f"{i:011d}", "title": str(i), "artists": [{"name": "Artist"}], "isAvailable": i != 1} for i in range(4)]
        tracks += [tracks[0], {"videoId": None}]
        with self.fake(tracks): result = catalog.dispatch({"op": "collection", "id": "PL12345"})
        self.assertEqual([s["title"] for s in result["songs"]], ["0", "2", "3"])
        self.assertEqual(result["unavailable"], 3)

    def test_oversized_collection_fails_instead_of_silent_partial_save(self):
        with self.fake(count=1001), self.assertRaises(ValueError): catalog.dispatch({"op": "collection", "id": "PL12345"})
