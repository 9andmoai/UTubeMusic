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
import urllib.request

GROUPS = json.loads((Path(__file__).resolve().parents[1] / "Sources/stations.json").read_text(encoding="utf-8"))


def check(station):
    problems = []
    if not re.fullmatch(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}", station["id"]):
        problems.append("id")
    if not all(station[key].startswith("https://") for key in ("stream", "thumbnail")):
        problems.append("The iPhone opens only https addresses")
    command = [sys.argv[1], "-hide_banner", "-nostdin", "-rw_timeout", "9000000", "-i", station["stream"],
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
        request = urllib.request.Request(station["thumbnail"], headers={"User-Agent": "Mozilla/5.0"})
        with urllib.request.urlopen(request, timeout=12) as answer:
            if not answer.headers.get("Content-Type", "").startswith("image/") or len(answer.read()) < 400:
                problems.append("no picture")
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
