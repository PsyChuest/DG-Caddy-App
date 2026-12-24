// Keeps the app opening with weak signal on the course: network first, cached copy as fallback.
const C='dgcaddy-v68',SHELL=['./','index.html','manifest.webmanifest','icon-192.png','icon-512.png','icon-180.png','supabase.js','qr.js'];
self.addEventListener('install',e=>{e.waitUntil(caches.open(C).then(c=>c.addAll(SHELL.map(u=>new Request(u,{cache:'no-cache'})))));self.skipWaiting()});
self.addEventListener('activate',e=>{e.waitUntil(caches.keys().then(ks=>Promise.all(ks.filter(k=>k!==C).map(k=>caches.delete(k)))));self.clients.claim()});
self.addEventListener('fetch',e=>{const u=new URL(e.request.url);if(e.request.method!=='GET')return;
const same=u.origin===location.origin,lib=/cdnjs\.cloudflare\.com|cdn\.jsdelivr\.net|fonts\.(googleapis|gstatic)\.com/.test(u.host);
// map photos are never stored by the app (Esri's terms); the browser's own cache follows Esri's headers
if(!same&&!lib)return;
// no-cache: ask the site if the app changed, or phones keep an old copy for 10 minutes after an update
e.respondWith((same?fetch(e.request,{cache:'no-cache'}):fetch(e.request)).then(r=>{if(r.ok){const cp=r.clone();caches.open(C).then(c=>c.put(e.request,cp))}return r}).catch(()=>caches.match(e.request)))});
