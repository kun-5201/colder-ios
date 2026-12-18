import json, os, subprocess, urllib.request, urllib.parse
from concurrent.futures import ThreadPoolExecutor
m=json.load(open('/home/hatch/workspace/colder-ios/cnb-wallpapers/manifest.json'))
items=m['items']
sel=[]
for cat,want in [(0,8),(1,2),(2,2)]:
    pool=[i for i in items if i['cat']==cat and i['width']>=3840]
    sel+=pool[:want]
print('selected',len(sel),flush=True)
outdir='/home/hatch/workspace/colder-ios/cnb-splash'
def build(args):
    i,it=args
    name=f"s{i+1:03d}"
    orig=f"/tmp/{name}_orig.mp4"
    dest=os.path.join(outdir,name+".mp4")
    poster=os.path.join(outdir,name+".jpg")
    if not (os.path.exists(dest) and os.path.getsize(dest)>500_000):
        url=urllib.parse.quote(it['original'],safe=':/?&=%')
        req=urllib.request.Request(url,headers={"User-Agent":"Mozilla/5.0","Referer":"https://www.looksets.com/"})
        with urllib.request.urlopen(req,timeout=180) as r, open(orig,'wb') as f:
            while True:
                c=r.read(1<<16)
                if not c: break
                f.write(c)
        subprocess.run(['ffmpeg','-v','error','-i',orig,'-vf','scale=3840:2160',
                        '-c:v','libx264','-preset','superfast','-crf','25','-maxrate','10M','-bufsize','20M','-an',
                        '-movflags','+faststart','-y',dest+'.tmp.mp4'],check=True)
        os.rename(dest+'.tmp.mp4',dest)
        subprocess.run(['ffmpeg','-v','error','-ss','1','-i',dest,'-frames:v','1',
                        '-vf','scale=1280:-2','-q:v','3','-y',poster],check=True)
        os.remove(orig)
    return name, os.path.getsize(dest), os.path.getsize(poster)
with ThreadPoolExecutor(max_workers=3) as ex:
    for r in ex.map(build,enumerate(sel)):
        print(r,flush=True)
manifest={"version":1,"items":[
    {"slug":it['slug'],"width":3840,"height":2160,"cat":it['cat'],
     "file":f"s{i+1:03d}.mp4","poster":f"s{i+1:03d}.jpg",
     "original":it['original'],
     "size":os.path.getsize(os.path.join(outdir,f"s{i+1:03d}.mp4"))}
    for i,it in enumerate(sel)]}
json.dump(manifest,open(os.path.join(outdir,'manifest.json'),'w'))
print('total MB',round(sum(i['size'] for i in manifest['items'])/1048576,1))
