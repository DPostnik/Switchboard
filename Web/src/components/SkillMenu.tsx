import { useEffect, useId, useLayoutEffect, useMemo, useRef, useState, type KeyboardEvent, type ReactNode, type RefObject, type SyntheticEvent } from 'react'
import { s } from '../i18n/strings'
import { matchSkills, skillToken } from '../protocol/skills'
import type { RemoteSkillItem } from '../protocol/types'
import type { EngineLike } from './engineLike'
import { Icon } from './Icon'

interface Options {
  engine: EngineLike
  device: string
  project: string | undefined
  agent: string | null | undefined
  field: RefObject<HTMLTextAreaElement | null>
  text: string
  setText: (next: string) => void
  disabled: boolean
}

/** The `/` skill list of a composer. The skills come from the Mac when the user types a `/`; without an answer nothing opens. */
export function useSkillMenu({ engine, device, project, agent, field, text, setText, disabled }: Options): {
  menu: ReactNode
  /** True when the list took the key. */
  onKeyDown: (event: KeyboardEvent<HTMLTextAreaElement>) => boolean
  onCaret: (event: SyntheticEvent<HTMLTextAreaElement>) => void
  onBlur: () => void
  fieldProps: { 'aria-autocomplete': 'list'; 'aria-controls'?: string; 'aria-activedescendant'?: string }
} {
  const id = useId()
  const source = [device, project ?? '', agent ?? ''].join('|')
  const [caret, setCaret] = useState<number | null>(null)
  const [loaded, setLoaded] = useState<{ source: string; skills: RemoteSkillItem[] } | null>(null)
  /** Start of the token whose list the user closed. */
  const [dismissed, setDismissed] = useState<number | null>(null)
  const [choice, setChoice] = useState({ query: '', index: 0 })
  const nextCaret = useRef<number | null>(null)

  const token = disabled || caret === null ? null : skillToken(text, caret)
  const start = token?.start ?? null
  const typing = start !== null
  useEffect(() => setDismissed(null), [start])
  useEffect(() => {
    if (!typing || !project || !engine.fetchSkills) return
    let active = true
    engine.fetchSkills(device, project, agent).then(
      (list) => { if (active) setLoaded({ source, skills: list.skills }) },
      () => {},
    )
    return () => { active = false }
  }, [typing, engine, source])

  const matches = useMemo(
    () => (token && loaded?.source === source ? matchSkills(loaded.skills, token.query) : []),
    [token?.query, typing, loaded, source],
  )
  const open = token !== null && dismissed !== token.start && matches.length > 0
  const index = token && choice.query === token.query ? Math.min(choice.index, matches.length - 1) : 0

  useLayoutEffect(() => {
    if (nextCaret.current === null) return
    field.current?.setSelectionRange(nextCaret.current, nextCaret.current)
    nextCaret.current = null
  }, [field, text])

  const pick = (skill: RemoteSkillItem) => {
    if (!token) return
    const after = text.slice(token.end)
    const head = text.slice(0, token.start) + skill.invocation
    nextCaret.current = head.length
    setCaret(head.length)
    setText(head + (skill.invocation.endsWith(' ') && after.startsWith(' ') ? after.slice(1) : after))
    field.current?.focus()
  }

  const onKeyDown = (event: KeyboardEvent<HTMLTextAreaElement>): boolean => {
    if (!open || event.nativeEvent.isComposing || event.shiftKey || event.altKey || event.ctrlKey || event.metaKey) return false
    switch (event.key) {
      case 'ArrowDown': case 'ArrowUp':
        setChoice({ query: token.query, index: (index + (event.key === 'ArrowDown' ? 1 : -1) + matches.length) % matches.length })
        break
      case 'Enter': case 'Tab':
        pick(matches[index]!)
        break
      case 'Escape':
        setDismissed(token.start)
        break
      default:
        return false
    }
    event.preventDefault()
    event.stopPropagation()
    return true
  }

  return {
    menu: open ? <SkillList id={id} skills={matches} index={index} onPick={pick} /> : null,
    onKeyDown,
    onCaret: (event) => {
      const { selectionStart, selectionEnd } = event.currentTarget
      setCaret(selectionStart === selectionEnd ? selectionEnd : null)
    },
    onBlur: () => setCaret(null),
    fieldProps: { 'aria-autocomplete': 'list', ...(open ? { 'aria-controls': id, 'aria-activedescendant': `${id}-${index}` } : {}) },
  }
}

function SkillList({ id, skills, index, onPick }: { id: string; skills: RemoteSkillItem[]; index: number; onPick: (skill: RemoteSkillItem) => void }) {
  const list = useRef<HTMLDivElement>(null)
  // The keyboard and a tall draft leave little room above the composer on a phone.
  useLayoutEffect(() => {
    const element = list.current
    if (!element) return
    const fit = () => {
      const top = element.parentElement?.getBoundingClientRect().top ?? 0
      const room = top - (window.visualViewport?.offsetTop ?? 0) - 14
      element.style.maxHeight = room > 0 ? Math.max(88, Math.min(260, room)) + 'px' : ''
    }
    fit()
    window.visualViewport?.addEventListener('resize', fit)
    return () => window.visualViewport?.removeEventListener('resize', fit)
  })
  useEffect(() => { list.current?.children[index]?.scrollIntoView?.({ block: 'nearest' }) }, [index, skills])
  return (
    <div className="skill-menu" id={id} ref={list} role="listbox" aria-label={s('skills')}>
      {skills.map((skill, position) => (
        <div
          key={skill.origin + skill.invocation}
          id={`${id}-${position}`}
          role="option"
          aria-selected={position === index}
          className={'composer-menu-row' + (position === index ? ' selected' : '')}
          // Keeps the focus in the text field, so a phone's keyboard stays open.
          onMouseDown={(event) => event.preventDefault()}
          onClick={() => onPick(skill)}
        >
          <Icon name="sparkle" size={13} className="composer-menu-row-icon" />
          <span className="composer-menu-row-text">
            <span className="composer-menu-row-title ellipsis">{skill.name}</span>
            {skill.description && <span className="composer-menu-row-summary ellipsis">{skill.description}</span>}
          </span>
        </div>
      ))}
    </div>
  )
}
