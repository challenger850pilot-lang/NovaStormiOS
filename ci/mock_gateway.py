"""A stand-in for the RV IPTV Gateway, just big enough for the simulator smoke test.

It answers the handful of requests the app makes on the way to one movie, and it imitates
the gateway's offline-copy routes: the copy is "being prepared" for a few seconds, then the
sample MP4 is served with Range support.

    python3 ci/mock_gateway.py 8765
"""
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

SAMPLE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "sample.mp4")
PREPARE_SECONDS = 8
MOVIE = {"stream_id": 101, "name": "EN - Smoke Reel (2024)", "stream_icon": "", "category_id": "10",
         "container_extension": "mkv", "rating": "7.1"}

prepared = {}  # ref -> time the copy was asked for
lock = threading.Lock()


def prep_state(ref, start):
    with lock:
        if start and ref not in prepared:
            prepared[ref] = time.time()
        t0 = prepared.get(ref)
    size = os.path.getsize(SAMPLE)
    if t0 is None:
        return {"state": "none", "percent": 0, "size": 0, "message": ""}
    done = (time.time() - t0) / PREPARE_SECONDS
    if done >= 1:
        return {"state": "ready", "percent": 100, "size": size, "message": ""}
    return {"state": "preparing", "percent": int(done * 100), "size": size, "message": ""}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (time.strftime("%H:%M:%S"), fmt % args))

    def send_json(self, obj, code=200):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def send_file(self):
        size = os.path.getsize(SAMPLE)
        start, end = 0, size - 1
        rng = self.headers.get("Range", "")
        code = 200
        if rng.startswith("bytes="):
            a, _, b = rng[6:].partition("-")
            start = int(a) if a else max(0, size - int(b))
            end = min(int(b), size - 1) if (a and b) else size - 1
            code = 206
        self.send_response(code)
        self.send_header("Content-Type", "video/mp4")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("ETag", '"sample-%d"' % size)
        self.send_header("Content-Length", str(end - start + 1))
        if code == 206:
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, size))
        self.end_headers()
        with open(SAMPLE, "rb") as f:
            f.seek(start)
            left = end - start + 1
            while left > 0:
                chunk = f.read(min(65536, left))
                if not chunk:
                    break
                self.wfile.write(chunk)
                left -= len(chunk)
                time.sleep(0.05)  # slow enough that the "saving" state is visible

    def do_DELETE(self):
        self.send_json({"ok": True})

    def do_GET(self):
        url = urlsplit(self.path)
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        parts = [p for p in url.path.split("/") if p]
        try:
            if url.path == "/health":
                return self.send_json({"ok": True, "app": "mock", "version": "0"})
            if url.path == "/player_api.php":
                action = q.get("action")
                if action is None:
                    return self.send_json({"user_info": {"auth": 1, "status": "Active"}})
                if action == "get_vod_categories":
                    return self.send_json([{"category_id": "10", "category_name": "EN - TEST MOVIES"}])
                if action == "get_vod_streams":
                    return self.send_json([MOVIE])
                if action == "get_vod_info":
                    return self.send_json({"info": {"plot": "A forty second test pattern.", "genre": "Test",
                                                    "releasedate": "2024-01-01", "rating": "7.1",
                                                    "duration": "00:00:40"},
                                           "movie_data": {"container_extension": "mkv"}})
                return self.send_json([])
            if url.path == "/api/versions":
                return self.send_json({"versions": []})
            if len(parts) == 6 and parts[0] == "offline" and parts[5] == "status":
                return self.send_json(prep_state(parts[4], q.get("start") == "1"))
            if len(parts) == 6 and parts[0] == "offline" and parts[5] == "movie.mp4":
                deadline = time.time() + min(int(q.get("wait", "0")), 600)
                state = prep_state(parts[4], True)
                while state["state"] != "ready" and time.time() < deadline:
                    time.sleep(0.5)
                    state = prep_state(parts[4], True)
                if state["state"] != "ready":
                    return self.send_json(state, 503)
                return self.send_file()
            self.send_json({"detail": "not found"}, 404)
        except (BrokenPipeError, ConnectionResetError):
            pass


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8765
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
