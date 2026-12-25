// Large pasted texts travel inside `command.text`: the cloud's attachment table accepts only audio and images.
// The Mac writes each block to a file and names it in the message (`RemoteAttachmentInbox.materializePastedTexts`).
import { limits } from './commands'
import { bytesToBase64 } from './dictation'

/** Same threshold as `DroppedFiles.largePasteThresholdBytes` on the Mac. */
export const largePasteThresholdBytes = 15 * 1024

const block = /\[switchboard-pasted-text v1 name="([^"\n]*)" bytes=\d+ sha256=[0-9a-f]{64}\]\n([A-Za-z0-9+/=]*)\n\[\/switchboard-pasted-text\]/g

/** UTF-8 bytes of a paste that becomes an attachment; null when it stays text, also when its block could not fit a message. */
export function largePasteBytes(text: string): Uint8Array<ArrayBuffer> | null {
  const bytes = new TextEncoder().encode(text)
  return bytes.length > largePasteThresholdBytes && Math.ceil(bytes.length / 3) * 4 + 300 <= limits.textBytes ? bytes : null
}

export function pastedTextName(taken: readonly string[], date = new Date()): string {
  const two = (value: number) => String(value).padStart(2, '0')
  const base = `Pasted text ${date.getFullYear()}-${two(date.getMonth() + 1)}-${two(date.getDate())} at ${two(date.getHours())}.${two(date.getMinutes())}.${two(date.getSeconds())}`
  let name = base + '.txt'
  for (let index = 2; taken.includes(name); index++) name = `${base} ${index}.txt`
  return name
}

export async function encodePastedText(name: string, bytes: Uint8Array<ArrayBuffer>): Promise<string> {
  const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes))
  const digest = Array.from(hash, (byte) => byte.toString(16).padStart(2, '0')).join('')
  return `[switchboard-pasted-text v1 name="${name}" bytes=${bytes.length} sha256=${digest}]\n${bytesToBase64(bytes)}\n[/switchboard-pasted-text]`
}

export function withPastedTexts(text: string, blocks: readonly string[]): string {
  return [...(text.trim() ? [text] : []), ...blocks].join('\n\n')
}

/** The message with its attached texts back in place, for editing. */
export function expandPastedTexts(text: string): string {
  return text.replace(block, (_match, _name, data: string) => new TextDecoder().decode(Uint8Array.from(atob(data), (char) => char.charCodeAt(0))))
}

/** The message with file names instead of the encoded data, for display. */
export function displayPastedTexts(text: string): string {
  return text.replace(block, (_match, name: string) => `[${name}]`)
}

export function hasPastedTexts(text: string): boolean {
  return text.search(block) >= 0
}
