import { describe, expect, it } from 'vitest'
import { matchSkills, skillToken } from './skills'

const skill = (name: string, origin = 'user') => ({ name, origin, invocation: '/' + name + ' ', description: '' })
const names = (query: string, skills: ReturnType<typeof skill>[]) => matchSkills(skills, query).map((item) => item.name)

describe('skill list', () => {
  it('finds the token that ends at the caret', () => {
    expect(skillToken('/', 1)).toEqual({ start: 0, end: 1, query: '' })
    expect(skillToken('😀 /pl now', 6)).toEqual({ start: 3, end: 6, query: 'pl' })
    expect(skillToken('a\n/project:x', 12)).toEqual({ start: 2, end: 12, query: 'project:x' })
    for (const [text, caret] of [['', 0], ['a/b', 3], ['/usr/bin', 8], ['/plan', 3], ['/plan ', 6], ['/', 0], ['/', 2]] as const) {
      expect(skillToken(text, caret), `${text}@${caret}`).toBeNull()
    }
  })

  it('puts names that start with the query first and ignores case and diacritics', () => {
    const skills = [skill('replan'), skill('Plan'), skill('café')]
    expect(names('', skills)).toEqual(['replan', 'Plan', 'café'])
    expect(names('PL', skills)).toEqual(['Plan', 'replan'])
    expect(names('cafe', skills)).toEqual(['café'])
    expect(names('zzz', skills)).toEqual([])
  })

  it('finds a project skill with and without its namespace in either spelling', () => {
    for (const name of ['project:clean', 'clean']) {
      expect(names('cl', [skill('my-clean'), skill(name, 'project')])).toEqual([name, 'my-clean'])
      expect(names('project:cl', [skill('clean'), skill(name, 'project')])).toEqual([name])
    }
  })
})
