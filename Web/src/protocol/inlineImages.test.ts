import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { setLanguage } from '../i18n'
import { dropImageMarkers, imageMarker, insertImageMarkers, removeImageMarker } from './inlineImages'

describe('photo markers in the text', () => {
  beforeEach(() => setLanguage('en'))
  afterEach(() => setLanguage('en'))

  it('follows the interface language', () => {
    expect(imageMarker(2)).toBe('[Image 2]')
    setLanguage('ru')
    expect(imageMarker(2)).toBe('[Фото 2]')
  })

  it('inserts at the caret with a space on both sides', () => {
    expect(insertImageMarkers('', 0, [1])).toEqual({ text: '[Image 1] ', caret: 10 })
    expect(insertImageMarkers('ab', 1, [1, 2])).toEqual({ text: 'a [Image 1] [Image 2] b', caret: 22 })
    expect(insertImageMarkers('a b', 1, [1])).toEqual({ text: 'a [Image 1] b', caret: 12 })
    expect(insertImageMarkers('a\nb', 2, [1])).toEqual({ text: 'a\n[Image 1] b', caret: 12 })
  })

  it('removes a marker, renumbers the later ones in both languages and keeps the caret in place', () => {
    const text = 'x [Image 1] y [Фото 2] [Image #3] z'
    expect(removeImageMarker(text, text.length, 1)).toEqual({ text: 'x y [Фото 1] [Image #2] z', caret: 25 })
    expect(removeImageMarker(text, 1, 2)).toEqual({ text: 'x [Image 1] y [Image #2] z', caret: 1 })
    expect(removeImageMarker('[Image 1] a', 10, 3)).toEqual({ text: '[Image 1] a', caret: 10 })
  })

  it('drops the markers of missing photos', () => {
    expect(dropImageMarkers('a [Image 1] b [Image 2]', 1)).toBe('a [Image 1] b ')
    expect(dropImageMarkers('a [Image 1] b', 0)).toBe('a b')
  })
})
