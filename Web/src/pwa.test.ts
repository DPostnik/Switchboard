import { existsSync, readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { describe, expect, it, vi } from 'vitest'
import { registerServiceWorker } from './pwa'

const webRoot = resolve(__dirname, '..')
const publicDir = resolve(webRoot, 'public')

describe('pwa', () => {
  it('ships a valid standalone manifest with existing icon assets', () => {
    const manifestPath = resolve(publicDir, 'manifest.webmanifest')
    const manifest = JSON.parse(readFileSync(manifestPath, 'utf8')) as {
      name: string
      short_name: string
      start_url: string
      display: string
      icons: Array<{ src: string; sizes: string; type: string; purpose?: string }>
    }

    expect(manifest.name).toBe('Switchboard')
    expect(manifest.short_name).toBe('Switchboard')
    expect(manifest.start_url).toBe('/')
    expect(manifest.display).toBe('standalone')
    expect(manifest.icons.length).toBeGreaterThanOrEqual(2)
    for (const icon of manifest.icons) {
      expect(icon.src.startsWith('/')).toBe(true)
      expect(existsSync(resolve(publicDir, icon.src.slice(1)))).toBe(true)
    }
  })

  it('links the manifest, apple-touch-icon, and ships sw.js', () => {
    const html = readFileSync(resolve(webRoot, 'index.html'), 'utf8')
    expect(html).toContain('rel="manifest" href="/manifest.webmanifest"')
    expect(html).toContain('rel="apple-touch-icon" sizes="180x180" href="/apple-touch-icon.png"')
    expect(existsSync(resolve(publicDir, 'apple-touch-icon.png'))).toBe(true)
    expect(existsSync(resolve(publicDir, 'sw.js'))).toBe(true)
  })

  it('registers /sw.js immediately when loaded, defers on load, and ignores failures', async () => {
    const register = vi.fn().mockResolvedValue(undefined)
    registerServiceWorker({ register }, undefined, 'complete')
    expect(register).toHaveBeenCalledWith('/sw.js', { scope: '/' })

    const deferred = vi.fn().mockRejectedValue(new Error('blocked'))
    let onLoad: (() => void) | undefined
    const addEventListener = vi.fn((event: string, listener: EventListenerOrEventListenerObject) => {
      if (event === 'load' && typeof listener === 'function') onLoad = listener as () => void
    })
    registerServiceWorker(
      { register: deferred },
      { addEventListener: addEventListener as unknown as Window['addEventListener'] },
      'loading',
    )
    expect(deferred).not.toHaveBeenCalled()
    expect(onLoad).toBeTypeOf('function')
    onLoad?.()
    await Promise.resolve()
    expect(deferred).toHaveBeenCalledWith('/sw.js', { scope: '/' })

    expect(() => registerServiceWorker(undefined)).not.toThrow()
  })
})
