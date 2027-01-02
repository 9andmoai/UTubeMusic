"""On-device metadata/search only. Swift transfers and validates the audio.

No account, API key, remote helper, subprocess or FFmpeg is used here.
WebKit challenge support is experimental and must be tested on an actual iPhone.
"""
import json
import math
import re
import threading
import time
import urllib.parse

import visitors

VIDEO_ID = re.compile(r"^[A-Za-z0-9_-]{11}$")
CHANNEL_ID = re.compile(r"^UC[A-Za-z0-9_-]{22}$")
# Asked in English, YouTube translates the titles of Japanese broadcasts and talks.
JAPANESE = {"youtube": {"lang": ["ja"]}}
AGE_UNITS = {"秒": "second", "分": "minute", "時間": "hour", "日": "day", "週間": "week", "か月": "month", "年": "year"}
AGE = re.compile(r"(\d+)\s*(" + "|".join(AGE_UNITS) + ")前")
BOT_CHECK = "YouTubeが、この通信からの自動アクセスを一時的に止めています。しばらく待つか、Wi-Fiとモバイル通信を切り替えて再試行してください。"
_setup = threading.Lock()
_swap = threading.Lock()
_session = None  # An idle visitor that receives whole songs. A call takes it out while using it.
# The only client that currently serves whole songs without a login or a JavaScript challenge.
STREAM = {"player_client": ["visionos"], "skip": ["hls", "dash"]}
# A broadcast has no file yet. Its sound comes in short pieces from an HLS list.
LIVE_STREAM = {**STREAM, "skip": ["dash"]}
# A long recording also comes in such pieces, in usual and in low quality: bits per second with room to spare, and the codec.
PIECES = {"234": (160000, "mp4a.40.2"), "233": (64000, "mp4a.40.5")}
LIVE_ONLY = "EgJAAQ=="  # YouTube's own "Live" search filter.
# With a known visitor the links alone are enough: 17 KB instead of 350.
LINKS_ONLY = {"player_skip": ["webpage", "configs", "initial_data"]}
# The parts of a search result that song() reads, or that tell live videos apart.
_VIDEO = ("(itemSectionRenderer.contents.videoRenderer(videoId,title,lengthText,ownerText,longBylineText,shortBylineText,"
          "thumbnail,thumbnailOverlays,badges,upcomingEventData,navigationEndpoint.commandMetadata),continuationItemRenderer)")
SEARCH_FIELDS = ("responseContext.visitorData,contents.twoColumnSearchResultsRenderer.primaryContents.sectionListRenderer.contents"
                 + _VIDEO + ",onResponseReceivedCommands.appendContinuationItemsAction.continuationItems" + _VIDEO)


def client(options):
    """Create one downloader at a time: yt-dlp registers its plugins during the first one."""
    with _setup:
        from yt_dlp import YoutubeDL
        return YoutubeDL(options)


class Visitor:
    """A downloader, and the anonymous visitor that YouTube takes it for."""

    def __init__(self, options, ident=None):
        self.ydl = client(options)
        self.ident = ident
        self.links_only = False
        self.answers = {}
        try:
            extractor = self.ydl.get_info_extractor("Youtube")
            ask = extractor._extract_player_response
        except Exception:
            return  # Without this look inside yt-dlp every song reads the watch page, as before.

        def remember(name, video, *args, **values):
            answer = ask(name, video, *args, **values)
            if isinstance(answer, dict):
                self.ident = values.get("visitor_data") or self.ident
                self.answers[video] = answer
            return answer
        extractor._extract_player_response = remember

    def prepare(self, links_only, lists=False):
        self.links_only = bool(links_only and self.ident)
        self.answers = {}
        extra = {**LINKS_ONLY, "visitor_data": [self.ident]} if self.links_only else {}
        self.ydl.params["extractor_args"] = {"youtube": {**(LIVE_STREAM if lists else STREAM), **extra}}

    def close(self):
        self.ydl.close()


