// The `/` skill list of the composer, mirroring SkillSuggestions.swift.
import type { RemoteSkillItem } from './types'

export interface SkillToken {
  /** UTF-16 range in the text, `/` included. */
  start: number
  end: number
  /** The characters after the `/`. */
  query: string
}

/** The token that ends at the caret: a `/` at the start of the text or after whitespace, followed by characters without
 *  whitespace or another `/` (a path is not a skill). Text right after the caret opens nothing. */
export function skillToken(text: string, caret: number): SkillToken | null {
  if (caret < 0 || caret > text.length) return null
  if (caret < text.length && !/\s/.test(text[caret]!)) return null
  const query = /(?:^|\s)\/([^\s/]*)$/.exec(text.slice(0, caret))?.[1]
  return query === undefined ? null : { start: caret - query.length - 1, end: caret, query }
}

const projectPrefix = 'project:'
const fold = (value: string) => value.normalize('NFD').replace(/\p{M}/gu, '').toLowerCase()

/** Skills whose name starts with the query, then those that contain it elsewhere, each group in the Mac's order; case and
 *  diacritics do not matter. A project skill matches with and without `project:`. An empty query lists every skill. */
export function matchSkills(skills: readonly RemoteSkillItem[], query: string): RemoteSkillItem[] {
  const wanted = fold(query)
  if (!wanted) return [...skills]
  const prefixed: RemoteSkillItem[] = []
  const contained: RemoteSkillItem[] = []
  for (const skill of skills) {
    const name = fold(skill.name)
    const bare = name.startsWith(projectPrefix) ? name.slice(projectPrefix.length) : name
    const places = (skill.origin === 'project' ? [bare, projectPrefix + bare] : [name]).map((value) => value.indexOf(wanted))
    if (places.includes(0)) prefixed.push(skill)
    else if (places.some((place) => place > 0)) contained.push(skill)
  }
  return [...prefixed, ...contained]
}
