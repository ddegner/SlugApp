"""Exercise the actual Swift helper against an isolated, loopback-only Nextcloud stand-in."""
from base64 import b64decode, b64encode
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import subprocess
import tempfile
from threading import Thread
import unittest
from urllib.parse import quote, unquote, urlsplit, parse_qs
import uuid
from xml.sax.saxutils import escape

BASE = Path(__file__).resolve().parent
PACKAGE = (BASE.parent if BASE.name == "Tests" else BASE) / "Nextcloud"
JPEG = b64decode("/9j/4AAQSkZJRgABAQAASABIAAD/4QBARXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAACKADAAQAAAABAAAACAAAAAD/wAARCAAIAAgDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9sAQwACAgICAgIDAgIDBQMDAwUGBQUFBQYIBgYGBgYICggICAgICAoKCgoKCgoKDAwMDAwMDg4ODg4PDw8PDw8PDw8P/9sAQwECAgIEBAQHBAQHEAsJCxAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ/90ABAAB/9oADAMBAAIRAxEAPwD+f+iiigD/2Q==")
ROOT = "/remote.php/dav/files/user/Outgoing"
TOKEN = "test-token"
PUBLIC = "/public.php/dav/files/" + TOKEN
NAME = "Café & #1"
TARGET = ROOT + "/" + NAME + " 2"
SHARES = "/ocs/v2.php/apps/files_sharing/api/v1/shares"


