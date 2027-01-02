"""Public YouTube Music metadata. No Google login, cookies from users, or paid API."""
from collections import OrderedDict
import re
import time
import unicodedata
import urllib.parse

import visitors


_playback_metadata_cache = OrderedDict()
_TABS = "contents.singleColumnMusicWatchNextResultsRenderer.tabbedRenderer.watchNextTabbedResultsRenderer.tabs.tabRenderer"
_ROW = "playlistPanelVideoRenderer.videoId"
WATCH_FIELDS = (f"{_TABS}(unselectable,endpoint.browseEndpoint.browseId,content.musicQueueRenderer.content.playlistPanelRenderer"
                f".contents({_ROW},playlistPanelVideoWrapperRenderer.primaryRenderer.{_ROW}))")


def connect(session, timeout, language="en", location=""):
    """Open YouTube Music as the visitor it already knows, and without indentation in its answers."""
    from ytmusicapi import YTMusic
    import certifi
    from functools import partial
    session.trust_env = False
    session.verify = certifi.where()
    session.request = partial(session.request, timeout=timeout)
    api = YTMusic(requests_session=session, language=language, location=location)
    api.params += "&prettyPrint=false"
    known = visitors.get("music")
    if known:
        from ytmusicapi.helpers import initialize_headers
        headers = initialize_headers()
        headers["X-Goog-Visitor-Id"] = known
        api.__dict__["base_headers"] = headers  # A cached property that otherwise downloads the front page.
    return api


def remember_visitor(api):
    headers = api.__dict__.get("base_headers") or {}
    if headers.get("X-Goog-Visitor-Id"):
        visitors.put("music", headers["X-Goog-Visitor-Id"])


def trimmed(api, fields, ask):
    """Ask for part of an answer, and for all of it if YouTube does not agree."""
    started, before = time.monotonic(), api.params
    try:
        api.params = before + "&$fields=" + fields
        return ask()
    except Exception:
        if time.monotonic() - started > 4:
            raise  # The connection is the problem. Do not ask for even more.
    finally:
        api.params = before
    return ask()


def known_metadata(answer, format_id):
    """The player already names the exact length and loudness of the audio it hands out."""
    import math
    try:
        # YouTube Music counts from -7 LKFS. Keep its scale, which the app has always used.
        loudness = float(answer["playerConfig"]["audioConfig"]["trackAbsoluteLoudnessLkfs"]) + 7
    except (KeyError, TypeError, ValueError):
        return None
    duration = audio_duration(answer, format_id)
    if duration is None or not math.isfinite(loudness) or not -60 <= loudness <= 60:
        return None
    return {"loudness_db": loudness, "audio_duration": duration}


def playback_metadata(ident, format_id=None, answer=None):
    """Reuse timing and loudness, never the signed stream URLs."""
    if known := known_metadata(answer, format_id):
        return known
    key = (ident, format_id)
    cached = _playback_metadata_cache.pop(key, None)
    if cached and cached[0] > time.monotonic():
        _playback_metadata_cache[key] = cached
        return cached[1].copy()
    try:
        import requests
        with requests.Session() as session:
            api = connect(session, 3)
            data = api.get_song(ident)
            remember_visitor(api)
            result = {"loudness_db": loudness_value(data), "audio_duration": audio_duration(data, format_id)}
            if any(value is not None for value in result.values()):
                _playback_metadata_cache[key] = (time.monotonic() + 3600, result)
                if len(_playback_metadata_cache) > 128:
                    _playback_metadata_cache.popitem(last=False)
            return result.copy()
    except Exception:
        return {}


def audio_duration(data, format_id):
    """AAC format duration in milliseconds; never use the rounded video length."""
    import math
    if not format_id:
        return None
    ident = str(format_id).split("-")[0]
    try:
        for value in data.get("streamingData", {}).get("adaptiveFormats", []):
            if not isinstance(value, dict) or str(value.get("itag")) != ident or not str(value.get("mimeType", "")).startswith("audio/mp4"):
                continue
            raw = value.get("approxDurationMs")
            if isinstance(raw, bool):
                continue
            seconds = float(raw) / 1000
            if math.isfinite(seconds) and 0 < seconds <= 86400:
                return seconds
    except (TypeError, ValueError, AttributeError, OverflowError):
        pass
    return None


