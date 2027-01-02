"""Listen to every station in Sources/stations.json for three seconds and fetch its picture.

Run before a release: python scripts/check_stations.py <ffmpeg>
Stations move and close. Replace or remove what fails here twice on different days.
"""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re
import subprocess
import sys
import urllib.parse
import urllib.request

# What the iPhone calls itself. Some servers answer browsers only.
APP = "UTubeMusic/0 CFNetwork/3826.500.131 Darwin/25.0.0"
PLAYER = "AppleCoreMedia/1.0.0.22F76 (iPhone; U; CPU OS 18_5 like Mac OS X; ja_jp)"
GROUPS = json.loads((Path(__file__).resolve().parents[1] / "Sources/stations.json").read_text(encoding="utf-8"))


class SecureOnly(urllib.request.HTTPRedirectHandler):
    """The iPhone also refuses to be sent on to an address without encryption."""
    def redirect_request(self, request, file, code, message, headers, address):
        if not address.startswith("https://"):
            raise ValueError("sent on to " + address)
        return super().redirect_request(request, file, code, message, headers, address)


def read(address, agent, size):
    request = urllib.request.Request(address, headers={"User-Agent": agent})
    with urllib.request.build_opener(SecureOnly).open(request, timeout=12) as answer:
        return answer.read(size), answer.headers.get("Content-Type", ""), answer.geturl()


def check_way(address, depth=0):
    """Follow a list (HLS or M3U) to the sound itself."""
    body, kind, final = read(address, PLAYER, 20_000)
    if body.startswith(b"#EXTM3U") and depth < 3:
        lines = [line.strip() for line in body.decode("utf-8", "replace").splitlines()]
        following = next((line for line in lines if line and not line.startswith("#")), None)
        if following:
            check_way(urllib.parse.urljoin(final, following), depth + 1)
    if not final.startswith("https://") or not address.startswith("https://"):
        raise ValueError("not encrypted: " + address)


def check(station):
    problems = []
    if not re.fullmatch(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}", station["id"]):
        problems.append("id")
    if not all(station[key].startswith("https://") for key in ("stream", "thumbnail")):
        problems.append("The iPhone opens only https addresses")
    command = [sys.argv[1], "-hide_banner", "-nostdin", "-user_agent", PLAYER, "-rw_timeout", "9000000", "-i", station["stream"],
               "-t", "3", "-af", "volumedetect", "-f", "null", "-"]
    try:
        said = subprocess.run(command, capture_output=True, timeout=25).stderr.decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        said = ""
    volume = re.search(r"mean_volume: (-?[\d.]+) dB", said)
    codec = re.search(r"Audio: (\w+)", said)
    if not volume or float(volume[1]) < -60:
        problems.append("no sound")
    elif codec[1] not in ("aac", "mp3"):
        problems.append("The iPhone cannot play " + codec[1])
    try:
        check_way(station["stream"])
    except Exception as error:
        problems.append(f"way: {error}")
    try:
        body, kind, _ = read(station["thumbnail"], APP, 4_000_000)
        if not kind.startswith("image/") or len(body) < 400:
            problems.append(f"no picture: {kind} {len(body)}")
    except Exception as error:
        problems.append(f"picture: {error}")
    return station["title"], volume and volume[1], problems


if __name__ == "__main__":
    stations = [station for group in GROUPS for station in group["stations"]]
    assert len({station["id"] for station in stations}) == len(stations), "A station is listed twice"
    with ThreadPoolExecutor(16) as pool:
        results = list(pool.map(check, stations))
    for title, volume, problems in results:
        print("NG" if problems else "ok", title, volume, *problems)
    raise SystemExit(1 if any(problems for *_, problems in results) else 0)