def webkit_selftest():
    from yt_dlp_plugins.webkit_jsi.lib.easy import WKJSE_Factory, WKJSE_Webview
    from yt_dlp_plugins.webkit_jsi.lib.logging import DefaultLoggerImpl
    from yt_dlp.extractor.youtube.jsc._builtin.ejs import EJSBaseJCP
    from types import SimpleNamespace
    import yt_dlp_ejs.yt.solver as solver
    messages = []
    with WKJSE_Factory(DefaultLoggerImpl()) as send, WKJSE_Webview(send) as webview:
        webview.on_script_log(messages.append)
        webview.execute_js("console.log(6 * 7)")
    if not any(message.get("argsArr") == [42] for message in messages):
        raise RuntimeError("Embedded WebKit did not return the expected JavaScript result")
    # Load the pinned challenge solver too. It must start in WebKit and reject this fake player itself.
    scripts = SimpleNamespace(_lib_script=SimpleNamespace(code=solver.lib()), _core_script=SimpleNamespace(code=solver.core()))
    problem = "the solver accepted a fake player"
    with WKJSE_Factory(DefaultLoggerImpl()) as send, WKJSE_Webview(send) as webview:
        try:
            webview.execute_js(EJSBaseJCP._construct_stdin(scripts, "var a=1;", False, []))
        except Exception as error:
            problem = "" if "unexpected structure" in repr(error) else repr(error)[:300]
    if problem:
        raise RuntimeError("Challenge solver did not load in WebKit: " + problem)


def video_id(value):
    value = value.strip()
    if VIDEO_ID.fullmatch(value):
        return value
    if "://" not in value:
        value = "https://" + value
    parsed = urllib.parse.urlparse(value)
    if parsed.scheme not in ("https", "http") or parsed.username or parsed.password:
        raise ValueError("YouTubeの曲のリンクを入力してください。")
    host = (parsed.hostname or "").lower()
    if host in ("youtu.be", "www.youtu.be"):
        candidate = parsed.path.strip("/").split("/")[0]
    elif host in ("youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com"):
        parts = parsed.path.strip("/").split("/")
        candidate = parts[1] if len(parts) > 1 and parts[0] in ("shorts", "live", "embed") else urllib.parse.parse_qs(parsed.query).get("v", [""])[0]
    else:
        raise ValueError("YouTubeの曲のリンクを入力してください。")
    if not VIDEO_ID.fullmatch(candidate):
        raise ValueError("曲単体のリンクを入力してください。プレイリストURLには対応していません。")
    return candidate


def song(info):
    ident = str(info.get("id", ""))
    if not VIDEO_ID.fullmatch(ident):
        raise ValueError("曲のIDを取得できませんでした。")
    thumbnails = info.get("thumbnails") or []
    thumbnail = info.get("thumbnail") or next((x["url"] for x in reversed(thumbnails) if x.get("url")), None)
    return {"id": ident, "title": info.get("track") or info.get("title") or "タイトル不明",
            "artist": info.get("artist") or info.get("uploader") or info.get("channel") or "アーティスト不明",
            "duration": info.get("duration") or 0, "thumbnail": thumbnail}


def channel(info):
    """Who made it. The listener can open and follow this from the player."""
    ident, title = str(info.get("channel_id") or ""), info.get("channel") or info.get("uploader")
    if not CHANNEL_ID.fullmatch(ident) or not title:
        return None
    return {"id": ident, "kind": "channel", "title": title, "subtitle": "", "thumbnail": avatar(info)}


def with_channel(info):
    found = channel(info)
    return {**song(info), "show": found} if found else song(info)


def avatar(info):
    """The round picture of a channel. Its wide banner is in the same list."""
    square = [t for t in info.get("thumbnails") or [] if t.get("width") and t.get("width") == t.get("height")
              and re.match(r"https://yt\d\.(?:googleusercontent|ggpht)\.com/", str(t.get("url")))]
    return max(square, key=lambda t: t["width"])["url"] if square else None


def read_japanese_ages(ydl):
    """yt-dlp understands "3 days ago" in English only. Without an age the two lists cannot be sorted into one."""
    extractor = ydl.get_info_extractor("YoutubeTab")
    read = extractor.extract_relative_time
    extractor.extract_relative_time = lambda text: read(AGE.sub(lambda m: f"{m[1]} {AGE_UNITS[m[2]]} ago", text))