def loudness_value(data):
    import math
    try:
        values = [data.get("playerConfig", {}).get("audioConfig", {}).get("loudnessDb")]
        values += [f.get("loudnessDb") for f in data.get("streamingData", {}).get("adaptiveFormats", [])
                   if isinstance(f, dict) and str(f.get("mimeType", "")).startswith("audio/mp4")]
        for value in values:
            if value is None or isinstance(value, bool):
                continue
            try:
                value = float(value)
            except (TypeError, ValueError, OverflowError):
                continue
            if math.isfinite(value) and -60 <= value <= 60:
                return value
    except (AttributeError, TypeError):
        pass
    return None


def thumbnail(value):
    return next((t["url"] for t in reversed(value.get("thumbnails") or [])
                 if str(t.get("url", "")).startswith("https://")), None)


def names(value):
    if isinstance(value, str):
        return value
    if isinstance(value, dict):
        value = [value]
    return " / ".join(v["name"] for v in (value or []) if isinstance(v, dict) and v.get("name"))


def item(value):
    browse = value.get("browseId", "") or ""
    ident = browse if browse.startswith("MPRE") else value.get("playlistId") or browse
    if ident.startswith("VL"):
        ident = ident[2:]
    kind = "album" if ident.startswith("MPRE") else "playlist"
    if not re.fullmatch(r"[A-Za-z0-9_-]{5,200}", ident) or (kind == "playlist" and not ident.startswith(("PL", "OLAK", "RD"))):
        return None
    return {"id": ident, "kind": kind, "title": value.get("title") or "タイトル不明",
            "subtitle": names(value.get("artists") or value.get("author")) or ("アルバム" if kind == "album" else "プレイリスト"),
            "thumbnail": thumbnail(value)}


def chart_section(api):
    """Official YouTube Music charts (Japan and global) as playlist shelf items. Best effort."""
    values, seen = [], set()
    wanted = (("JP", ("人気のミュージック ビデオ トップ 100", "デイリー トップ")), ("ZZ", ("世界で人気", "デイリー トップ")))
    for country, keywords in wanted:
        try:
            rows = api.get_charts(country).get("videos") or []
        except Exception:
            continue
        rows = sorted(rows, key=lambda r: next((i for i, k in enumerate(keywords) if k in (r.get("title") or "")), 99))
        for raw in rows:
            if not any(k in (raw.get("title") or "") for k in keywords):
                continue
            entry = item({"playlistId": raw.get("playlistId"), "title": raw.get("title"), "author": "YouTube Music",
                          "thumbnails": raw.get("thumbnails")})
            if entry and entry["id"] not in seen:
                values.append(entry); seen.add(entry["id"])
    return {"id": "charts", "title": "ランキング", "items": values} if values else None


def collection_ref(value):
    if not isinstance(value, str):
        raise ValueError("プレイリストのリンクを確認してください。")
    if "://" in value or "/" in value:
        parsed = urllib.parse.urlparse(value if "://" in value else "https://" + value)
        if parsed.scheme != "https" or parsed.username or parsed.password or parsed.hostname not in ("music.youtube.com", "www.youtube.com", "youtube.com", "m.youtube.com"):
            raise ValueError("YouTubeの公開プレイリスト・アルバムのリンクを入力してください。")
        value = parsed.path.removeprefix("/browse/") if parsed.path.startswith("/browse/") else urllib.parse.parse_qs(parsed.query).get("list", [""])[0]
    if value.startswith("VL"):
        value = value[2:]
    if not re.fullmatch(r"(?:MPRE|PL|OLAK|RD)[A-Za-z0-9_-]{1,196}", value):
        raise ValueError("公開プレイリスト・アルバムのリンクを確認してください。")
    return value


def normalized_title(value):
    return " ".join(unicodedata.normalize("NFKC", value or "").casefold().split())


def artist_ids(track):
    artists = track.get("artists") or []
    return {artist["id"] for artist in artists} if artists and all(artist.get("id") for artist in artists) else set()


