#!/usr/bin/env python3

import argparse
import json
import os
import re
import secrets
import socket
import socketserver
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

DESCRIPTION = "Fixture server for the iOS simulator runtime smoke test."

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "scripts"))
import mock_consumer_server as mock  # noqa: E402

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import read_along_fixture as reading  # noqa: E402

GRANT_SECONDS = 3600


class Stats:
    def __init__(self):
        self.lock = threading.Lock()
        self.values = {
            "grants_minted": 0,
            "grant_requests": 0,
            "grant_requests_with_bearer": 0,
            "grant_rejections": 0,
            "bearer_content_requests": 0,
        }

    def bump(self, key):
        with self.lock:
            self.values[key] += 1

    def reset(self):
        with self.lock:
            for key in self.values:
                self.values[key] = 0

    def snapshot(self):
        with self.lock:
            return dict(self.values)


class ProgressLog:

    def __init__(self):
        self.lock = threading.Lock()
        self.writes = {}

    def record(self, publication_id, body):
        locator = body.get("locator") if isinstance(body.get("locator"), dict) else {}
        locations = locator.get("locations") if isinstance(locator.get("locations"), dict) else {}
        entry = {
            "observed_at": body.get("observed_at"),
            "resolve_conflict": body.get("resolve_conflict"),
            "position_seconds": body.get("position_seconds"),
            "has_locator": body.get("locator") is not None,
            "client_mutation_id": body.get("client_mutation_id"),
            "asset_id": body.get("asset_id"),
            "page": locations.get("position"),
            "href": locator.get("href"),
            "fragments": locations.get("fragments"),
            "read_along": locations.get("readAlong"),
        }
        with self.lock:
            log = self.writes.setdefault(publication_id, {"count": 0, "last": None, "resolving": 0, "without_observed_at": 0,
                                                           "reading_places": 0, "heard_places": 0})
            log["count"] += 1
            if entry["has_locator"]:
                log["heard_places" if entry["read_along"] is not None else "reading_places"] += 1
            log["last"] = entry
            if entry["resolve_conflict"] is True:
                log["resolving"] += 1
            if not entry["observed_at"]:
                log["without_observed_at"] += 1

    def snapshot(self):
        with self.lock:
            return json.loads(json.dumps(self.writes))


STATS = Stats()
PROGRESS_LOG = ProgressLog()
PROGRESS = re.compile(mock.PREFIX + r"/library/([^/]+)/progress")
GRANTS = {}
GRANTS_LOCK = threading.Lock()
CONTENT = re.compile(mock.PREFIX + r"/assets/([^/]+)/content")
DETAILS = re.compile(mock.PREFIX + r"/library/([^/]+)")
READ_ALONG = re.compile(mock.PREFIX + r"/library/([^/]+)/assets/([^/]+)/read_along(?:/(resources|audio)/(.+))?")
READING = None
EXTRA_BOOKS = 34


class QuickServer(ThreadingHTTPServer):

    daemon_threads = True

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = host
        self.server_port = port


class Switch:
    def __init__(self, host, port):
        self.host = host
        self.port = port
        self.server = None
        self.offline = False
        self.lock = threading.Lock()
        self.connections = set()

    def opened(self, connection):
        with self.lock:
            self.connections.add(connection)

    def closed(self, connection):
        with self.lock:
            self.connections.discard(connection)

    def up(self):
        with self.lock:
            if self.server is not None:
                return
            self.offline = False
            server = QuickServer((self.host, self.port), SmokeHandler)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            self.server = server

    def down(self):
        with self.lock:
            self.offline = True
            server, self.server = self.server, None
            live, self.connections = self.connections, set()
        for connection in live:
            try:
                connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        if server is not None:
            server.shutdown()
            server.server_close()


SWITCH = None