def channel_feed(options, ident):
    """What a channel broadcasts now, and then its newest recordings."""
    if not CHANNEL_ID.fullmatch(ident):
        raise ValueError("フォロー先のリンクを確認してください。")
    options = {**options, "extract_flat": "in_playlist", "playlistend": 30,
               "extractor_args": {"youtubetab": {"approximate_date": [""]}, **JAPANESE}}
    source, live, recorded, problem = None, [], [], None
    for tab in ("streams", "videos"):  # Many channels have only one of them.
        try:
            with client(options) as ydl:
                read_japanese_ages(ydl)
                page = ydl.extract_info(f"https://www.youtube.com/channel/{ident}/{tab}", download=False)
        except Exception as error:
            problem = error
            continue
        source = source or channel({**page, "channel_id": ident})
        for entry in page.get("entries") or []:
            if not entry or entry.get("live_status") == "is_upcoming":
                continue
            try:
                value = song({**entry, "channel": entry.get("channel") or page.get("channel")})
            except ValueError:
                continue
            if on_air(entry):
                live.append({**value, "live": True, "duration": 0})
            elif value["duration"]:  # Without a length it is an announcement or not public.
                recorded.append((entry.get("timestamp") or 0, value))
    if source is None:
        raise problem or ValueError("チャンネルを読み込めませんでした。")
    recorded.sort(key=lambda pair: pair[0], reverse=True)
    found = {value["id"]: value for value in live + [value for _, value in recorded]}
    return {"ok": True, "follow": source, "songs": list(found.values())[:50]}


def on_air(info):
    """Search results only carry live_status; a looked-up video also has is_live."""
    return bool(info.get("is_live")) or info.get("live_status") == "is_live"


def original(fmt):
    """Dubbed tracks have a lower preference than the original language."""
    return -1 if fmt.get("language_preference") is None else fmt["language_preference"]


def select_audio(info):
    """Only directly playable AAC in MP4; don't download video or an Opus file as M4A."""
    if on_air(info) or info.get("live_status") == "is_upcoming":
        raise ValueError("配信中・公開前の曲は保存できません。")
    formats = [f for f in info.get("formats", [])
               if f.get("vcodec") == "none" and f.get("ext") == "m4a"
               and (f.get("acodec") or "").startswith("mp4a")
               and f.get("protocol") == "https" and f.get("url") and not f.get("has_drm")]
    if not formats:
        raise ValueError("iPhoneで保存できるAAC音声が見つかりません。取得元の制限や仕様変更の可能性があります。")
    # Dubbed tracks and DRC versions share the original's bitrate. Keep the original language and dynamics.
    selected = max(formats, key=lambda f: (original(f), "drc" not in str(f.get("format_id")).lower(), f.get("abr") or f.get("tbr") or 0))
    return playable(info, selected)


def listed_sound(info):
    """Sound without pictures that comes as a list of short pieces."""
    return [f for f in info.get("formats", []) if str(f.get("protocol")).startswith("m3u8")
            and f.get("vcodec") == "none" and f.get("acodec") != "none" and f.get("url") and not f.get("has_drm")]


def sound_pieces(info):
    """Both qualities of a long recording. One large file takes too long to open over a weak connection."""
    listed = [f for f in listed_sound(info) if trusted(f["url"])]
    best = max(map(original, listed), default=-1)
    found = {}
    for fmt in listed:
        if original(fmt) == best:
            found.setdefault(str(fmt.get("format_id")).split("-")[0], fmt["url"])
    return [{"url": found[kind], "bitrate": bitrate, "codecs": codecs}
            for kind, (bitrate, codecs) in PIECES.items() if kind in found]


def select_live(info):
    """The sound of a broadcast without its pictures: about 60 MB an hour."""
    formats = listed_sound(info)
    if not formats:
        raise ValueError("このライブ配信は、音声だけを取り出せませんでした。")
    # 234 is the usual sound quality and 233 the low one. The list itself does not name their bitrates.
    selected = max(formats, key=lambda f: (original(f), str(f.get("format_id")).split("-")[0] == "234"))
    return {**playable(info, selected), "live": on_air(info)}