def official_audio_candidate(api, ident):
    tracks = api.get_watch_playlist(videoId=ident, limit=1).get("tracks") or []
    if not tracks or tracks[0].get("videoId") != ident:
        return None
    original = tracks[0]
    if original.get("videoType") not in ("MUSIC_VIDEO_TYPE_OMV", "MUSIC_VIDEO_TYPE_ATV"):
        return None
    counterpart = original.get("counterpart") or {}
    counterpart_id = counterpart.get("videoId") or ""
    # A Song/Video pair from the catalog identifies the official audio directly.
    if counterpart_id != ident and re.fullmatch(r"[A-Za-z0-9_-]{11}", counterpart_id) and counterpart.get("videoType") == "MUSIC_VIDEO_TYPE_ATV":
        return counterpart_id

    title = normalized_title(original.get("title"))
    artists = artist_ids(original)
    length = (original.get("length") or "").split(":")
    if not title or not artists or not 2 <= len(length) <= 3 or not all(part.isascii() and part.isdigit() for part in length):
        return None
    duration = sum(int(part) * 60 ** index for index, part in enumerate(reversed(length)))
    if duration <= 0:
        return None
    query = original["title"] + " " + names(original["artists"])
    matches = {}
    for candidate in api.search(query, filter="songs", limit=10)[:10]:
        source = candidate.get("videoId") or ""
        seconds = candidate.get("duration_seconds")
        if (source != ident and re.fullmatch(r"[A-Za-z0-9_-]{11}", source)
                and candidate.get("videoType") == "MUSIC_VIDEO_TYPE_ATV"
                and (candidate.get("album") or {}).get("id")
                and normalized_title(candidate.get("title")) == title and artist_ids(candidate) == artists
                and type(seconds) is int and seconds > 0
                and abs(seconds - duration) <= min(30, max(5, duration * 0.1))):
            matches[source] = seconds
    # A single and album version can have different IDs. If their running times
    # differ materially, avoid choosing a recording based on search rank.
    if matches and max(matches.values()) - min(matches.values()) <= 3:
        return next(iter(matches))
    return None


def find_official_audio(ident):
    import requests
    with requests.Session() as session:
        return official_audio_candidate(connect(session, 5, location="JP"), ident)


def lyrics_page(api, ident):
    """The song that YouTube would play for this ID, and the page with its lyrics. Under 1 KB instead of 120."""
    def ask():
        answer = api._send_request("next", {"videoId": ident})
        tabs = [tab["tabRenderer"] for tab in
                answer["contents"]["singleColumnMusicWatchNextResultsRenderer"]["tabbedRenderer"]["watchNextTabbedResultsRenderer"]["tabs"]]
        row = tabs[0]["content"]["musicQueueRenderer"]["content"]["playlistPanelRenderer"]["contents"][0]
        row = row["playlistPanelVideoWrapperRenderer"]["primaryRenderer"] if "playlistPanelVideoWrapperRenderer" in row else row
        pages = [tab.get("endpoint", {}).get("browseEndpoint", {}).get("browseId", "") for tab in tabs if "unselectable" not in tab]
        return row["playlistPanelVideoRenderer"]["videoId"], next((page for page in pages if page.startswith("MPLY")), None)
    started = time.monotonic()
    try:
        return trimmed(api, WATCH_FIELDS, ask)
    except Exception:
        if time.monotonic() - started > 4:
            raise
    watch = api.get_watch_playlist(videoId=ident, limit=1)
    return ((watch.get("tracks") or [{}])[0].get("videoId"), watch.get("lyrics"))


def song_lyrics(api, ident):
    if not isinstance(ident, str) or not re.fullmatch(r"[A-Za-z0-9_-]{11}", ident):
        raise ValueError("YouTubeの曲を選んでください。")
    played, key = lyrics_page(api, ident)
    # The endpoint can substitute a different recording. Its timing is not interchangeable.
    if played != ident or not key:
        return None
    # Everything but the contents is theming: 4 KB instead of 144.
    result = trimmed(api, "contents", lambda: api.get_lyrics(key, timestamps=True))
    if not result:
        return None
    raw = result.get("lyrics")
    source = result.get("source")
    if not result.get("hasTimestamps"):
        return {"text": raw.strip(), "source": source} if isinstance(raw, str) and raw.strip() else None

    lines = []
    for line in raw[:1000]:
        if 0 <= line.start_time < line.end_time <= 86_400_000 and line.text.strip():
            lines.append({"text": line.text, "start": line.start_time / 1000, "end": line.end_time / 1000})
    if not lines:
        return None
    return {"lines": sorted(lines, key=lambda line: line["start"]), "source": source}


