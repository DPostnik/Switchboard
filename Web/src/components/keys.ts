import type { KeyboardEvent } from 'react'
import { isCoarsePointer } from './useMediaQuery'

export interface EnterKeyEvent {
  key: string
  shiftKey?: boolean
  altKey?: boolean
  ctrlKey?: boolean
  metaKey?: boolean
  isComposing?: boolean
  nativeEvent?: { isComposing?: boolean }
}

/** Whether Enter in a multiline composer should submit instead of inserting a newline.
 *  On touch-first mobile keyboards, plain Enter inserts a newline so users submit with the button. */
export function shouldSubmitOnEnter(event: EnterKeyEvent, coarsePointer = isCoarsePointer()): boolean {
  if (event.key !== 'Enter') return false
  if (event.shiftKey || event.altKey || event.isComposing || event.nativeEvent?.isComposing) return false
  if (coarsePointer && !event.metaKey && !event.ctrlKey) return false
  return true
}

/** Enter submits the field's form on desktop; Shift+Enter (and Enter on mobile keyboards) adds a line. */
export function submitOnEnter(event: KeyboardEvent<HTMLTextAreaElement>): void {
  if (!shouldSubmitOnEnter(event)) return
  event.preventDefault()
  event.currentTarget.form?.requestSubmit()
}
