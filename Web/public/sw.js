// Minimal service worker for PWA installability and future Web Push.
// Deliberately does not cache responses so Supabase auth, Realtime, and Vercel deploys stay fresh.
self.addEventListener('install', () => {
  self.skipWaiting()
})

self.addEventListener('activate', (event) => {
  event.waitUntil(self.clients.claim())
})
