import { describe, expect, it } from 'vitest'
import { classifyFileLink, mentionsFileLink, parseChatFileLink } from './fileLinks'

const parse = (href: string, explicit = true) => {
  const link = parseChatFileLink(href, { explicit })
  return link && [link.path, link.line, link.col]
}

describe('parseChatFileLink', () => {
  it.each([
    ['/Users/me/app/a.md', '/Users/me/app/a.md'],
    ['file:///Users/me/My%20App/a.md', '/Users/me/My App/a.md'],
    ['file://localhost/Users/me/a.md', '/Users/me/a.md'],
    ['~/notes/a.md', '~/notes/a.md'],
    ['docs/a.md', 'docs/a.md'],
    ['./a.json', './a.json'],
    ['docs/My%20File.md', 'docs/My File.md'],
    ['100%.md', '100%.md'],
    ['a.swift:42', 'a.swift', 42],
    ['a.swift:42:7', 'a.swift', 42, 7],
    ['a.swift:42-50', 'a.swift', 42],
    ['Makefile:3', 'Makefile', 3],
    ['a.md#L10', 'a.md', 10],
    ['/w/a.md#L10-L20', '/w/a.md', 10],
    ['file:///w/a%23b.md#L2', '/w/a#b.md', 2],
    ['a.md#section', 'a.md'],
  ] as Array<[string, string, number?, number?]>)('reads %s', (href, path, line, col) => {
    expect(parse(href)).toEqual([path, line, col])
  })

  it.each([
    '', '#anchor', 'http://x.dev/a.md', 'https://x.dev/a.md:3', 'mailto:a@b.c', 'switchboard-chat:123', 'javascript:alert(1)', 'data:text/html,x',
    'vscode://file/x', '//host/a.md', 'file://host/a.md', 'file:////host/a.md', '/a\u0000.md', 'localhost:3000', '127.0.0.1:3000', 'tel:123', 'a…/b.md',
  ])('refuses %j', (href) => {
    expect(parse(href)).toBeNull()
    expect(parse(href, false)).toBeNull()
  })

  it('checks a Markdown link again after decoding', () => {
    for (const href of ['/%2Fhost/a.md', '/a%00.md', '/a%0A.md', 'file:///a%0A.md']) expect(parse(href)).toBeNull()
  })

  it('takes only unmistakable paths from inline code', () => {
    for (const path of ['src/a.ts', '/Users/me/a.md', '~/a.md', './a.json', 'app/[id]/page.tsx', '/work/.env']) expect(parse(path, false)).toEqual([path, undefined, undefined])
    expect(parse('a.swift:42', false)).toEqual(['a.swift', 42, undefined])
    expect(parse('file:///w/a%20b.md', false)).toEqual(['/w/a b.md', undefined, undefined])
    for (const text of ['word', 'a.md', 'and/or', '/compact', 'origin/main', 'v1.2/v1.3', 'cat src/a.ts', 'src/**/*.ts', 'src/', 'note:3', 'array.map']) expect(parse(text, false)).toBeNull()
  })

  it('shows the line in the display path', () => {
    expect(parseChatFileLink('file:///w/a.md#L3')!.displayPath).toBe('/w/a.md:3')
    expect(parseChatFileLink('a.ts:3:4')!.displayPath).toBe('a.ts:3:4')
  })
})

it('classifies files by extension', () => {
  const cases: Record<string, string> = {
    'a.MD': 'markdown', 'a.mdx': 'markdown', 'a.jsonl': 'json', 'a.pdf': 'pdf', 'a.htm': 'html', 'a.docx': 'office', 'a.key': 'office',
    'a.jpeg': 'image', 'a.webm': 'video', 'a.zip': 'other', 'a.swift': 'text', Makefile: 'text',
  }
  for (const [path, kind] of Object.entries(cases)) expect(classifyFileLink(path)).toBe(kind)
})

it('finds messages that may hold a file link', () => {
  for (const text of ['[a](b.md)', '`src/a.ts`', '`a.ts:3`', '<file:///a.md>', '[a]\n\n[a]: b.md']) expect(mentionsFileLink(text)).toBe(true)
  expect(mentionsFileLink('Just `words` and a word')).toBe(false)
})
