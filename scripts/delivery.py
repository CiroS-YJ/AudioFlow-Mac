"""Local macOS delivery. Private identity data lives outside the repository."""
import base64
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import time


def require(value, message):
    if not value:
        raise SystemExit(message)


def run(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT).strip()


def info(app):
    return plistlib.loads((app / "Contents/Info.plist").read_bytes())


def digest(app):
    h = hashlib.sha256()
    for path in sorted(app.rglob("*")):
        require(not path.is_symlink(), "Unexpected symlink")
        if path.is_file():
            h.update(path.relative_to(app).as_posix().encode() + b"\0")
            h.update(hashlib.sha256(path.read_bytes()).digest())
    return h.hexdigest()


def requirement(app):
    return run("codesign", "-dr", "-", app).split("designated => ", 1)[1].strip()


def check(app, profile, scratch):
    props = info(app)
    require(props["CFBundleIdentifier"] == profile["bundle"], "Bundle ID changed")
    require(int(props["CFBundleVersion"]) >= profile["baseline"], "Below baseline")
    run("codesign", "--verify", "--deep", "--strict", "-R=" + profile["requirement"], app)
    details = run("codesign", "-dv", "--verbose=4", app).splitlines()
    require("TeamIdentifier=" + profile["team"] in details, "Wrong team")
    require("Identifier=" + profile["bundle"] in details, "Wrong signing identifier")
    with tempfile.TemporaryDirectory(dir=scratch) as folder:
        prefix = Path(folder) / "cert"
        run("codesign", "-d", "--extract-certificates=" + str(prefix), app)
        fingerprint = hashlib.sha1((Path(folder) / "cert0").read_bytes()).hexdigest().upper()
        require(fingerprint == profile["identity"], "Wrong leaf certificate")
    require(requirement(app) == profile["requirement"], "Designated requirement changed")
    return props


def compare(old, new, profile, scratch):
    check(old, profile, scratch)
    check(new, profile, scratch)
    for app, other in [(old,new), (new,old)]:
        run("codesign", "--verify", "--strict", "-R=" + requirement(other), app)
    print("PASS: Bundle ID, team, full leaf fingerprint, exact DR and reciprocal verification")


class Ledger:
    """GitHub Contents SHA compare-and-swap on a dedicated private ledger."""
    def __init__(self, repo):
        require(repo and re.fullmatch(r"[\w.-]+/[\w.-]+", repo), "Private ledger not configured")
        self.root = "repos/" + repo
        meta = json.loads(run("gh","api",self.root))
        require(meta["private"] and meta["full_name"] == repo, "Expected a private ledger repository")
        self.branch = meta["default_branch"]
        self.endpoint = self.root + "/contents/audioflow-macos.json"

    def read(self):
        listing = json.loads(run("gh","api",self.root + "/contents?ref=" + self.branch))
        if not any(entry["path"] == "audioflow-macos.json" for entry in listing):
            return None, {}
        blob = json.loads(run("gh","api",self.endpoint + "?ref=" + self.branch))
        return blob["sha"], json.loads(base64.b64decode(blob["content"]))

    def write(self, sha, data):
        content = base64.b64encode(json.dumps(data,sort_keys=True,indent=2).encode()).decode()
        body = dict(content=content,branch=self.branch,message="Update AudioFlow macOS build ledger")
        if sha:
            body["sha"] = sha
        proc = subprocess.run(["gh","api","-X","PUT",self.endpoint,"--input","-"],
                              input=json.dumps(body),text=True,capture_output=True)
        if proc.returncode and "HTTP 409" not in proc.stderr and "HTTP 422" not in proc.stderr:
            raise SystemExit("Ledger update failed; check remote state before retry")
        return proc.returncode == 0


def update(ledger, floor, source, seal=None):
    for attempt in range(8):
        sha, rows = ledger.read()
        if seal is None:
            number = str(max([floor] + [int(k) for k in rows]) + 1)
            entry = dict(source=source)
        else:
            number, checksum = seal
            require(rows.get(number) == dict(source=source), "Reservation missing or already sealed")
            entry = dict(source=source,sha256=checksum)
        rows[number] = entry
        if ledger.write(sha, rows):
            require(ledger.read()[1].get(number) == entry, "Ledger readback mismatch")
            return number
        time.sleep(0.05 * (attempt + 1))
    raise SystemExit("Ledger contention; no handoff")


