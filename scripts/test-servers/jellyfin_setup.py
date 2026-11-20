#!/usr/bin/env python3
"""Complete the Jellyfin first-run wizard over HTTP and create the FreeFuse test libraries.

Idempotent: if the wizard is already done it only (re)checks the libraries.
stdlib only; run as:  python3 -I jellyfin_setup.py [base_url]
"""
import json
import sys
import time
import urllib.error
import urllib.request

BASE = (sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8096").rstrip("/")
USER = "ffuser"
PASSWORD = "ffpass"
AUTH = 'MediaBrowser Client="FreeFuseSetup", Device="script", DeviceId="freefuse-setup", Version="1.0"'
LIBRARIES = [("Movies", "movies", "/media/Movies"), ("TV Shows", "tvshows", "/media/TV Shows")]


def call(method, path, body=None, token=None, timeout=30):
    value = AUTH + (f', Token="{token}"' if token else "")
    # Jellyfin ≥ 10.11 ignores the legacy X-Emby-Authorization header by default; send both.
    headers = {"Accept": "application/json", "Authorization": value, "X-Emby-Authorization": value}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(BASE + path, data=data, method=method, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        raw = r.read()
        return json.loads(raw) if raw.strip() else None


def wait_up(seconds=180):
    deadline = time.time() + seconds
    while time.time() < deadline:
        try:
            info = call("GET", "/System/Info/Public", timeout=5)
            if info and info.get("Id"):
                return info
        except Exception:
            pass
        time.sleep(2)
    sys.exit("Jellyfin did not come up on " + BASE)


def run_wizard():
    # Some versions need a few retries right after start while the startup controller initialises.
    for attempt in range(30):
        try:
            call("POST", "/Startup/Configuration",
                 {"UICulture": "en-US", "MetadataCountryCode": "US", "PreferredMetadataLanguage": "en"})
            call("GET", "/Startup/User")
            call("POST", "/Startup/User", {"Name": USER, "Password": PASSWORD})
            try:
                call("POST", "/Startup/RemoteAccess", {"EnableRemoteAccess": True, "EnableAutomaticPortMapping": False})
            except urllib.error.HTTPError as e:
                print("  (RemoteAccess step skipped:", e.code, ")")
            call("POST", "/Startup/Complete")
            return
        except urllib.error.HTTPError as e:
            print(f"  wizard step failed ({e.code}), retrying…")
            time.sleep(2)
    sys.exit("could not complete the startup wizard")


def login():
    for _ in range(30):
        try:
            r = call("POST", "/Users/AuthenticateByName", {"Username": USER, "Pw": PASSWORD})
            return r["AccessToken"], r["User"]["Id"]
        except urllib.error.HTTPError:
            time.sleep(2)
    sys.exit("login as test user failed")


def ensure_libraries(token):
    existing = {f["Name"] for f in (call("GET", "/Library/VirtualFolders", token=token) or [])}
    for name, ctype, path in LIBRARIES:
        if name in existing:
            continue
        print(f"  adding library {name} → {path}")
        from urllib.parse import quote
        q = f"?name={quote(name)}&collectionType={ctype}&paths={quote(path)}&refreshLibrary=false"
        options = {"LibraryOptions": {
            "EnableRealtimeMonitor": False,
            "EnableInternetProviders": False,
            "SaveLocalMetadata": False,
            "PathInfos": [{"Path": path}],
            "MetadataSavers": [],
            "TypeOptions": [],
        }}
        call("POST", "/Library/VirtualFolders" + q, options, token=token)
    call("POST", "/Library/Refresh", token=token)


def tune_server(token):
    """The samples are ~20 s long; Jellyfin by default only keeps resume points for items ≥ 300 s."""
    cfg = call("GET", "/System/Configuration", token=token)
    want = {"MinResumeDurationSeconds": 1, "MinResumePct": 1, "MaxResumePct": 95}
    if any(cfg.get(k) != v for k, v in want.items()):
        cfg.update(want)
        call("POST", "/System/Configuration", cfg, token=token)
        print("  server configuration: resume thresholds lowered for short samples")


def wait_scanned(token, user_id, want=9, seconds=240):  # 4 movies + 5 episodes in Samples/
    deadline = time.time() + seconds
    n = 0
    while time.time() < deadline:
        try:
            r = call("GET", f"/Items?userId={user_id}&Recursive=true&IncludeItemTypes=Movie,Episode&Limit=0",
                     token=token)
            n = r.get("TotalRecordCount", 0)
            if n >= want:
                return n
        except urllib.error.HTTPError:
            pass
        time.sleep(3)
    print(f"  warning: only {n} items indexed after {seconds}s")
    return n


def main():
    info = wait_up()
    print(f"Jellyfin {info.get('Version')} at {BASE} (wizard done: {info.get('StartupWizardCompleted')})")
    if not info.get("StartupWizardCompleted"):
        run_wizard()
        print("  wizard completed")
    token, uid = login()
    tune_server(token)
    ensure_libraries(token)
    n = wait_scanned(token, uid)
    print(f"  {n} movies/episodes indexed; test login {USER} / {PASSWORD}")


if __name__ == "__main__":
    main()
