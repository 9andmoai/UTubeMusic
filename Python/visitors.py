"""Remember the anonymous visitors that YouTube hands out. No account is involved.

Asking for a new visitor costs a whole web page: about 80 KB for YouTube Music and 340 KB for a song.
"""
import json
import os
import threading
import time

LIFETIME = 7 * 86400
_lock = threading.Lock()
_known = None


def location():
    folder = os.path.join(os.path.expanduser("~"), "Library", "Caches")
    return os.path.join(folder, "visitors.json") if os.path.isdir(folder) else None


def _load():
    global _known
    if _known is None:
        _known = {}
        try:
            with open(location(), encoding="utf-8") as file:
                saved = json.load(file)
            _known = {kind: [str(ident), float(since)] for kind, (ident, since) in saved.items()}
        except (OSError, TypeError, ValueError, AttributeError):
            pass  # Nothing saved yet, or iOS emptied the folder.
    return _known


def get(kind):
    with _lock:
        ident, since = _load().get(kind, ("", 0))
        return ident if ident and 0 <= time.time() - since < LIFETIME else None


def put(kind, ident):
    """Keep a visitor that works. None forgets it."""
    with _lock:
        known = _load()
        if ident == known.get(kind, [None])[0]:
            return  # Its age counts from the first day.
        if ident:
            known[kind] = [ident, time.time()]
        else:
            known.pop(kind, None)
        try:
            with open(location(), "w", encoding="utf-8") as file:
                json.dump(known, file)
        except (OSError, TypeError):
            pass  # Still known until the app ends.
