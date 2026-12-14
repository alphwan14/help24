// Help24 Admin service worker.
//
// It exists so the console can be installed and so a phone with no signal
// sees a calm page instead of the browser's error. It caches NOTHING the
// console shows: admin data is private and always fetched fresh, and a cached
// page could outlive the session that was allowed to see it. Only the offline
// page itself is kept.

const CACHE = "h24-admin-shell-v1";
const OFFLINE_URL = "/offline.html";

self.addEventListener("install", (event) => {
  event.waitUntil(caches.open(CACHE).then((c) => c.add(new Request(OFFLINE_URL, { cache: "reload" }))));
  self.skipWaiting();
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches
      .keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim()),
  );
});

// Page loads go to the network as they always did. Only when the network
// itself fails is the offline page shown; everything else is untouched.
self.addEventListener("fetch", (event) => {
  if (event.request.mode !== "navigate") return;
  event.respondWith(
    fetch(event.request).catch(() => caches.open(CACHE).then((c) => c.match(OFFLINE_URL)).then((r) => r || Response.error())),
  );
});
