import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { describe, expect, it } from 'vitest'
import { base64URLToUint8Array, isIOSNonStandalone, uint8ArrayToBase64URL } from './webPush'

describe('webPush', () => {
  it('round-trips base64url bytes cleanly', () => {
    const sample = new Uint8Array([0, 1, 2, 251, 252, 253, 254, 255])
    const encoded = uint8ArrayToBase64URL(sample)
    expect(encoded).not.toMatch(/[+/=]/)
    expect(Array.from(base64URLToUint8Array(encoded))).toEqual(Array.from(sample))
  })

  it('requires standalone installation only on iOS outside standalone mode', () => {
    const iphoneUA = 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15'
    const macUA = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_0) AppleWebKit/537.36 Chrome/130.0.0.0'
    expect(isIOSNonStandalone(iphoneUA, false)).toBe(true)
    expect(isIOSNonStandalone(iphoneUA, true)).toBe(false)
    expect(isIOSNonStandalone(macUA, false)).toBe(false)
  })

  it('ships push and notificationclick handlers in sw.js', () => {
    const sw = readFileSync(resolve(__dirname, '../../public/sw.js'), 'utf8')
    expect(sw).toContain("addEventListener('push'")
    expect(sw).toContain('showNotification')
    expect(sw).toContain("addEventListener('notificationclick'")
    expect(sw).toContain('switchboard:navigate')
  })
})
