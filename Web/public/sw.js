// Service worker for PWA installability, offline launch fallback, and Web Push notifications.
// Only caches /offline.html so Supabase auth, Realtime, and Vercel deploys always stay fresh.

const OFFLINE_CACHE = 'switchboard-offline-v1'
const OFFLINE_URL = '/offline.html'

self.addEventListener('install', (event) => {
  event.waitUntil(
    caches.open(OFFLINE_CACHE)
      .then((cache) => cache.add(new Request(OFFLINE_URL, { cache: 'reload' })))
      .catch(() => {}),
  )
})

self.addEventListener('activate', (event) => {
  event.waitUntil((async () => {
    const keys = await caches.keys().catch(() => [])
    await Promise.all(keys.filter((key) => key !== OFFLINE_CACHE).map((key) => caches.delete(key)))
    await self.clients.claim()
  })())
})

self.addEventListener('message', (event) => {
  if (event.data && event.data.type === 'switchboard:skip-waiting') {
    self.skipWaiting()
  }
})

self.addEventListener('fetch', (event) => {
  if (event.request.mode !== 'navigate') return
  event.respondWith(
    fetch(event.request).catch(async () => {
      const cached = await caches.match(OFFLINE_URL)
      if (cached) return cached
      return new Response(
        '<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Switchboard</title><body style="font-family:system-ui,sans-serif;display:grid;place-items:center;min-height:100vh;margin:0;padding:24px;text-align:center"><main><h1>Switchboard</h1><p>Offline. Reconnect and reload.</p><button onclick="location.reload()">Reload</button></main></body>',
        { status: 503, headers: { 'Content-Type': 'text/html; charset=utf-8' } },
      )
    }),
  )
})

function safeRelativeURL(value) {
  if (typeof value !== 'string' || !value.startsWith('/') || value.startsWith('//')) return '/'
  return value
}

self.addEventListener('push', (event) => {
  let payload = {}
  if (event.data) {
    try {
      payload = event.data.json() || {}
    } catch {
      try {
        payload = { body: event.data.text() }
      } catch {
        payload = {}
      }
    }
  }

  const title = typeof payload.title === 'string' && payload.title.trim() ? payload.title : 'Switchboard'
  const body = typeof payload.body === 'string' ? payload.body : ''
  const tag = typeof payload.tag === 'string' && payload.tag ? payload.tag : undefined
  const url = safeRelativeURL(payload.url)
  const badge = typeof payload.badge === 'number' && Number.isFinite(payload.badge) ? Math.max(0, Math.floor(payload.badge)) : null

  const tasks = [
    self.registration.showNotification(title, {
      body,
      tag,
      icon: '/icon-192.png',
      badge: '/icon-192.png',
      data: { url },
    }),
  ]

  if (badge !== null && self.navigator) {
    if (badge > 0 && typeof self.navigator.setAppBadge === 'function') {
      tasks.push(self.navigator.setAppBadge(badge).catch(() => {}))
    } else if (badge === 0 && typeof self.navigator.clearAppBadge === 'function') {
      tasks.push(self.navigator.clearAppBadge().catch(() => {}))
    }
  }

  event.waitUntil(Promise.all(tasks))
})

self.addEventListener('pushsubscriptionchange', (event) => {
  event.waitUntil((async () => {
    let subscription = event.newSubscription || null
    if (!subscription) {
      const key = event.oldSubscription && event.oldSubscription.options
        ? event.oldSubscription.options.applicationServerKey
        : null
      if (key && self.registration && self.registration.pushManager) {
        try {
          subscription = await self.registration.pushManager.subscribe({
            userVisibleOnly: true,
            applicationServerKey: key,
          })
        } catch {
          subscription = null
        }
      }
    }
    const windowClients = await self.clients.matchAll({ type: 'window', includeUncontrolled: true })
    for (const client of windowClients) {
      client.postMessage({
        type: 'switchboard:push-subscription-changed',
        hasSubscription: Boolean(subscription),
      })
    }
  })())
})

self.addEventListener('notificationclick', (event) => {
  event.notification.close()
  const target = safeRelativeURL(event.notification.data && event.notification.data.url)

  event.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then((windowClients) => {
      for (const client of windowClients) {
        if ('focus' in client) {
          client.postMessage({ type: 'switchboard:navigate', url: target })
          return client.focus()
        }
      }
      if (self.clients.openWindow) {
        return self.clients.openWindow(target)
      }
      return undefined
    }),
  )
})
