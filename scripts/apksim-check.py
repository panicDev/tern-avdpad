#!/usr/bin/env python3
"""End-to-end gate for the optional apksim engine: a real server, a real page.

Starts the pinned image the way lib/apksim.luau does (same mounts, flags and container
name), then requires the contract the plugin depends on:

  * /api/health answers 200 without a token;
  * /api/status answers with the Bearer token and lists the catalog's APK with an id;
  * /api/status without a token is refused (401);
  * /?token=…&app=<id> answers 302 + Set-Cookie, and the same URL with that cookie is the
    page (200, <title>apksim).

Prints the pinned image read from lib/apksim.luau, so a drift between the module and this
check fails here rather than in the console.

Usage: scripts/apksim-check.py [--apk PATH] [--timeout S] [--keep]

Exit codes: 0 pass, 0 skip (no runtime or no APK: a machine without Docker is fine),
1 failure. The skip line says which prerequisite is missing.
"""

import argparse
import http.cookiejar
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MODULE = os.path.join(ROOT, "lib", "apksim.luau")
CONTAINER = "tern-avdpad-apksim-check"
CONTAINER_PORT = 8080
TOKEN = "apksimcheck0123456789abcdef0123456789abcdef"


class Skip(Exception):
    pass


class Failure(Exception):
    pass


def pinned_image():
    with open(MODULE, encoding="utf-8") as fh:
        text = fh.read()
    m = re.search(r'^local IMAGE = "([^"]+)"', text, re.M)
    if not m:
        raise Failure("lib/apksim.luau has no IMAGE constant")
    return m.group(1)


def runtime():
    for name, label in (("apksim", "apksim"), ("docker", "Docker"), ("podman", "Podman")):
        path = shutil.which(name)
        if path:
            return name, path, label
    raise Skip("no apksim, Docker or Podman on PATH")


def sh(argv, **kw):
    return subprocess.run(argv, capture_output=True, text=True, timeout=300, **kw)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def request(url, timeout=5.0, opener=None, headers=None):
    """(status, body, headers) for one request; an HTTP error is a status, not an exception."""
    req = urllib.request.Request(url, headers=headers or {})
    o = opener or urllib.request.build_opener()
    try:
        with o.open(req, timeout=timeout) as res:
            return res.status, res.read().decode("utf-8", "replace"), dict(res.headers)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace"), dict(e.headers)


def launch(rt, image, workdir, apk):
    prog, path, _label = rt
    token_file = os.path.join(workdir, "token")
    catalog = os.path.join(workdir, "catalog.txt")
    with open(token_file, "w", encoding="utf-8") as fh:
        fh.write(TOKEN + "\n")
    sh([path, "rm", "-f", CONTAINER])
    if prog == "apksim":
        with open(catalog, "w", encoding="utf-8") as fh:
            fh.write(apk + "\n")
        log = open(os.path.join(workdir, "serve.log"), "w+")
        argv = [path, "serve", "--port", "0", "--bind", "127.0.0.1", "--token", token_file,
                "--idle", "900", "--apps", catalog]
        proc = subprocess.Popen(argv, stdout=log, stderr=subprocess.STDOUT)
        return {"kind": "binary", "proc": proc, "log": log, "argv": argv}
    # Mount under the APK's own name (characters a -v spec survives): the server lists apps by
    # their file name, so the check below can compare against it for any --apk argument.
    served = re.sub(r"[^A-Za-z0-9._-]", "_", os.path.basename(apk))
    mount = "/apks/1/" + served
    with open(catalog, "w", encoding="utf-8") as fh:
        fh.write(mount + "\n")
    argv = [path, "run", "-d", "--name", CONTAINER,
            "-v", token_file + ":/token:ro", "-v", catalog + ":/catalog.txt:ro",
            "-v", apk + ":" + mount + ":ro",
            "-p", "127.0.0.1::%d" % CONTAINER_PORT, image, "serve",
            "--port", str(CONTAINER_PORT), "--bind", "0.0.0.0", "--token", "/token",
            "--idle", "900", "--apps", "/catalog.txt"]
    r = sh(argv)
    if r.returncode != 0:
        raise Failure("could not start the container: %s" % (r.stderr.strip() or r.stdout.strip()))
    r = sh([path, "port", CONTAINER, "%d/tcp" % CONTAINER_PORT])
    m = re.search(r":(\d+)\s*$", r.stdout) or re.search(r":(\d+)", r.stdout)
    if not m:
        raise Failure("the container runtime reported no port: %s" % r.stdout.strip())
    return {"kind": "container", "runtime": path, "port": int(m.group(1)), "argv": argv}


