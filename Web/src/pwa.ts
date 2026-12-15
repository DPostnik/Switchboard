type ServiceWorkerRegistrar = {
  register: (scriptURL: string, options?: RegistrationOptions) => Promise<unknown>
}

export function registerServiceWorker(
  sw: ServiceWorkerRegistrar | undefined = typeof navigator !== 'undefined' ? navigator.serviceWorker : undefined,
  win: Pick<Window, 'addEventListener'> | undefined = typeof window !== 'undefined' ? window : undefined,
  readyState: DocumentReadyState | undefined = typeof document !== 'undefined' ? document.readyState : undefined,
): void {
  if (!sw) return
  const run = () => {
    void sw.register('/sw.js', { scope: '/' }).catch(() => {})
  }
  if (!win || readyState === 'complete') {
    run()
    return
  }
  win.addEventListener('load', run, { once: true })
}
