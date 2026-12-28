// @vitest-environment happy-dom
import { beforeEach, describe, expect, it } from 'vitest'
import { remarqEnabled } from './remarq'

describe('remarqEnabled', () => {
  beforeEach(() => localStorage.clear())

  it('is off by default and for unknown values', () => {
    expect(remarqEnabled('')).toBe(false)
    expect(remarqEnabled('?remarq=yes')).toBe(false)
  })

  it('stays on after `?remarq=1` until `?remarq=0`', () => {
    expect(remarqEnabled('?remarq=1')).toBe(true)
    expect(remarqEnabled('')).toBe(true)
    expect(remarqEnabled('?remarq=0')).toBe(false)
    expect(remarqEnabled('')).toBe(false)
  })
})