def select_sound(info, live):
    """A broadcast that was live when it was found may have ended. Then its recording plays like any other video."""
    if live and (on_air(info) or info.get("live_status") == "post_live"):
        return select_live(info)
    return select_audio(info)


def trusted(url):
    parsed = urllib.parse.urlparse(url)
    return parsed.scheme == "https" and (parsed.hostname or "").endswith(".googlevideo.com")


def playable(info, selected):
    url = selected["url"]
    if not trusted(url):
        raise ValueError("安全な音声の保存先を確認できませんでした。")
    headers = dict(info.get("http_headers") or {})
    headers.update(selected.get("http_headers") or {})
    # No account cookies are collected or forwarded by this app.
    headers = {k: str(v) for k, v in headers.items() if k.lower() in ("user-agent", "referer", "origin", "accept", "accept-language")}
    return {"song": with_channel(info), "url": url, "headers": headers,
            "audio_format_id": selected.get("format_id"),
            "bytes": selected.get("filesize") or 0, "bitrate": selected.get("abr") or 0}


def preview_window(info):
    """Use explicitly named chorus chapters; otherwise say honestly that it is a middle excerpt."""
    def number(value):
        try:
            value = float(value)
            return value if math.isfinite(value) and value >= 0 else None
        except (TypeError, ValueError):
            return None
    duration = number(info.get("duration")) or 0
    start = max(0, min(duration * 0.4, duration - 15)) if duration > 15 else 0
    kind = "middle" if start > 0 else "beginning"
    end = min(duration, start + 15) if duration else 15
    for chapter in info.get("chapters") or []:
        if not isinstance(chapter, dict):
            continue
        title = str(chapter.get("title") or "")
        if not re.search(r"\b(?:chorus|refrain)\b|サビ", title, re.I) or re.search(r"pre[- ]?chorus|サビ前", title, re.I):
            continue
        value = number(chapter.get("start_time"))
        if value is None or (duration and value >= duration):
            continue
        start = value
        end = min(start + 15, duration) if duration else start + 15
        chapter_end = number(chapter.get("end_time"))
        if chapter_end is not None and chapter_end > start:
            end = min(end, chapter_end)
        kind = "chorus"
        break
    return {"preview_start": start, "preview_end": end, "preview_kind": kind}


def resolve_playback(ydl, ident, allow_official_audio, describe=lambda info: {}, live=False, pieces=False):
    url = "https://www.youtube.com/watch?v="
    def audio(info):
        found = {**select_sound(info, live), **describe(info)}
        return {**found, "pieces": sound_pieces(info)} if pieces else found
    if not allow_official_audio:
        return audio(ydl.extract_info(url + ident, download=False))
    from yt_dlp.utils import DownloadError
    try:
        return audio(ydl.extract_info(url + ident, download=False))
    except DownloadError as error:
        # Generic sign-in, region restrictions and network errors do not establish
        # that this is the age gate. Match only an explicit age requirement.
        if not re.search(r"confirm your age|age[- ]restricted|age verification", str(error), re.I):
            raise

    try:
        from music_catalog import find_official_audio
        alternate = find_official_audio(ident)
        if alternate:
            info = ydl.extract_info(url + alternate, download=False)
            if info.get("id") == alternate and (info.get("age_limit") or 0) == 0:
                return {**audio(info), "audio_source_id": alternate}
    except Exception:
        # Treat catalog failures and unavailable alternatives as an unresolved age gate.
        pass
    raise ValueError("この動画はYouTubeで年齢確認が必要です。再生できる同じ曲の公式音源が見つかりませんでした。")


def reaches_the_end(ydl, audio):
    """YouTube can serve the first megabyte and refuse the rest. Ask for the last two bytes before playing."""
    size = audio["bytes"]
    if size < 2:
        return True
    from yt_dlp.networking import Request
    from yt_dlp.networking.exceptions import HTTPError
    try:
        ydl.urlopen(Request(audio["url"], headers={**audio["headers"], "Range": f"bytes={size - 2}-{size - 1}"},
                            extensions={"timeout": 6})).close()
    except HTTPError as error:
        return error.status != 403
    except Exception:
        pass  # A slow connection says nothing about the URL.
    return True