class API(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def respond(self, status, data=b""):
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def ocs(self, data):
        meta = dict(status="ok", statuscode=200)
        if self.server.mode == "ocs-error" and self.command == "POST":
            meta["status"] = "failure"
        self.respond(200, json.dumps(dict(ocs=dict(meta=meta, data=data))).encode())

    def process(self):
        s = self.server
        raw = urlsplit(self.path)
        path = unquote(raw.path).rstrip("/")
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        s.calls.append((self.command, path))
        public = path.startswith("/public.php")
        expected = "Basic " + b64encode(b"fixture:fake-secret").decode()
        if self.headers.get("Authorization") != (None if public else expected):
            s.errors.append("Incorrect authorization boundary")
            return self.respond(401)
        if path.startswith("/ocs/"):
            if self.headers.get("OCS-APIRequest") != "true" or "format=json" not in raw.query:
                s.errors.append("Missing OCS headers or format")
            if path == "/ocs/v2.php/cloud/user":
                return self.ocs(dict(id="different" if s.mode == "user" else "user"))
            if path == SHARES and self.command == "GET":
                p = parse_qs(raw.query)["path"][0]
                if p not in ("/Outgoing", "/Outgoing/" + NAME + " 2"):
                    s.errors.append("Unsafe path")
                return self.ocs([dict(id="89")] if s.mode == "shared" else [])
            if path == SHARES and self.command == "POST":
                form = parse_qs(body.decode())
                share_name = NAME + " 2" if not s.direct else list(s.files)[len(s.links)]
                expected = dict(path=["/Outgoing/" + share_name], permissions=["1"],
                                shareType=["3"], publicUpload=["false"])
                if s.mode == "expire":
                    expected["expireDate"] = form.get("expireDate", [])
                if form != expected or len(s.files) != s.file_count:
                    s.errors.append("Incorrect sharing request")
                token = TOKEN + str(len(s.links)) if s.direct else TOKEN
                s.links.append(form["path"][0])
                s.share = dict(id="123", file_source=100 + len(s.links) if s.direct else 11,
                               path=expected["path"][0], share_type=3, item_type="file" if s.direct else "folder",
                               uid_owner="user", permissions=17, token=token, url=s.origin + "/s/" + token,
                               password=None, expiration=form.get("expireDate", [None])[0], hide_download=0)
                return self.ocs(s.share)
            if path == SHARES + "/123":
                faults = dict(writable=dict(permissions=31), parent=dict(path="/Outgoing"), wrongID=dict(file_source=9),
                              expires=dict(expiration="2026-01-01"), hidden=dict(hide_download=1),
                              noDownload=dict(attributes='[{"scope":"permissions","key":"download","value":false}]'),
                              foreign=dict(url="https://elsewhere.invalid/s/" + TOKEN), password=dict(password="set"),
                              readOnly=dict(permissions=1))
                return self.ocs([dict(s.share, **faults.get(s.mode, {}))])
        if self.command in ("PUT", "MKCOL"):
            if self.headers.get("If-None-Match") != "*":
                s.errors.append("Unsafe overwrite")
            if self.command == "MKCOL" and path == TARGET:
                return self.respond(405 if s.mode == "race" else 201)
            if self.command == "PUT" and path.startswith(s.target + "/"):
                mime, expected = {"xmp": ("application/rdf+xml", b"<xmp/>"), "ARW": ("application/octet-stream", b"raw")}.get(
                    path.split(".")[-1], ("image/jpeg", JPEG))
                if body != expected or self.headers["Content-Type"] != mime:
                    s.errors.append("File or type changed")
                if s.mode == "partial" and path.endswith(".xmp"):
                    return self.respond(412)
                s.files[path.split("/")[-1]] = len(body)
                if s.mode == "lost":
                    self.close_connection = True
                    return
                if s.mode == "redirect":
                    self.send_response(307)
                    self.send_header("Location", s.origin + "/other")
                    self.end_headers()
                    return
                if s.mode == "cancel":
                    (s.job / "stop").touch()
                return self.respond(201)
        if self.command == "PROPFIND":
            def resource(href, size=None, ident=11):
                kind = '<d:collection/>' if size is None else ''
                props = '<oc:fileid>%d</oc:fileid><oc:permissions>RGKCM</oc:permissions>' % ident
                if size is not None:
                    props += '<d:getcontentlength>%d</d:getcontentlength><d:getetag>"etag"</d:getetag>' % size
                return ('<d:response><d:href>' + escape(quote(href)) + '</d:href><d:propstat><d:prop>'
                        '<d:resourcetype>' + kind + '</d:resourcetype>' + props +
                        '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
                        '<d:propstat><d:prop><oc:unknown/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status>'
                        '</d:propstat></d:response>')
            if path == ROOT:
                items = resource(ROOT + "/", ident=7)
                if self.headers["Depth"] == "1":
                    items += resource(ROOT + "/" + NAME + "/", ident=8)
                    if s.mode == "direct-collision":
                        items += resource(ROOT + "/2.jpg", 40, 9)
                    if s.direct:
                        for index, (name, size) in enumerate(s.files.items()):
                            items += resource(path + "/" + name, size, 101 + index)
            elif s.direct and path.startswith(PUBLIC):
                if self.headers.get("X-Requested-With") != "XMLHttpRequest" or self.headers["Depth"] != "0":
                    s.errors.append("Missing anonymous file verification")
                index = int(path[len(PUBLIC):])
                items = resource(path, list(s.files.values())[index], 999 if s.mode == "direct-wrong" else 101 + index)
            elif path in (TARGET, PUBLIC):
                if public and self.headers.get("X-Requested-With") != "XMLHttpRequest":
                    s.errors.append("Missing public DAV request header")
                items = resource(path + "/")
                for index, (name, size) in enumerate(s.files.items()):
                    items += resource(path + "/" + name, size, 101 + index)
                if (public and s.mode == "extra-public") or (not public and s.mode == "extra" and s.files):
                    items += resource(path + "/Unexpected.JPG", 100, 20)
            elif path.startswith(s.target + "/"):
                name = path.split("/")[-1]
                items = resource(path, s.files[name] + (1 if s.mode == "size" else 0), 101 + list(s.files).index(name))
            else:
                return self.respond(404)
            return self.respond(207, ('<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">' +
                                      items + '</d:multistatus>').encode())
        s.errors.append("Unexpected request")
        self.respond(400)

    do_GET = do_POST = do_PROPFIND = do_MKCOL = do_PUT = process


class NextcloudTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temporary = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temporary.cleanup)
        cls.root = Path(temporary.name).resolve()
        cls.program = cls.root / "helper/export"
        subprocess.run([PACKAGE / "build.sh", cls.program.parent, "local-test"], check=True)
        server = HTTPServer(("127.0.0.1", 0), API)
        server.origin = "http://127.0.0.1:%d" % server.server_port
        cls.server = server
        cls.addClassCleanup(server.server_close)
        Thread(target=server.serve_forever, daemon=True).start()
        cls.addClassCleanup(server.shutdown)

    def deliver(self, mode):
        s = self.server
        s.mode, s.calls, s.errors, s.files = mode, [], [], {}
        s.direct = mode.startswith("direct")
        s.target = ROOT if s.direct else TARGET
        s.links = []
        s.job = self.root / str(uuid.uuid4()).upper()
        s.job.mkdir()
        options = dict(server=s.origin, account="user", access="Anyone with link, " + ("30 days" if mode == "expire" else "no expiry"))
        manifest = dict(protocolVersion=2, jobID=s.job.name, extensionIdentifier="org.framereview.nextcloud",
                        options=options, destination="../bad" if mode == "escape" else NAME, captures=[])
        if s.direct:
            manifest["destination"] = "/Outgoing"
        if mode in ("direct-private", "private"):
            options["access"] = "No public link"
        for index, name in enumerate(["Image +#%.JPG", "image +#%.jpg" if mode == "duplicate" else "2.jpg"]):
            cid = str(uuid.uuid4()).upper()
            relative = "files/" + cid + "/" + name
            photo = s.job / relative
            photo.parent.mkdir(parents=True)
            photo.write_bytes(b"broken" if mode == "invalid" and index else JPEG)
            manifest["captures"].append(dict(id=cid, files=[dict(path=relative, kind="raster", byteCount=photo.stat().st_size)]))
            if mode in ("mixed", "partial", "direct-mixed"):
                for ext, kind, data in [(".ARW", "raw", b"raw"), (".xmp", "xmp", b"<xmp/>")]:
                    other = photo.with_suffix(ext)
                    other.write_bytes(data)
                    manifest["captures"][-1]["files"].append(dict(path=str(other.relative_to(s.job)), kind=kind, byteCount=len(data)))
        s.file_count = sum(len(c["files"]) for c in manifest["captures"])
        request, result = s.job / "manifest.json", s.job / "result.json"
        request.write_text(json.dumps(manifest))
        command = [self.program, request, result]
        subprocess.run(command, check=True, timeout=15)
        receipt = json.loads(result.read_text())
        count = len(s.calls)
        self.assertNotEqual(subprocess.run(command, capture_output=True, timeout=5).returncode, 0)
        self.assertEqual(count, len(s.calls))
        self.assertNotIn("fake-secret", result.read_text())
        self.assertEqual(receipt["jobID"], s.job.name)
        self.assertEqual(s.errors, [])
        self.assertLessEqual(s.calls.count(("POST", SHARES)), s.file_count if s.direct else 1)
        self.assertNotIn("/Outgoing", s.links)
        if s.direct:
            self.assertFalse(any(m == "MKCOL" for m, _ in s.calls))
        self.assertTrue(all(s.calls.count(request) == 1 for request in s.calls if request[0] in ("PUT", "MKCOL")))
        return receipt

    def test_private_and_file_links(self):
        for mode in ("private", "direct-private", "direct-mixed", "mixed"):
            with self.subTest(mode=mode):
                receipt = self.deliver(mode)
                self.assertNotIn("outputIssue", receipt)
                self.assertEqual([r["status"] for r in receipt["captures"]], ["accepted"] * 2)
                if "private" in mode:
                    self.assertFalse(self.server.links)
                    self.assertNotIn("shareURL", receipt)
                    self.assertNotIn("shareURLs", receipt)
                elif mode == "direct-mixed":
                    self.assertEqual(self.server.links, ["/Outgoing/" + f for f in self.server.files])
                    self.assertEqual(receipt["shareURLs"], [self.server.origin + "/s/" + TOKEN + str(i) for i in range(6)])
                else:
                    self.assertEqual(len(self.server.files), 6)
                    self.assertIn("shareURL", receipt)

    def test_direct_conflict_bad_link_and_partial_capture(self):
        self.assertIn("outputIssue", self.deliver("direct-collision"))
        self.assertFalse(self.server.files or self.server.links)
        bad = self.deliver("direct-wrong")
        self.assertIn("outputIssue", bad)
        self.assertNotIn("shareURLs", bad)
        self.assertEqual(len(self.server.links), 1)
        partial = self.deliver("partial")
        self.assertEqual([r["status"] for r in partial["captures"]], ["pending", "failed"])
        self.assertFalse(self.server.links)

    def test_complete(self):
        for mode in ["ordinary", "expire", "readOnly"]:
            with self.subTest(mode=mode):
                receipt = self.deliver(mode)
                self.assertEqual(receipt.get("shareURL"), self.server.origin + "/s/" + TOKEN, receipt)
                self.assertEqual(receipt["values"]["folder"], "Outgoing/" + NAME + " 2")
                self.assertEqual([r["status"] for r in receipt["captures"]], ["accepted", "accepted"])
                self.assertEqual(self.server.calls[-1], ("PROPFIND", PUBLIC))

    def test_reject_before_writing(self):
        for mode in ["escape", "duplicate", "invalid", "shared", "user"]:
            with self.subTest(mode=mode):
                receipt = self.deliver(mode)
                self.assertIn("outputIssue", receipt)
                self.assertFalse(any(m in ("PUT", "MKCOL", "POST") for m, _ in self.server.calls))

    def test_stop_after_conflict_or_uncertain_write(self):
        for mode in ["race", "lost", "cancel", "size", "redirect", "extra"]:
            with self.subTest(mode=mode):
                receipt = self.deliver(mode)
                self.assertIn("outputIssue", receipt)
                self.assertNotIn("shareURL", receipt)
                self.assertFalse(any(m == "POST" for m, _ in self.server.calls))
                self.assertIn(("MKCOL", TARGET), self.server.calls)
                if mode not in ("race", "extra"):
                    self.assertEqual(len(self.server.files), 1)
                    self.assertEqual(receipt["captures"][0]["status"], "pending")

    def test_share_verification_failed_after_successful_upload(self):
        for mode in ["wrongID", "writable", "parent", "extra-public", "ocs-error", "expires", "hidden", "noDownload", "foreign", "password"]:
            with self.subTest(mode=mode):
                receipt = self.deliver(mode)
                self.assertNotIn("shareURL", receipt)
                self.assertIn("Link unconfirmed", receipt["outputIssue"])
                self.assertEqual([r["status"] for r in receipt["captures"]], ["accepted", "accepted"])
