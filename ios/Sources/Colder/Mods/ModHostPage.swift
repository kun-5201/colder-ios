import Foundation

/// 模组宿主页（colder-mod://host/index.html）：实现 Folium 协议面。
/// mode=bg 加载全部启用模组；mode=stage&mod=<id> 只挂该模组的
/// visualizer 到全屏容器。模组清单由原生经 colder-mod://mods/
/// installed.json 供（原生把启用清单写到 mods 目录旁？——改走桥：
/// 页面先向原生要清单，原生在 ready 前注入 __colderMods）。
/// 实际取法：页面 fetch 同 scheme 的 /__installed.json，由 scheme
/// handler 现场生成（见 ModSchemeHandler 扩展在下方 Swift 侧）。
enum ModHostPage {
    static var html: String { page }
    private static let page = #"""
<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<style>html,body{margin:0;padding:0;width:100%;height:100%;overflow:hidden;background:transparent}
#stage{position:absolute;inset:0}</style></head>
<body><div id="stage"></div>
<script type="module">
const params = new URLSearchParams(location.search);
const mode = params.get('mode') || 'bg';
const stageModId = params.get('mod') || '';
const bridge = (msg) => { try { window.webkit.messageHandlers.colderMod.postMessage(msg); } catch(e){} };

let state = { song:{}, coverUrl:'', lines:[], lineIndex:-1, time:0, duration:0, playing:false };
const stateListeners = new Set();
window.__colderState = (s) => { state = s; stateListeners.forEach(f => { try{f(s)}catch(e){} }); };

const netPending = new Map();
window.__colderNetResult = (r) => {
  const p = netPending.get(r.id); if (!p) return; netPending.delete(r.id);
  if (r.error) p.reject(new Error(r.error));
  else p.resolve({ status:r.status, ok:r.status>=200&&r.status<300, text:async()=>r.text||'',
                   json:async()=>JSON.parse(r.text||'null') });
};
let netSeq = 0;
function nativeFetch(mod, url, opts={}) {
  return new Promise((resolve, reject) => {
    const id = 'n' + (++netSeq);
    netPending.set(id, {resolve, reject});
    bridge({type:'net', mod, id, url:String(url), method:opts.method||'GET',
            headers:opts.headers||{}, body: typeof opts.body==='string'?opts.body:undefined});
    setTimeout(()=>{ if(netPending.delete(id)) reject(new Error('net timeout')); }, 30000);
  });
}

const registries = {};
const sources = {};
const report = {};
function registry(name) {
  if (!registries[name]) registries[name] = { items:{}, register(def){
    if (def && def.id) this.items[def.id] = def; return def; } };
  return registries[name];
}
const labelText = (v) => typeof v==='string' ? v : (v && (v['zh-CN']||v.en)) || '';

function makeFolium(mod) {
  const perms = new Set(mod.permissions || []);
  const need = (p) => { if (!perms.has(p)) throw new Error('模组未声明权限 ' + p); };
  const storagePrefix = 'colder-mod:' + mod.id + ':';
  return {
    host: { folia:'0.8.4', colder:true, folium:{ major:1, minor:10 } },
    mod: { id: mod.id, version: mod.version },
    log: { info:(m)=>bridge({type:'log',mod:mod.id,message:String(m)}),
           warn:(m)=>bridge({type:'log',mod:mod.id,message:'WARN '+String(m)}),
           error:(m)=>bridge({type:'log',mod:mod.id,message:'ERROR '+String(m)}) },
    i18n: { key:(k)=>k, text:(k)=>k, t:(k)=>k },
    theme: { accentColor:'#5f7cff', get:()=>({accentColor:'#5f7cff'}) },
    registries: new Proxy({}, { get:(_,name)=>registry(String(name)) }),
    sources: {
      register(def){ if (def && def.id) { sources[def.id]=def; } return def; },
      error:(code,message,opts)=>{ const e=new Error(message||code); e.code=code; if(opts&&opts.cause)e.cause=opts.cause; return e; },
    },
    playback: {
      play:()=>{need('playback.control');bridge({type:'playback',mod:mod.id,action:'play'})},
      pause:()=>{need('playback.control');bridge({type:'playback',mod:mod.id,action:'pause'})},
      toggle:()=>{need('playback.control');bridge({type:'playback',mod:mod.id,action:'toggle'})},
      next:()=>{need('playback.control');bridge({type:'playback',mod:mod.id,action:'next'})},
      previous:()=>{need('playback.control');bridge({type:'playback',mod:mod.id,action:'previous'})},
      getState:()=>({ playing:state.playing, time:state.time, duration:state.duration, song:state.song }),
    },
    storage: {
      get:(k)=>{ const v=localStorage.getItem(storagePrefix+k); try{return v===null?null:JSON.parse(v)}catch(e){return v} },
      set:(k,v)=>localStorage.setItem(storagePrefix+k, JSON.stringify(v)),
      remove:(k)=>localStorage.removeItem(storagePrefix+k),
    },
    secrets: {
      get:(k)=>{ const v=localStorage.getItem(storagePrefix+'secret:'+k); return v; },
      set:(k,v)=>localStorage.setItem(storagePrefix+'secret:'+k, String(v)),
    },
    net: { fetch:(url,opts)=>nativeFetch(mod.id,url,opts) },
    fetch: (url,opts)=>nativeFetch(mod.id,url,opts),
    rpc: { call: async()=>{ throw new Error('main 入口在 iOS 宿主不可用（无桌面主进程）'); } },
    events: { on:(name,fn)=>{ const f=(s)=>fn(s); stateListeners.add(f); return ()=>stateListeners.delete(f); } },
  };
}

window.__colderCallSource = async (sourceId, method, params) => {
  const def = sources[sourceId];
  if (!def) throw new Error('音源模组未注册: ' + sourceId);
  const fn = def[method] || (def.capabilities && def.capabilities[method]) ||
             (def.methods && def.methods[method]);
  if (typeof fn !== 'function') throw new Error('音源模组没有方法 ' + method);
  // 能力方法签名两种都试：(params) 与解构常用形参
  try { return await fn.call(def, params); }
  catch(e) {
    if (params && params.song) return await fn.call(def, params.song, params);
    if (params && params.query) return await fn.call(def, params.query, params);
    throw e;
  }
};

function stageCtx(mod, settingsDef) {
  const defaults = {};
  (settingsDef||[]).forEach(s=>{ if(s&&s.key) defaults[s.key]=s.defaultValue; });
  let saved = {};
  try { saved = JSON.parse(localStorage.getItem('colder-mod-settings:'+mod.id)||'{}'); } catch(e){}
  const changeCbs = new Set(), timeCbs = new Set(), resizeCbs = new Set();
  let lastSongId = '', lastLine = -2;
  stateListeners.add((s)=>{
    const sid = (s.song&&s.song.id)||'';
    if (sid !== lastSongId) { lastSongId = sid; changeCbs.forEach(f=>{try{f()}catch(e){}}); }
    if (s.lineIndex !== lastLine) { lastLine = s.lineIndex; }
    timeCbs.forEach(f=>{try{f(s.time)}catch(e){}});
  });
  window.addEventListener('resize', ()=>resizeCbs.forEach(f=>{
    try{f({width:innerWidth,height:innerHeight})}catch(e){} }));
  return {
    get lines(){ return state.lines||[]; },
    get song(){ return state.song||{}; },
    staticMode:false, staticLineIndex:null,
    getLineIndex:()=>state.lineIndex,
    getTime:()=>state.time, getLyricTime:()=>state.time,
    isPlaying:()=>state.playing,
    getCoverUrl:()=>state.coverUrl||'',
    getTheme:()=>({ accentColor:'#5f7cff' }),
    getDisplay:()=>({ fontSize:28, lineHeight:1.4 }),
    getSettings:()=>Object.assign({}, defaults, saved),
    onChange:(fn)=>{ changeCbs.add(fn); return ()=>changeCbs.delete(fn); },
    onLyricTime:(fn)=>{ timeCbs.add(fn); return ()=>timeCbs.delete(fn); },
    onResize:(fn)=>{ resizeCbs.add(fn);
      setTimeout(()=>{try{fn({width:innerWidth,height:innerHeight})}catch(e){}},0);
      return ()=>resizeCbs.delete(fn); },
  };
}

async function loadMod(mod) {
  const url = 'colder-mod://mods/' + mod.id + '/' + mod.client;
  const m = await import(url);
  const activate = m.default || m.activate;
  if (typeof activate !== 'function') throw new Error('入口没有导出 activate');
  await activate(makeFolium(mod));
}

async function main() {
  let mods = [];
  try {
    const r = await fetch('colder-mod://host/__installed.json');
    mods = await r.json();
  } catch(e) { bridge({type:'log',mod:'host',message:'清单拉取失败 '+e.message}); }
  const targets = mode === 'stage' ? mods.filter(m=>m.id===stageModId) : mods;
  for (const mod of targets) {
    try { await loadMod(mod); report[mod.id]='ok'; }
    catch(e) { report[mod.id]='fail: '+e.message;
      bridge({type:'log',mod:mod.id,message:'加载失败 '+e.message}); }
  }
  if (mode === 'stage') {
    const viz = registry('visualizers').items;
    const first = Object.values(viz)[0];
    const mod = targets[0];
    if (first && typeof first.mount === 'function' && mod) {
      try {
        const dispose = first.mount(document.getElementById('stage'),
                                    stageCtx(mod, first.settings));
        bridge({type:'log',mod:mod.id,message:'舞台动画已挂载 '+(labelText(first.label)||first.id)});
      } catch(e) {
        bridge({type:'log',mod:mod.id,message:'舞台挂载失败 '+e.message});
      }
    } else {
      bridge({type:'log',mod:stageModId,message:'该模组没有注册歌词动画（visualizers）'});
    }
  }
  bridge({ type:'ready', sources:Object.keys(sources),
           visualizers:Object.keys(registry('visualizers').items), report });
}
main();
</script></body></html>
"""#
}