def swap_session(visitor=None):
    """Swift abandons a call that stops answering, so two calls can overlap. They must never share a visitor."""
    global _session
    with _swap:
        previous, _session = _session, visitor
    return previous


def close(visitor):
    if visitor is not None:
        try:
            visitor.close()
        except Exception:
            pass


def resolve(options, ident, links_only, allow_official_audio, describe, live=False, pieces=False):
    """Return the audio and what the player said about it.

    Measured in December 2026: about 27% of visitors were refused after the first megabyte.
    The choice belongs to the visitor and does not change, so keep a visitor that receives whole
    songs and replace one that does not. This also makes fewer requests than a new visitor per song.

    links_only skips the watch page. Playing needs nothing from it. A song that is being saved takes
    its title from there, and a preview its chapters.
    """
    started = time.monotonic()
    for attempt in range(5):
        visitor = swap_session() or Visitor(options, None if attempt else visitors.get("stream"))
        visitor.prepare(links_only, live or pieces)
        good = False
        try:
            audio = resolve_playback(visitor.ydl, ident, allow_official_audio, describe, live, pieces)
            good = reaches_the_end(visitor.ydl, audio)
            if good:
                return audio, visitor.answers.get(audio.get("audio_source_id", ident))
            visitors.put("stream", None)
        except ValueError:
            good = not visitor.links_only  # About the song, not the visitor.
            if good:
                raise
        except Exception:
            # After a long wait the connection is the problem. Do not ask for even more.
            if not visitor.links_only or time.monotonic() - started > 8:
                raise
        finally:
            if good:
                visitors.put("stream", visitor.ident)  # Also replaces one that no longer works.
            links_only = False  # Something was missing, so read everything from now on.
            close(swap_session(visitor) if good else visitor)
    return audio, None


def find_songs(options, query, watch=None):
    """Ask only for what the list shows: 21 KB instead of 640. Ask for everything if that finds nothing."""
    def ask(extra, prepare=lambda ydl: None):
        with client({**options, **extra}) as ydl:
            prepare(ydl)
            data = ydl.extract_info("https://www.youtube.com/watch?v=" + watch if watch else query, download=False)
        return list(data.get("entries", [])) if data.get("_type") in ("playlist", "multi_video") else [data]

    def trim(ydl):
        extractor = ydl.get_info_extractor("YoutubeSearchURL" if "://" in query else "YoutubeSearch")
        download = extractor._download_json

        def only_fields(url, *args, **values):
            if url.endswith("/youtubei/v1/search"):
                values["query"] = {**(values.get("query") or {}), "$fields": SEARCH_FIELDS}
            return download(url, *args, **values)
        extractor._download_json = only_fields

    if not watch:
        started = time.monotonic()
        try:
            entries = ask({"extractor_args": {**options.get("extractor_args", {}), "youtubetab": {"skip": ["webpage"]}}}, trim)
            if entries:
                return entries
        except Exception:
            if time.monotonic() - started > 8:
                raise
    return ask({})


