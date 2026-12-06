import { useState } from 'react'
import { s } from '../i18n/strings'

export function useOriginalAttachment(scope: string) {
  const [selection, select] = useState<{ scope: string; file: File } | null>(null)
  const [percent, setPercent] = useState<number | null>(null)
  const file = selection?.scope === scope ? selection.file : null
  return {
    file, percent, choose: (value: File | null) => { select(value ? { file: value, scope } : null); setPercent(null) },
    upload: file ? { file, progress: (fraction: number) => setPercent(Math.round(fraction * 100)) } : undefined,
  }
}

export function OriginalAttachment({ value, disabled }: { value: ReturnType<typeof useOriginalAttachment>; disabled: boolean }) {
  return <div>
    <label>{s('attachOriginal')} <input type="file" disabled={disabled} accept=".aac,.m4a,.mp3,.jpg,.jpeg,.png,.webp"
      onChange={event => { value.choose(event.target.files?.[0] ?? null); event.target.value = '' }} /></label>
    {value.file && <button type="button" disabled={disabled} onClick={() => value.choose(null)}>{s('removeOriginal')} · {value.file.name}</button>}
    {value.percent !== null && <progress aria-label={s('uploadProgress')} value={value.percent} max="100" />}
  </div>
}
