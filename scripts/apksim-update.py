#!/usr/bin/env python3
"""The apksim pin: which release upstream shipped, and moving the plugin onto it.

The plugin's contract is one `apksim serve` release, named by `local IMAGE` in
lib/apksim.luau: the page's endpoints and the `/api/status` shape are that release's
(AGENTS.md "The apksim engine"). This tool answers "is there a newer one?" and rewrites
every literal that names the pin, so a bump is one command plus the gate instead of
four hand edits in four files.

    scripts/apksim-update.py                   # the pin, then the tags newer than it
    scripts/apksim-update.py bump 0.101.0      # rewrite the literals
    scripts/apksim-update.py bump latest --gate --apk app.apk   # newest tag, then the gate

Exit codes: 0 pass, 0 skip (the registry is unreachable: nothing was compared),
1 failure (no release tag, or a file that no longer names the pin).
"""

import argparse
import json
import os
import re
import subprocess
import sys
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MODULE = os.path.join(ROOT, "lib", "apksim.luau")
GATE = os.path.join(ROOT, "scripts", "apksim-check.py")
REGISTRY = "ghcr.io"
REPO = "aglose/apksim"

# Every file that names the release: the pin and its launch line, the argv assertion and the
# /api/status fixtures that carry the server's version.
NAMED = (
    os.path.join(ROOT, "lib", "apksim.luau"),
    os.path.join(ROOT, "tests", "test_apksim.luau"),
    os.path.join(ROOT, "tests", "test_ui.luau"),
    os.path.join(ROOT, "AGENTS.md"),
)


class Failure(Exception):
    pass


class Skip(Exception):
    pass


def read_pin():
    with open(MODULE, encoding="utf-8") as fh:
        m = re.search(r'^local IMAGE = "([^":]+):([^"]+)"', fh.read(), re.M)
    if not m:
        raise Failure("lib/apksim.luau has no IMAGE constant")
    return m.group(1), m.group(2)


def parse_tag(tag):
    """(0, 101, 0) for "0.101.0"; None for anything else, so -amd64 and latest are skipped."""
    m = re.match(r"^(\d+)\.(\d+)\.(\d+)$", tag)
    return tuple(int(part) for part in m.groups()) if m else None


def registry_tags():
    """Published tags of the image; a registry that cannot be reached is a skip.

    The registry answers a page at a time (a plain list stops at the first hundred tags),
    so the walk continues from the last tag it gave.
    """
    tags = []
    try:
        with urllib.request.urlopen(
            "https://%s/token?scope=repository:%s:pull&service=%s" % (REGISTRY, REPO, REGISTRY), timeout=20
        ) as res:
            token = json.load(res).get("token")
        last = None
        while True:
            url = "https://%s/v2/%s/tags/list?n=1000" % (REGISTRY, REPO)
            if last:
                url += "&last=%s" % last
            request = urllib.request.Request(url, headers={"Authorization": "Bearer %s" % token})
            with urllib.request.urlopen(request, timeout=20) as res:
                page = json.load(res).get("tags") or []
            tags += page
            if len(page) < 1000:
                return tags
            last = page[-1]
    except (OSError, ValueError) as exc:
        raise Skip("cannot reach %s (%s)" % (REGISTRY, exc))


def newest(tags):
    releases = {tag: parse_tag(tag) for tag in tags}
    releases = {tag: key for tag, key in releases.items() if key}
    if not releases:
        raise Failure("the registry lists no release tag")
    return max(releases, key=lambda tag: releases[tag])


def bump(old, new):
    """Rewrites `<image>:<old>` and `"<old>"` in every file that names the release.

    Every file is read and checked before the first write, so a tree that disagrees with
    the pin (a hand edit, a half-finished bump) fails without being changed further.
    """
    if old == new:
        print("already  %s" % old)
        return
    name, _pin = read_pin()
    rewrites = []
    for path in NAMED:
        with open(path, encoding="utf-8") as fh:
            text = fh.read()
        hits = text.count("%s:%s" % (name, old)) + text.count('"%s"' % old)
        if hits == 0:
            raise Failure("%s names no %s: the tree and the pin disagree" % (os.path.relpath(path, ROOT), old))
        text = text.replace("%s:%s" % (name, old), "%s:%s" % (name, new))
        rewrites.append((path, hits, text.replace('"%s"' % old, '"%s"' % new)))
    # Nothing is written until every file is known to agree, so a stale tree fails whole.
    for path, hits, text in rewrites:
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(text)
        print("%-28s %d" % (os.path.relpath(path, ROOT), hits))
    print("\nnext  sh scripts/check.sh")
    print("      python3 scripts/apksim-check.py --apk <app.apk>   # the protocol gate")


def gate(apk):
    argv = [sys.executable, GATE] + (["--apk", apk] if apk else [])
    print("\n== %s" % " ".join(argv))
    if subprocess.run(argv).returncode != 0:
        raise Failure("the gate failed on the new pin")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd")
    sub.add_parser("check", help="print the pin and the tags newer than it (default)")
    bump_parser = sub.add_parser("bump", help="move the pin onto another release")
    bump_parser.add_argument("tag", help="a release like 0.101.0, or `latest`")
    bump_parser.add_argument("--gate", action="store_true", help="run the protocol gate afterwards")
    bump_parser.add_argument("--apk", help="the APK the gate serves (its own gate skips without one)")
    args = parser.parse_args()

    try:
        _name, pin = read_pin()
        if args.cmd == "bump":
            tag = newest(registry_tags()) if args.tag == "latest" else args.tag
            if not parse_tag(tag):
                raise Failure("%r is not a release tag like 0.101.0" % tag)
            bump(pin, tag)
            if args.gate:
                gate(args.apk)
            return 0
        print("pin             %s" % (pin or "unset"))
        newer = sorted((tag for tag in registry_tags() if parse_tag(tag) and parse_tag(tag) > parse_tag(pin)), key=parse_tag)
        if not newer:
            print("upstream        nothing newer")
            return 0
        print("upstream        %s" % newer[-1])
        print("newer tags      %s" % ", ".join(newer))
        print("\nread upstream docs/serve.md for the delta, then: scripts/apksim-update.py bump %s" % newer[-1])
        return 0
    except Skip as exc:
        print("skip            %s" % exc)
        return 0
    except Failure as exc:
        print("failure         %s" % exc, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