def backup(app, dest, profile, scratch):
    folder = dest / ("Build" + info(app)["CFBundleVersion"] + ".zip")
    if not folder.exists():
        run("ditto","-c","-k","--keepParent",app,folder)
    with tempfile.TemporaryDirectory(dir=scratch) as tmp:
        run("ditto","-x","-k",folder,tmp)
        copy = Path(tmp) / app.name
        check(copy,profile,scratch)
        require(digest(copy) == digest(app), "Backup does not match installed app")


def swap(a,b):
    # Darwin renamex_np(RENAME_SWAP) leaves both bundles intact on error.
    lib = ctypes.CDLL(None,use_errno=True)
    if lib.renamex_np(os.fsencode(a),os.fsencode(b),2):
        raise OSError(ctypes.get_errno(),"Could not atomically exchange bundles")


def install(current, candidate, profile, scratch, ledger, source):
    compare(current,candidate,profile,scratch)
    n = info(candidate)["CFBundleVersion"]
    require(int(n) > int(info(current)["CFBundleVersion"]), "Refusing downgrade or duplicate")
    require(info(candidate)["SourceCommit"] == source, "Candidate source changed")
    expected = digest(candidate)
    require(ledger.read()[1].get(n) == dict(source=source,sha256=expected), "Missing remote seal")
    backup(current,profile["backups"],profile,scratch)
    with tempfile.TemporaryDirectory(dir=current.parent) as folder:
        staged = Path(folder) / current.name
        run("ditto",candidate,staged)
        require(digest(staged) == expected, "Copy mismatch")
        compare(current,staged,profile,scratch)
        check_running = subprocess.run(["pgrep","-x","AudioFlow"],stdout=subprocess.DEVNULL)
        require(check_running.returncode == 1, "Quit AudioFlow before replacing the app")
        swap(current,staged)
        try:
            check(current,profile,scratch)
            require(digest(current) == expected, "Installed package mismatch")
        except BaseException:
            swap(current,staged)
            raise
    print("Installed and verified",current,n)


def main(mode, path):
    require(mode in ("verify","build","install"), "Use verify, build or install")
    require(not run("git","status","--porcelain"), "Commit changes before building")
    source = run("git","rev-parse","HEAD")
    profile = json.loads(path.read_text())
    require(re.fullmatch("[0-9A-F]{40}",profile["identity"]), "Missing pinned certificate")
    require(re.fullmatch("[A-Za-z0-9.-]+",profile["bundle"]), "Invalid bundle identifier")
    current = Path(profile["install"])
    profile["backups"] = path.parent / "backups"
    baseline = profile["backups"] / ("Build%d.zip" % profile["baseline"])
    require(hashlib.sha256(baseline.read_bytes()).hexdigest() == profile["archive_sha256"],
            "Baseline archive mismatch")
    cache = Path(os.environ.get("run",Path.home()/"Library/Caches/AudioFlow")).resolve()
    cache.mkdir(parents=True,exist_ok=True)
    with (path.parent/"delivery.lock").open("a") as lock, tempfile.TemporaryDirectory(dir=cache) as tmp:
        fcntl.flock(lock,fcntl.LOCK_EX)
        scratch = Path(tmp)
        os.environ["run"] = str(scratch)
        old = check(current,profile,scratch)
        backup(current,profile["backups"],profile,scratch)
        floor = int(old["CFBundleVersion"])
        out = Path("Candidates") / ("delivery-" + source[:12])
        if mode == "verify":
            out = scratch / "verification"
            number = str(floor)  # Disposable signing probe, never installable by this workflow.
        else:
            ledger = Ledger(profile["ledger"])
            if mode == "install":
                return install(current,out/current.name,profile,scratch,ledger,source)
            require(not out.exists(), "Candidate already exists")
            number = update(ledger,floor,source)
        subprocess.run(["./build.sh","package",profile["bundle"],number,profile["identity"],out],check=True)
        app = out / current.name
        compare(current,app,profile,scratch)
        require(info(app)["CFBundleVersion"] == number and info(app)["SourceCommit"] == source,
                "Wrong build or source")
        require(run("git","rev-parse","HEAD") == source and not run("git","status","--porcelain"),
                "Source changed during packaging")
        if mode == "build":
            update(ledger,floor,source,(number,digest(app)))
            print("Sealed",number,source)
        else:
            print("Signing probe only; no allocation or installation")


if __name__ == "__main__":
    main(sys.argv[1],Path(sys.argv[2]))