def dispatch(request_json):
    try:
        request = json.loads(request_json)
        if request.get("op") in ("home", "catalog_search", "collection", "suggestions", "lyrics", "follow_search", "follow_cover", "cover") or request.get("op") == "follow_feed" and request.get("kind") != "channel":
            import music_catalog
            return json.dumps(music_catalog.dispatch(request), ensure_ascii=False)
        import certifi
        options = {"quiet": True, "no_warnings": True, "skip_download": True,
                   "cachedir": False, "noplaylist": True, "socket_timeout": 12,
                   "retries": 1, "extractor_retries": 1, "nocheckcertificate": False,
                   "ca_certs": certifi.where()}
        op = request.get("op")
        if op == "follow_feed":
            return json.dumps(channel_feed(options, str(request.get("id", ""))), ensure_ascii=False)
        if op == "selftest":
            # Runs in the iOS simulator test host without accessing the network.
            # These imports exercise the packaged native extension loader as well.
            import ssl
            import ctypes
            from ytmusicapi import YTMusic
            YTMusic(language="ja", location="JP")  # Constructor must work offline inside iOS.
            with client(options):
                pass
            import sys
            # Let yt-dlp load providers once; a premature direct import double-registers them.
            provider = sys.modules.get("yt_dlp_plugins.extractor.ytjsc")
            if provider is None or not hasattr(provider, "AppleWebKitJCP"):
                raise RuntimeError("The on-device JavaScript provider was not loaded")
            webkit_selftest()
            return json.dumps({"ok": True, "songs": []})
        if op == "search":
            query = str(request.get("query", "")).strip()[:200]
            if not query:
                return json.dumps({"ok": True, "songs": [], "has_more": False, "next_offset": 0})
            offset = int(request.get("offset", 0))
            if not 0 <= offset < 1000:
                raise ValueError("検索条件を変えて、さらに曲を探してください。")
            page_size = min(20, 1000 - offset)
            ident = None
            if "://" in query or query.startswith(("youtube.com/", "www.youtube.com/", "music.youtube.com/", "m.youtube.com/", "youtu.be/")):
                try:
                    ident = video_id(query)
                except ValueError:
                    raise ValueError("YouTubeの曲単体のリンクを確認してください。")
            options["extract_flat"] = "in_playlist"
            if not ident:
                # One look-ahead item determines whether another page exists. yt-dlp
                # consumes YouTube continuations, not an artificial first-20 limit.
                options["playliststart"] = offset + 1
                options["playlistend"] = offset + page_size + 1
            scope = request.get("scope")  # Nothing for music, "talk" for any video, "live" for broadcasts on air.
            if scope:
                options["extractor_args"] = JAPANESE
            if scope == "live":
                asked = "https://www.youtube.com/results?" + urllib.parse.urlencode({"search_query": query, "sp": LIVE_ONLY})
            else:
                asked = f"ytsearch{offset + page_size + 1}:" + query + ("" if scope == "talk" else " 音楽")
            entries = find_songs(options, asked, ident)
            has_more = not ident and len(entries) > page_size and offset + page_size < 1000
            consumed = min(len(entries), page_size)
            songs = []
            seen = set()
            for entry in entries[:page_size]:
                if not entry or entry.get("live_status") == "is_upcoming":
                    continue
                live = on_air(entry)
                if live and not scope:
                    if ident:
                        raise ValueError("これはライブ配信です。「ラジオ」タブの検索欄に貼り付けると聴けます。")
                    continue
                if scope == "live" and not live and not ident:
                    continue
                try:
                    value = with_channel(entry) if scope else song(entry)
                    if live:
                        value.update(live=True, duration=0)
                    if value["id"] not in seen:
                        songs.append(value)
                        seen.add(value["id"])
                except ValueError:
                    continue
            return json.dumps({"ok": True, "songs": songs, "has_more": has_more,
                               "next_offset": offset + consumed}, ensure_ascii=False)
        if op in ("resolve", "preview"):
            ident = video_id(str(request.get("id", "")))
            audio, answer = resolve(options, ident, op == "resolve" and request.get("links_only") == "1",
                                    request.get("allow_official_audio") == "1",
                                    preview_window if op == "preview" else lambda info: {},
                                    op == "resolve" and request.get("live") == "1",
                                    op == "resolve" and request.get("pieces") == "1")
            result = {"ok": True, **audio}
            if result.get("live"):
                return json.dumps(result, ensure_ascii=False)  # Length and loudness are not known before the end.
            import music_catalog
            source = result.get("audio_source_id", ident)
            result.update(music_catalog.playback_metadata(source, result.get("audio_format_id"), answer))
            return json.dumps(result, ensure_ascii=False)
        raise ValueError("未対応の操作です。")
    except Exception as exc:
        # Do not expose expiring media URLs, tokens or a Python traceback to the UI.
        if isinstance(locals().get("request"), dict) and request.get("op") == "selftest":
            message = type(exc).__name__ + ": " + str(exc)
        else:
            message = str(exc) if isinstance(exc, ValueError) else BOT_CHECK if "not a bot" in str(exc) else "取得元から曲を読み込めませんでした。通信を確認して再試行してください。取得制限や仕様変更が原因の場合もあります。"
        return json.dumps({"ok": False, "error": message}, ensure_ascii=False)