def await_up(server, timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if server["kind"] == "binary":
            try:
                with open(server["log"].name, encoding="utf-8", errors="replace") as fh:
                    m = re.search(r"\[serve\] http://[^/\s]+:(\d+)/", fh.read())
            except OSError:
                m = None
            if m:
                server["port"] = int(m.group(1))
        port = server.get("port")
        if port:
            try:
                status, body, _ = request("http://127.0.0.1:%d/api/health" % port, timeout=2)
            except OSError:
                status, body = 0, ""
            if status == 200 and body.strip() == "ok":
                return port
        if server["kind"] == "binary" and server["proc"].poll() is not None:
            server["log"].flush()
            raise Failure("apksim exit %d: %s" % (server["proc"].returncode,
                                                 tail(server["log"].name)))
        time.sleep(0.4)
    raise Failure("apksim did not answer /api/health within %d s" % timeout)


def tail(path, lines=6):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            return "\n".join(fh.read().strip().splitlines()[-lines:])
    except OSError:
        return ""


def stop(server):
    if server["kind"] == "binary":
        proc = server["proc"]
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
        return
    sh([server["runtime"], "rm", "-f", CONTAINER])


def check(port, apk, image, report):
    base = "http://127.0.0.1:%d" % port
    status, body, _ = request(base + "/api/status", headers={"Authorization": "Bearer " + TOKEN})
    if status != 200:
        raise Failure("/api/status with the token answered %d" % status)
    data = json.loads(body)
    report["version"] = data.get("apksim", "?")
    name = os.path.basename(apk)
    apps = data.get("apps") or []
    hit = next((a for a in apps if a.get("name") == name), None)
    if hit is None:
        raise Failure("/api/status does not list %s (saw %s)" % (name, [a.get("name") for a in apps]))
    app_id = hit.get("id")
    if not isinstance(app_id, str) or not app_id:
        raise Failure("the served %s has no id" % name)
    report["app"] = "%s %s" % (name, app_id)

    status, _body, _ = request(base + "/api/status")
    if status != 401:
        raise Failure("/api/status without a token answered %d, expected 401" % status)
    report["auth"] = "401 without the token"

    # The token is swapped for a cookie by a redirect: it must be seen, not followed.
    jar = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(
        urllib.request.HTTPCookieProcessor(jar), NoRedirect)
    page = base + "/?token=" + TOKEN + "&app=" + app_id
    status, _body, headers = request(page, opener=opener)
    cookie = headers.get("Set-Cookie", "")
    if status != 302 or "apksim_token=" not in cookie:
        raise Failure("the token page answered %d (Set-Cookie %r), expected 302 + cookie" % (status, cookie))
    if not any(c.name == "apksim_token" for c in jar):
        raise Failure("the redirect's Set-Cookie was not stored")
    status, body, _ = request(base + "/?app=" + app_id, opener=opener)
    if status != 200 or "<title>apksim" not in body:
        raise Failure("the app page with the cookie answered %d, %d bytes" % (status, len(body)))
    report["page"] = "%d bytes, title apksim" % len(body)
    report["image"] = image


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--apk", help="an .apk to serve (default: the first under /tmp/apkt)")
    ap.add_argument("--timeout", type=float, default=60.0)
    ap.add_argument("--keep", action="store_true", help="leave the server running")
    args = ap.parse_args()

    report = {}
    server = None
    try:
        image = pinned_image()
        rt = runtime()
        apk = args.apk
        if not apk:
            candidates = sorted(
                os.path.join(d, f) for d in ("/tmp/apkt", os.path.join(ROOT, "apps"))
                if os.path.isdir(d) for f in os.listdir(d) if f.endswith(".apk"))
            if not candidates:
                raise Skip("no .apk to serve: pass --apk PATH")
            apk = candidates[0]
        if not os.path.isfile(apk):
            raise Skip("no such APK: %s" % apk)

        workdir = tempfile.mkdtemp(prefix="apksim-check-")
        report["runtime"] = "%s (%s)" % (rt[2], rt[1])
        report["apk"] = apk
        server = launch(rt, image, workdir, apk)
        port = await_up(server, args.timeout)
        report["port"] = str(port)
        check(port, apk, image, report)
    except Skip as e:
        print("skip       %s" % e)
        return 0
    except Failure as e:
        print("FAIL       %s" % e)
        if server and server.get("kind") == "binary":
            print("log        " + tail(server["log"].name).replace("\n", "\n           "))
        return 1
    finally:
        if server and not args.keep:
            stop(server)

    for key in ("runtime", "image", "version", "port", "app", "auth", "page"):
        if key in report:
            print("%-10s %s" % (key, report[key]))
    print("\napksim ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
