#!/usr/bin/env python3
"""kun-5201/colder-ios: colder v1.0.0. Private repo (source held until user says push public).
PAT never appears in this file; auth via dynamic_credentials surrogate.
Usage:
  gh_colder.py verify        # GET /user + GET repo
  gh_colder.py create        # create private repo
  gh_colder.py push          # push whole ~/workspace/colder-ios tree (minus skips) as one commit on main
  gh_colder.py runs          # list recent workflow runs
  gh_colder.py run <id>      # GET one workflow run
  gh_colder.py artifacts <run_id>  # list artifacts of a run
  gh_colder.py dispatch      # trigger build-unsigned-ipa workflow
"""
import base64, json, os, sys, time, urllib.request, urllib.error
sys.path.insert(0, "/opt/muse/skills/custom-connector-setup/bin")
from dynamic_credentials import add_surrogate_to_request

API = "https://api.github.com"
OWNER, REPO, BRANCH = "kun-5201", "colder-ios", "main"
WORKDIR = "/home/hatch/workspace/colder-ios"
SKIP_DIRS = {".git", ".build", "dist", "Payload", "cnb-wallpapers", "cnb-portrait", "cnb-splash"}
SKIP_FILES = {"colder-launch.mp4", "mockup.png", "mockup.html", "media-generation-colder-home-mockup-3perrow-0-514cf92b-9086-4626-b65f-abc28f53109b.webp", "media-generation-colder-home-mockup-3perrow-1797002231.json"}

def gh(method, path, body=None):
    url = API + path
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Accept", "application/vnd.github+json")
    req.add_header("X-GitHub-Api-Version", "2022-11-28")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    add_surrogate_to_request(req, "custom.github", allowed_hosts=["api.github.com"])
    try:
        with urllib.request.build_opener().open(req, timeout=60) as r:
            return r.status, json.loads(r.read().decode() or "{}")
    except urllib.error.HTTPError as e:
        t = e.read().decode(errors="replace")
        try:
            return e.code, json.loads(t or "{}")
        except Exception:
            return e.code, {"message": t[:500]}

def local_files():
    out = []
    for root, dirs, files in os.walk(WORKDIR):
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
        for f in files:
            if f in SKIP_FILES or f.endswith(".pyc"):
                continue
            full = os.path.join(root, f)
            rel = os.path.relpath(full, WORKDIR)
            out.append((rel, full))
    return sorted(out)

def create():
    s, d = gh("POST", "/user/repos", {"name": REPO, "private": True,
        "description": "colder 音乐 App：网易/QQ/酷狗/汽水/波点 + 落雪自定义源（私有，源码待用户说推再公开）",
        "auto_init": False})
    print("create:", s, d.get("full_name") or d.get("message"))
    for _ in range(12):
        s, r = gh("GET", f"/repos/{OWNER}/{REPO}")
        if s == 200:
            print("repo ready:", r.get("full_name"), "private:", r.get("private"))
            return
        time.sleep(5)
    raise RuntimeError("repo not ready")

def first_commit():
    """空仓库调 git/blobs 会 409（Git Repository is empty），先用 contents API 落第一笔提交。"""
    with open(os.path.join(WORKDIR, "README.md"), "rb") as f:
        content = base64.b64encode(f.read()).decode()
    s, d = gh("PUT", f"/repos/{OWNER}/{REPO}/contents/README.md",
              {"message": "colder v1.0.0: init", "content": content, "branch": BRANCH})
    print("first commit:", s, d.get("commit", {}).get("sha") or d.get("message"))
    assert s in (200, 201), d

def push(message):
    files = local_files()
    print(f"{len(files)} files")
    entries = []
    for repo_path, local in files:
        with open(local, "rb") as f:
            content = base64.b64encode(f.read()).decode()
        s, blob = gh("POST", f"/repos/{OWNER}/{REPO}/git/blobs", {"content": content, "encoding": "base64"})
        assert s in (200, 201), blob
        entries.append({"path": repo_path, "mode": "100644", "type": "blob", "sha": blob["sha"]})
    s, ref = gh("GET", f"/repos/{OWNER}/{REPO}/git/ref/heads/{BRANCH}")
    if s == 404:
        _, tree = gh("POST", f"/repos/{OWNER}/{REPO}/git/trees", {"tree": entries})
        _, commit = gh("POST", f"/repos/{OWNER}/{REPO}/git/commits", {"message": message, "tree": tree["sha"], "parents": []})
        gh("POST", f"/repos/{OWNER}/{REPO}/git/refs", {"ref": f"refs/heads/{BRANCH}", "sha": commit["sha"]})
    else:
        head = ref["object"]["sha"]
        _, hc = gh("GET", f"/repos/{OWNER}/{REPO}/git/commits/{head}")
        # 删除远程有、本地无的文件
        _, rtree = gh("GET", f"/repos/{OWNER}/{REPO}/git/trees/{head}?recursive=1")
        remote_paths = {t["path"] for t in rtree.get("tree", []) if t["type"] == "blob"}
        local_paths = {p for p, _ in files}
        for gone in sorted(remote_paths - local_paths):
            entries.append({"path": gone, "mode": "100644", "type": "blob", "sha": None})
            print(" delete", gone)
        _, tree = gh("POST", f"/repos/{OWNER}/{REPO}/git/trees", {"base_tree": hc["tree"]["sha"], "tree": entries})
        _, commit = gh("POST", f"/repos/{OWNER}/{REPO}/git/commits", {"message": message, "tree": tree["sha"], "parents": [head]})
        gh("PATCH", f"/repos/{OWNER}/{REPO}/git/refs/heads/{BRANCH}", {"sha": commit["sha"], "force": False})
    print("commit:", commit["sha"], f"https://github.com/{OWNER}/{REPO}/commit/{commit['sha']}")

if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "verify":
        s, u = gh("GET", "/user")
        print("user:", s, u.get("login"))
        s, r = gh("GET", f"/repos/{OWNER}/{REPO}")
        print("repo:", s, r.get("full_name"), r.get("private"), r.get("html_url") or r.get("message"))
    elif cmd == "create":
        create()
    elif cmd == "first-commit":
        first_commit()
    elif cmd == "push":
        push(sys.argv[2] if len(sys.argv) > 2 else "colder v1.0.0")
    elif cmd == "runs":
        s, d = gh("GET", f"/repos/{OWNER}/{REPO}/actions/runs?per_page=10")
        print("runs:", s)
        for r in d.get("workflow_runs", []):
            print(r["id"], r["status"], r.get("conclusion"), r["head_sha"][:8], r["created_at"], r["name"])
    elif cmd == "run":
        s, d = gh("GET", f"/repos/{OWNER}/{REPO}/actions/runs/{sys.argv[2]}")
        print("run:", s, d.get("status"), d.get("conclusion"), d.get("html_url"))
    elif cmd == "artifacts":
        s, d = gh("GET", f"/repos/{OWNER}/{REPO}/actions/runs/{sys.argv[2]}/artifacts")
        print("artifacts:", s)
        for a in d.get("artifacts", []):
            print(a["id"], a["name"], a["size_in_bytes"], a.get("expired"))
    elif cmd == "dispatch":
        s, d = gh("POST", f"/repos/{OWNER}/{REPO}/actions/workflows/build-unsigned-ipa.yml/dispatches",
                  {"ref": BRANCH})
        print("dispatch:", s, d.get("message") or "ok")
