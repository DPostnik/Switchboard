// Service worker for PWA installability and Web Push notifications.
// Deliberately does not cache responses so Supabase auth, Realtime, and Vercel deploys stay fresh.

self.addEventListener('install', () => {
  self.skipWaiting()
})

self.addEventListener('activate', (event) => {
  event.waitUntil(self.clients.claim())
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
