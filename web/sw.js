// Trazo · service worker: permite instalar la app y abrirla aunque la señal sea mala.
// La página siempre se pide primero a la red (así llegan las actualizaciones); los datos nunca se guardan aquí.
const V = 'trazo-v2';
// rutas relativas: funciona igual en la raíz del dominio (Netlify) o en una subcarpeta (GitHub Pages)
const BASE = ['./', 'index.html', 'config.js', 'favicon.svg', 'manifest.webmanifest', 'icons/icon-192.png', 'icons/icon-512.png'];
const INDEX = new URL('index.html', self.registration.scope).href;
self.addEventListener('install', e => { e.waitUntil(caches.open(V).then(c => c.addAll(BASE)).catch(() => { })); self.skipWaiting(); });
self.addEventListener('activate', e => { e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== V).map(k => caches.delete(k)))).then(() => self.clients.claim())); });
self.addEventListener('fetch', e => {
  const r = e.request, u = new URL(r.url);
  if (r.method !== 'GET' || u.origin !== location.origin || u.pathname.endsWith('.mp4')) return;   // Supabase y videos van directo
  if (r.mode === 'navigate' || u.pathname.endsWith('/index.html') || u.pathname.endsWith('/config.js')) {
    e.respondWith(fetch(r).then(res => { const c = res.clone(); caches.open(V).then(k => k.put(r, c)); return res; })
      .catch(() => caches.match(r).then(x => x || caches.match(INDEX))));
    return;
  }
  e.respondWith(caches.match(r).then(x => { const net = fetch(r).then(res => { if (res.ok) { const c = res.clone(); caches.open(V).then(k => k.put(r, c)); } return res; }).catch(() => x); return x || net; }));
});