class SmokeHandler(mock.Handler):
    def setup(self):
        super().setup()
        SWITCH.opened(self.connection)

    def finish(self):
        SWITCH.closed(self.connection)
        super().finish()

    def parse_request(self):
        if SWITCH.offline:
            self.close_connection = True
            try:
                self.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            return False
        return super().parse_request()

    def body(self):
        data = super().body()
        match = PROGRESS.fullmatch(self.route()) if self.command == "PUT" else None
        if match and isinstance(data, dict):
            PROGRESS_LOG.record(match[1], data)
        return data

    def authorized(self, scope=None):
        grant = parse_qs(urlparse(self.path).query).get("grant", [None])[0]
        path = self.route()
        if grant is None:
            if CONTENT.fullmatch(path) and self.command == "GET":
                STATS.bump("bearer_content_requests")
            return super().authorized(scope)
        STATS.bump("grant_requests")
        if "Authorization" in self.headers:
            STATS.bump("grant_requests_with_bearer")
        match = CONTENT.fullmatch(path)
        with GRANTS_LOCK:
            entry = GRANTS.get(grant)
        if match and entry and entry["asset"] == match[1] and entry["expires"] > time.time() \
                and self.command in ("GET", "HEAD"):
            return True
        STATS.bump("grant_rejections")
        self.respond(401, {"error": "invalid_grant"})
        return False

    def do_GET(self):
        path = self.route()
        if READING is not None and (READ_ALONG.fullmatch(path) or (DETAILS.fullmatch(path) and reading.FEATURES_HEADER in self.headers)):
            return self.read_along_get(path)
        return super().do_GET()

    do_HEAD = do_GET

    def read_along_get(self, path):
        if not self.authorized():
            return None
        details = DETAILS.fullmatch(path)
        if details:
            try:
                features = reading.parse_features(self.headers.get(reading.FEATURES_HEADER))
            except ValueError as error:
                return self.respond(400, {"error": "invalid_request", "message": str(error)}, vary=True)
            formats = self.reader_formats()
            if formats is None:
                return None
            with self.state.lock:
                if details[1] not in self.state.books or not self.state.visible(details[1], formats):
                    return self.respond(404, {"error": "not_found"})
                item = self.state.publication(self.base, details[1], formats)
            if "read-along" in features:
                for asset in item["assets"]:
                    if asset["format"] == "epub":
                        asset["read_along"] = READING.summary(self.base, details[1], asset["id"], mock.PREFIX)
            return self.respond(200, item, vary=True)
        match = READ_ALONG.fullmatch(path)
        publication, asset, kind, rest = match[1], match[2], match[3], match[4]
        if kind is None:
            status, payload = READING.manifest(self.base, mock.PREFIX, publication, asset)
            return self.respond(status, payload)
        found = READING.resource(publication, asset, rest) if kind == "resources" else READING.audio(publication, asset, rest)
        if found is None:
            return self.respond(404, {"error": "resource_not_found"})
        return self.serve(found)

    def do_PUT(self):
        match = PROGRESS.fullmatch(self.route())
        if match and READING is not None:
            try:
                body = json.loads(self.raw_body() or b"{}")
            except ValueError:
                body = None
            problem = reading.read_along_error(body.get("locator")) if isinstance(body, dict) else None
            if problem:
                return self.respond(422, {"error": "invalid_progress", "message": problem})
        return super().do_PUT()

    def do_POST(self):
        match = re.fullmatch(mock.PREFIX + r"/library/([^/]+)/assets/([^/]+)/transfer_grant", self.route())
        if not match:
            return super().do_POST()
        self.body()
        if not super().authorized():
            return None
        book = self.state.books.get(match[1])
        if book is None or match[2] not in book[3]:
            return self.respond(404, {"error": "not_found"})
        grant = secrets.token_urlsafe(24)
        expires = time.time() + GRANT_SECONDS
        with GRANTS_LOCK:
            GRANTS[grant] = {"asset": match[2], "expires": expires}
        STATS.bump("grants_minted")
        return self.respond(201, {
            "url": f"{self.base}{mock.PREFIX}/assets/{match[2]}/content?grant={grant}",
            "expires_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(expires)),
        })


