import { useCallback, useLayoutEffect, useMemo, useRef, type RefObject } from 'react'
import { insertImageMarkers, removeImageMarker, type TextEdit } from '../protocol/inlineImages'
import type { PhotoNumbers } from './useAttachments'

type SetText = (next: (previous: string) => string) => void

/** Keeps the photo markers of a text field in step with the attached photos and the caret at its place. */
export function useInlineImages(field: RefObject<HTMLTextAreaElement | null>, text: string, setText: SetText): PhotoNumbers & {
  insert: (number: number) => void
  onFocus: () => void
} {
  /** Before the first focus the browser reports a caret the user did not set. */
  const visited = useRef(false)
  const target = useRef<TextEdit | null>(null)

  useLayoutEffect(() => {
    const edit = target.current
    if (!edit || edit.text !== text) return
    target.current = null
    field.current?.setSelectionRange(edit.caret, edit.caret)
  }, [field, text])

  const onFocus = useCallback(() => { visited.current = true }, [])
  return useMemo(() => {
    const change = (edit: (text: string, caret: number) => TextEdit) => setText((previous) => {
      const element = field.current
      // The text of another chat, or one not rendered yet, has no caret here.
      const caret = visited.current && element?.value === previous ? element.selectionEnd : previous.length
      const next = edit(previous, caret)
      target.current = next
      return next.text
    })
    const added = (numbers: number[]) => change((value, caret) => insertImageMarkers(value, caret, numbers))
    return {
      added,
      removed: (number: number) => change((value, caret) => removeImageMarker(value, caret, number)),
      insert: (number: number) => added([number]),
      onFocus,
    }
  }, [field, setText, onFocus])
}