def follow_item(value, kind):
    ident = value.get("browseId") or value.get("id") or ""
    pattern = {"podcast": r"MPSP[A-Za-z0-9_-]{5,196}", "publisher": r"UC[A-Za-z0-9_-]{22}",
               "artist": r"UC[A-Za-z0-9_-]{22}"}[kind]
    title = value.get("title") or value.get("name") or value.get("artist")
    if not re.fullmatch(pattern, ident) or not isinstance(title, str) or not title:
        return None
    return {"id": ident, "kind": kind, "title": title, "subtitle": names(value.get("author")),
            "thumbnail": thumbnail(value)}


def channel_icon(api, ident):
    """The round picture of a channel. ytmusicapi reads only its wide banner."""
    page = trimmed(api, "header(musicVisualHeaderRenderer.foregroundThumbnail,musicImmersiveHeaderRenderer.title)",
                   lambda: api._send_request("browse", {"browseId": ident}))
    header = (page.get("header") or {}).get("musicVisualHeaderRenderer") or {}
    return thumbnail(((header.get("foregroundThumbnail") or {}).get("musicThumbnailRenderer") or {}).get("thumbnail") or {})


def episodes(rows, publisher, art):
    seen = set()
    result = []
    for row in rows:
        ident = row.get("videoId") or ""
        if not re.fullmatch(r"[A-Za-z0-9_-]{11}", ident) or ident in seen or row.get("isAvailable") is False:
            continue
        seen.add(ident)
        length = row.get("duration") or ""
        seconds = 0
        for unit, factor in (("hr|時間", 3600), ("min|分", 60), ("sec|秒", 1)):
            if match := re.search(rf"(\d+)\s*(?:{unit})", length):
                seconds += int(match[1]) * factor
        if re.fullmatch(r"\d+(?::\d{2}){1,2}", length):
            seconds = sum(int(part) * 60 ** i for i, part in enumerate(reversed(length.split(":"))))
        result.append({"id": ident, "title": row.get("title") or "タイトル不明", "artist": names(row.get("artists")) or publisher,
                       "duration": row.get("duration_seconds") or seconds, "thumbnail": thumbnail(row) or art})
    return result


def follow_feed(api, kind, ident):
    if not follow_item({"id": ident, "name": "source"}, kind):
        raise ValueError("フォロー先のリンクを確認してください。")
    if kind == "artist":
        data = api.get_artist(ident)
        source = follow_item({**data, "id": ident}, kind)
        releases = {}
        for key in ("singles", "albums"):
            for raw in (data.get(key) or {}).get("results", [])[:12]:
                if entry := item(raw):
                    releases[entry["id"]] = entry
        popular = (data.get("songs") or {}).get("results") or []
        tracks = episodes(popular[:30], data.get("name") or "", thumbnail(data))
        return {"ok": True, "follow": source, "items": list(releases.values()), "songs": tracks}
    if kind == "publisher":
        data = api.get_channel(ident)
        source = {**follow_item({**data, "id": ident}, kind), "thumbnail": channel_icon(api, ident)}
        shows = [entry for raw in (data.get("podcasts") or {}).get("results", []) if (entry := follow_item(raw, "podcast"))]
        rows = (data.get("episodes") or {}).get("results", [])
        publisher = data["title"]
        parent = None
    else:
        data = api.get_podcast(ident, limit=50)
        source = follow_item({**data, "id": ident}, kind)
        author = data.get("author") or {}
        publisher = names(author.get("name"))
        parent = follow_item(author, "publisher")
        rows = data.get("episodes", [])
        shows = []
    return {"ok": True, "follow": source, "publisher": parent, "follows": shows,
            "songs": episodes(rows[:50], publisher, source["thumbnail"])}


def dispatch(request):
    import requests
    with requests.Session() as session:
        op = request["op"]
        # The pinned parser currently misses filtered search shelves in Japanese.
        # Keep home headings Japanese; English metadata parsing preserves song titles.
        # The titles of talks are translated unless they are asked for in Japanese.
        japanese = op == "home" or op == "follow_feed" and request.get("kind") in ("podcast", "publisher")
        api = connect(session, 5 if op == "lyrics" else 20, language="ja" if japanese else "en", location="JP")
        try:
            return respond(api, session, request)
        except (OSError, ValueError):
            raise  # The connection or the request, not the visitor.
        except Exception:
            api.__dict__.pop("base_headers", None)
            visitors.put("music", None)
            raise
        finally:
            remember_visitor(api)


