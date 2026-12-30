// Markers of attached photos inside the message text. The Mac puts the path of photo N in place of its marker
// (`RemoteCommand.photoPrompt`) and reads both languages.
import { t } from '../i18n'

export interface TextEdit {
  text: string
  /** UTF-16 offset. */
  caret: number
}

export function imageMarker(number: number): string {
  return t(`[Фото ${number}]`, `[Image ${number}]`)
}

/** Puts the markers at the caret. Spaces on both sides keep the words around them off the path. */
export function insertImageMarkers(text: string, caret: number, numbers: readonly number[]): TextEdit {
  if (!numbers.length) return { text, caret }
  const before = text.slice(0, caret)
  const after = text.slice(caret)
  const head = before + (before && !/\s$/.test(before) ? ' ' : '') + numbers.map(imageMarker).join(' ') + ' '
  return { text: head + (after.startsWith(' ') ? after.slice(1) : after), caret: head.length }
}

/** Keeps the markers `renumber` gives a number to; a dropped one takes the space after it along. */
function mapMarkers(text: string, renumber: (number: number) => number | null): string {
  return text.replace(/\[(Фото|Image) (#?)(\d+)\]( ?)/g, (_match, word: string, sign: string, digits: string, space: string) => {
    const number = renumber(Number(digits))
    return number === null ? '' : `[${word} ${sign}${number}]${space}`
  })
}

/** Removes the markers of photo `number` and gives the photos after it their new numbers. */
export function removeImageMarker(text: string, caret: number, number: number): TextEdit {
  const edit = (value: string) => mapMarkers(value, (current) => (current === number ? null : current > number ? current - 1 : current))
  const result = edit(text)
  return { text: result, caret: Math.min(edit(text.slice(0, caret)).length, result.length) }
}

/** Removes the markers of photos that are not among the first `count`. */
export function dropImageMarkers(text: string, count: number): string {
  return mapMarkers(text, (number) => (number >= 1 && number <= count ? number : null))
}
