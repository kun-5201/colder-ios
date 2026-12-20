import gh_colder as g, hashlib, base64, sys
s, ref = g.gh("GET", f"/repos/{g.OWNER}/{g.REPO}/git/ref/heads/{g.BRANCH}")
head = ref["object"]["sha"]
s, rtree = g.gh("GET", f"/repos/{g.OWNER}/{g.REPO}/git/trees/{head}?recursive=1")
remote = {t["path"]: t["sha"] for t in rtree["tree"] if t["type"]=="blob"}
entries=[]; changed=[]
for path, local in g.local_files():
    data=open(local,'rb').read()
    sha=hashlib.sha1(b"blob %d\0"%len(data)+data).hexdigest()
    if remote.get(path)!=sha:
        s, blob = g.gh("POST", f"/repos/{g.OWNER}/{g.REPO}/git/blobs",
                       {"content": base64.b64encode(data).decode(), "encoding":"base64"})
        assert s in (200,201), blob
        entries.append({"path":path,"mode":"100644","type":"blob","sha":blob["sha"]})
        changed.append(path)
print("changed", len(changed)); [print(" ",c) for c in changed]
if not entries: print("nothing"); sys.exit()
s, hc = g.gh("GET", f"/repos/{g.OWNER}/{g.REPO}/git/commits/{head}")
s, tree = g.gh("POST", f"/repos/{g.OWNER}/{g.REPO}/git/trees", {"base_tree":hc["tree"]["sha"],"tree":entries})
s, commit = g.gh("POST", f"/repos/{g.OWNER}/{g.REPO}/git/commits",
                 {"message":sys.argv[1],"tree":tree["sha"],"parents":[head]})
s, r = g.gh("PATCH", f"/repos/{g.OWNER}/{g.REPO}/git/refs/heads/{g.BRANCH}", {"sha":commit["sha"],"force":False})
print("commit", commit["sha"], s)