def save_audio_place(request):
    state = mock.Handler.state
    publication, asset, seconds = request["publication"], request["asset"], float(request["seconds"])
    observed = time.time() - float(request.get("ago", 5))
    with state.lock:
        current = state.progress.get(publication)
        saved = {"asset_id": asset, "locator": None, "position_seconds": seconds,
                 "observed_at": mock.format_time(observed), "version": (current["version"] if current else 0) + 1,
                 "updated_at": mock.format_time(time.time()), "client_mutation_id": str(uuid.uuid4())}
        state.progress[publication] = saved
        state.touch(publication, observed)
    return {"progress": saved}


def install_fixture(extra_books):
    global READING, EXTRA_BOOKS
    state = mock.State(True, 0, False, extra_books)
    read_along = reading.ReadAlong(state)
    mock.Handler.base = ""
    mock.Handler.state = state
    READING = read_along
    EXTRA_BOOKS = extra_books
    with PROGRESS_LOG.lock:
        PROGRESS_LOG.writes.clear()
    STATS.reset()
    return {"reset": True}


def reset_read_along():
    state = mock.Handler.state
    READING.reset()
    with state.lock:
        for publication in ("narrated-1", "paired-1", "paired-audio"):
            state.progress.pop(publication, None)
            state.activity.pop(publication, None)
            state.statuses.pop(publication, None)
    with PROGRESS_LOG.lock:
        for publication in ("narrated-1", "paired-1", "paired-audio"):
            PROGRESS_LOG.writes.pop(publication, None)
    return {"reset": True}


def save_place(request):
    state = mock.Handler.state
    publication, asset, page = request["publication"], request["asset"], int(request["page"])
    if state.files[asset][2] == "pdf":
        locator = {"href": "document.pdf", "type": "application/pdf",
                   "locations": {"position": page, "fragments": [f"page={page}"]}}
    else:
        order = state.orders[asset]
        item = order[page - 1] if 1 <= page <= len(order) else {"href": f"replaced/p{page}.png", "media_type": "image/png"}
        locator = {"href": item["href"], "type": item["media_type"], "locations": {"position": page}}
    observed = time.time() - 60
    with state.lock:
        current = state.progress.get(publication)
        saved = {"asset_id": asset, "locator": locator, "position_seconds": None,
                 "observed_at": mock.format_time(observed), "version": (current["version"] if current else 0) + 1,
                 "updated_at": mock.format_time(time.time()), "client_mutation_id": str(uuid.uuid4())}
        state.progress[publication] = saved
        state.touch(publication, observed)
    return {"progress": saved}


class ControlHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        print(f"control {self.command} {self.path}", flush=True)

    def reply(self, payload):
        data = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        if self.path == "/place":
            self.reply(save_place(json.loads(body or b"{}")))
            return
        if self.path == "/audio-place":
            self.reply(save_audio_place(json.loads(body or b"{}")))
            return
        if self.path == "/reset":
            self.reply(install_fixture(EXTRA_BOOKS))
            return
        if self.path == "/read-along/reset":
            self.reply(reset_read_along())
            return
        if self.path in ("/read-along/stale", "/read-along/realign"):
            (READING.mark_stale if self.path.endswith("stale") else READING.realign)()
            self.reply({"generation": READING.generation("paired-1"), "stale": READING.stale})
            return
        if self.path == "/offline":
            SWITCH.down()
        elif self.path == "/online":
            SWITCH.up()
        else:
            self.send_error(404)
            return
        self.reply({"offline": SWITCH.offline})

    def do_GET(self):
        if self.path != "/stats":
            self.send_error(404)
            return
        self.reply(dict(STATS.snapshot(), offline=SWITCH.offline, progress_writes=PROGRESS_LOG.snapshot()))


def main():
    global SWITCH
    parser = argparse.ArgumentParser(description=DESCRIPTION)
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--control-port", type=int, default=8766)
    parser.add_argument("--extra-books", type=int, default=34, help="Enough to need a second library page")
    args = parser.parse_args()

    install_fixture(args.extra_books)
    SWITCH = Switch("127.0.0.1", args.port)
    SWITCH.up()
    control = QuickServer(("127.0.0.1", args.control_port), ControlHandler)
    print(f"Smoke API on http://127.0.0.1:{args.port}, control on http://127.0.0.1:{args.control_port}", flush=True)
    control.serve_forever()


if __name__ == "__main__":
    main()
