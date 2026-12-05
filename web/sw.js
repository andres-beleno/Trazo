// Trazo · service worker: permite instalar la app y abrirla aunque la señal sea mala.
// La página siempre se pide primero a la red (así llegan las actualizaciones); los datos nunca se guardan aquí.
const V = 'trazo-v1';
const BASE = ['/', '/index.html', '/config.js', '/asistente.jpg', '/favicon.svg', '/manifest.webmanifest', '/icons/icon-192.png', '/icons/icon-512.png'];
self.addEventListener('install', e => { e.waitUntil(caches.open(V).then(c => c.addAll(BASE)).catch(() => { })); self.skipWaiting(); });
self.addEventListener('activate', e => { e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== V).map(k => caches.delete(k)))).then(() => self.clients.claim())); });
self.addEventListener('fetch', e => {
  const r = e.request, u = new URL(r.url);
  if (r.method !== 'GET' || u.origin !== location.origin || u.pathname.endsWith('.mp4')) return;   // Supabase y videos van directo
  if (r.mode === 'navigate' || u.pathname === '/index.html' || u.pathname === '/config.js') {
    e.respondWith(fetch(r).then(res => { const c = res.clone(); caches.open(V).then(k => k.put(r, c)); return res; })
      .catch(() => caches.match(r).then(x => x || caches.match('/index.html'))));
    return;
  }
  e.respondWith(caches.match(r).then(x => { const net = fetch(r).then(res => { if (res.ok) { const c = res.clone(); caches.open(V).then(k => k.put(r, c)); } return res; }).catch(() => x); return x || net; }));
});
