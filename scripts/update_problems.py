#!/usr/bin/env python3
"""Private queue for the Evergreen maintenance agent. Only public catalog matches leave this process."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import time
import urllib.request

HOME = Path.home() / ".config/evergreen-triage"
HOG = Path.home() / ".local/bin/hog"
REASONS = {"listing", "check", "missing", "manual", "install", "verify", "uncertain"}
JAVASCRIPT = {"npm", "pnpm", "yarn", "bun", "volta"}
PACKAGES = JAVASCRIPT | {"brew", "uv", "pipx", "cargo", "go", "composer", "pip", "gem",
                         "luarocks", "mise", "dotnet", "gh", "port"}
ROUTES = PACKAGES | {"app", "app-store", "restart-only", "sparkle", "docker", "google", "microsoft", "release", "command"}
QUERY = """
SELECT properties.reason, properties.route, coalesce(properties.target, ''), properties.$app_version, count()
FROM events
WHERE event = 'update_problem' AND timestamp >= now() - INTERVAL 14 DAY
GROUP BY 1, 2, 3, 4 ORDER BY count() DESC LIMIT 10001
"""


def fetch():
    # Never forward stdout, error text, identifiers, or arbitrary properties to the agent.
    result = subprocess.run([HOG, "query", "run", QUERY, "-o", "json"], cwd=HOME,
                            timeout=90, capture_output=True)
    if result.returncode:
        raise SystemExit("PostHog query failed. Check the Evergreen project's read-only hog login.")
    data = json.loads(result.stdout)
    if data.get("hasMore") or len(data["rows"]) > 10000:
        raise SystemExit("PostHog result truncated. Narrow the triage interval before continuing.")
    return data["rows"]


def digest(identifier):
    return hashlib.sha256(("evergreen:v1:" + identifier.lower()).encode()).hexdigest()[:16]


def download(kind):
    # Static public URLs only. No query, digest or search term is disclosed to another service.
    with urllib.request.urlopen("https://formulae.brew.sh/api/" + kind + ".json", timeout=30) as response:
        return json.loads(response.read(64 * 1024 * 1024))


def public_catalog(routes):
    catalog = {}

    def add(identifier):
        if (isinstance(identifier, str) and ".." not in identifier
                and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+@:/-]{0,220}", identifier)):
            catalog[digest(identifier)] = identifier

    if routes - PACKAGES or "brew" in routes:
        for source in (Path(__file__).resolve().parents[1] / "app/Sources/EvergreenKit").glob("*.swift"):
            for bundle in re.findall(r'"([a-zA-Z][\w-]+(?:\.[\w-]+){2,})"', source.read_text()):
                add(bundle)
        for cask in download("cask"):
            add("brew:cask:" + cask["token"])
            for artifact in cask.get("artifacts", []):
                if not isinstance(artifact, dict):
                    continue
                for entry in artifact.get("uninstall", []):
                    if isinstance(entry, dict):
                        ids = entry.get("quit", [])
                        for bundle in ids if isinstance(ids, list) else [ids]:
                            add(bundle)
    if routes & PACKAGES:
        for formula in download("formula"):
            # These are candidate names only. Confirm identity against the actual public
            # registry before using a match as evidence for a fix.
            name = formula["name"]
            if "brew" in routes:
                add("brew:formula:" + name)
            url = formula.get("urls", {}).get("stable", {}).get("url") or ""
            npm = re.match(r"https://registry\.npmjs\.org/((?:@[^/]+/)?[^/]+)/-/", url)
            repo = re.match(r"https://github\.com/([\w.-]+/[\w.-]+)/", url)
            for manager in (routes & PACKAGES) - {"brew", "composer", "gh"}:
                add(manager + ":" + name)
                if npm and manager in JAVASCRIPT:
                    add(manager + ":" + npm[1])
            if repo and "go" in routes:
                add("go:github.com/" + repo[1])
            if repo and "gh" in routes and "/gh-" in repo[1]:
                add("gh:" + repo[1])
            if repo and "composer" in routes:
                add("composer:" + repo[1])
    return catalog


def valid(row):
    if not isinstance(row, list) or len(row) != 5 or not all(isinstance(x, str) for x in row[:4]):
        return False
    reason, route, target, version, count = row
    return (reason in REASONS and route in ROUTES and re.fullmatch(r"(?:[0-9a-f]{16})?", target)
            and re.fullmatch(r"[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}", version)
            and type(count) is int and count > 0)


def queue(rows, state, now):
    rows = [row for row in rows if valid(row)]
    catalog = public_catalog({route for _, route, target, _, _ in rows if target})
    grouped = {}
    for reason, route, target, version, count in rows:
        # Unknown codes collapse into an updater-level problem. Do not attempt private lookups.
        match = catalog.get(target)
        key = hashlib.sha256(json.dumps([reason, route, match, version]).encode()).hexdigest()[:24]
        previous = state.get(key, {})
        if previous.get("pr") or previous.get("defer_until", 0) > now:
            continue
        entry = grouped.setdefault(key, dict(key=key, reason=reason, route=route,
                                             public_match=match, evergreen=version, events=0))
        entry["events"] += count
    return sorted(grouped.values(), key=lambda e: (e["reason"] in {"manual", "missing"},
                                                    -e["events"], e["key"]))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--record", help="Private queue key from an investigation")
    result = parser.add_mutually_exclusive_group()
    result.add_argument("--pr", type=int, help="Number of a matching verified fix PR")
    result.add_argument("--defer", action="store_true", help="Revisit after a week if still occurring")
    args = parser.parse_args()
    path = HOME / "handled.json"
    state = json.loads(path.read_text()) if path.exists() else {}
    if args.record is None and args.pr is None and not args.defer:
        entries = queue(fetch(), state, time.time())
        print(json.dumps({"pending": len(entries), "candidates": entries[:10]}))
        return
    if not re.fullmatch(r"[0-9a-f]{24}", args.record or "") or not (args.defer or (args.pr or 0) > 0):
        parser.error("Use --record KEY with --pr NUMBER or --defer")
    state[args.record] = {"pr": args.pr} if args.pr else {"defer_until": time.time() + 7 * 86400}
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(state))
    temporary.replace(path)


if __name__ == "__main__":
    main()