def respond(api, session, request):
    from functools import partial
    op = request["op"]
    if op == "follow_search":
        kind = request.get("kind")
        if kind not in ("podcast", "artist"):
            raise ValueError("検索の種類を選んでください。")
        query = str(request.get("query", "")).strip()[:160]
        rows = api.search(query, filter=kind + "s", limit=15) if query else []
        found = {entry["id"]: entry for raw in rows[:15] if (entry := follow_item(raw, kind))}
        return {"ok": True, "follows": list(found.values())}
    if op == "follow_feed":
        kind = request.get("kind")
        if kind not in ("podcast", "publisher", "artist"):
            raise ValueError("フォロー先を確認してください。")
        return follow_feed(api, kind, request.get("id", ""))
    if op == "follow_cover":
        ident, kind = request.get("id", ""), request.get("kind")
        if kind not in ("podcast", "publisher", "channel"):
            raise ValueError("フォロー先を確認してください。")
        if not follow_item({"id": ident, "name": "source"}, "podcast" if kind == "podcast" else "publisher"):
            raise ValueError("番組IDを確認してください。")
        return {"ok": True, "cover": thumbnail(api.get_podcast(ident, limit=1)) if kind == "podcast" else channel_icon(api, ident)}
    if op == "cover":
        ident = collection_ref(request.get("id", ""))
        data = api.get_album(ident) if ident.startswith("MPRE") else api.get_playlist(ident, limit=1)
        return {"ok": True, "cover": thumbnail(data)}
    if op == "lyrics":
        return {"ok": True, "lyrics": song_lyrics(api, request.get("id"))}
    if op == "suggestions":
        query = str(request.get("query", "")).strip()[:100]
        return {"ok": True, "suggestions": api.get_search_suggestions(query)[:8] if query and "://" not in query else []}
    if op == "home":
        sections = []
        seen = set()
        request_page = session.request
        session.request = partial(request_page, timeout=8)  # Charts are extra; do not hold up the rest of Home.
        chart = chart_section(api)
        session.request = request_page
        if chart:
            sections.append(chart); seen.update(e["id"] for e in chart["items"])
        for index, row in enumerate(api.get_home(limit=6)):
            values = []
            for raw in row.get("contents", []):
                entry = item(raw)
                if entry and entry["id"] not in seen:
                    values.append(entry); seen.add(entry["id"])
            if values:
                sections.append({"id": str(index), "title": row.get("title") or "見つける", "items": values[:20]})
        return {"ok": True, "sections": sections}
    if op == "catalog_search":
        kind = request.get("kind")
        if kind not in ("albums", "playlists"):
            raise ValueError("アルバムかプレイリストを選んでください。")
        offset = int(request.get("offset", 0))
        if not 0 <= offset < 200:
            raise ValueError("検索条件を変えて探してください。")
        values = [v for raw in api.search(str(request.get("query", ""))[:200], filter=kind, limit=offset + 21) if (v := item(raw))]
        return {"ok": True, "items": values[offset:offset + 20], "has_more": len(values) > offset + 20 and offset + 20 < 200, "next_offset": offset + 20}
    if op == "collection":
        ident = collection_ref(request.get("id", ""))
        album = ident.startswith("MPRE")
        data = api.get_album(ident) if album else api.get_playlist(ident, limit=1001)
        tracks = data.get("tracks") or []
        if len(tracks) > 1000 or int(data.get("trackCount") or len(tracks)) > 1000:
            raise ValueError("1000曲を超えるリストです。小さいプレイリストに分けてください。")
        songs, seen = [], set()
        for track in tracks:
            video = track.get("videoId", "") or ""
            if not re.fullmatch(r"[A-Za-z0-9_-]{11}", video) or track.get("isAvailable") is False or video in seen:
                continue
            seen.add(video)
            songs.append({"id": video, "title": track.get("title") or "タイトル不明",
                          "artist": names(track.get("artists") or data.get("artists")) or "アーティスト不明",
                          "duration": track.get("duration_seconds") or 0, "thumbnail": thumbnail(track) or thumbnail(data)})
        return {"ok": True, "collection": {"id": ident, "kind": "album" if album else "playlist",
                "title": data.get("title") or "プレイリスト", "subtitle": names(data.get("artists") or data.get("author")),
                "thumbnail": thumbnail(data)}, "songs": songs, "unavailable": max(0, len(tracks) - len(songs))}
    raise ValueError("未対応の操作です。")
