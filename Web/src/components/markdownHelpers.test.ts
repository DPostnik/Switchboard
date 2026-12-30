// @vitest-environment happy-dom
import { describe, expect, it } from 'vitest'
import {
  codeLanguage, extractMarkdownSection, extractShellCommands, extractWebSources, isClosedCode, isDrawingCode, parseDrawnTable,
  quoteText, tableMarkdown, tableTSV,
} from './markdownHelpers'

const element = <T extends Element>(html: string, selector: string): T => {
  const root = document.createElement('div')
  root.innerHTML = html
  return root.querySelector<T>(selector)!
}

describe('sections', () => {
  it('ends at the next heading of the same or a higher level and skips fenced code', () => {
    const text = '# A\r\n\r\nintro\n\n## B\n\n```sh\n# not a heading\n```\n\n### C\n\nc\n\nD\n---\n\nd\n\nE\n===\n\ne'
    expect(extractMarkdownSection(text, 0)).toBe(text.replace('\r\n\r\n', '\n\n').split('\n\nE\n')[0])
    expect(extractMarkdownSection(text, 1)).toBe('## B\n\n```sh\n# not a heading\n```\n\n### C\n\nc')
    expect(extractMarkdownSection(text, 2)).toBe('### C\n\nc')
    expect(extractMarkdownSection(text, 3)).toBe('D\n---\n\nd')
    expect(extractMarkdownSection(text, 4)).toBe('E\n===\n\ne')
    expect(extractMarkdownSection(text, 5)).toBe('')
  })

  it('does not count headings nested in quotes and lists', () => {
    expect(extractMarkdownSection('> # Q\n\n- # L\n\n# Top\n\nx', 0)).toBe('# Top\n\nx')
  })
})

describe('code', () => {
  it('reads the language as the Mac does', () => {
    expect([codeLanguage('bash {1,3}'), codeLanguage('ts{2}'), codeLanguage(''), codeLanguage(undefined)]).toEqual(['bash', 'ts', '', ''])
  })

  it('copies prompted lines only, and only when a reliable prompt exists', () => {
    expect(extractShellCommands('Bash', '$ cd x\nout\n# root\n> more\n% z\n❯ f')).toBe('cd x\nroot\nmore\nz\nf')
    expect(extractShellCommands('sh', '# comment\n> x\nls')).toBeNull()
    expect(extractShellCommands('sh', '  $ ls')).toBeNull()
    expect(extractShellCommands('python', '$ ls')).toBeNull()
  })

  it('detects drawings and closed fences', () => {
    expect(isDrawingCode('', 'a ─▶ b')).toBe(true)
    expect(isDrawingCode('text', 'x\n  +-----+  \n')).toBe(true)
    expect(isDrawingCode('diff', '+----+')).toBe(false)
    expect(isDrawingCode('', 'a + b\n+-+')).toBe(false)
    expect(['```\na\n```', '    a', '~~~~\na\n~~~~\n'].map(isClosedCode)).toEqual([true, true, true])
    expect(['```\na', '````\na\n```', '```'].map(isClosedCode)).toEqual([false, false, false])
  })
})

describe('drawn tables', () => {
  const rows = (text: string, language = '') => parseDrawnTable(language, text)?.rows ?? null

  it('reads grids, and joins the wrapped lines of a ruled record', () => {
    expect(rows('┌───┬───┐\n│ a │ b │\n├───┼───┤\n│ 1 │ x │\n│ 2 │ y │\n└───┴───┘')).toEqual([['a', 'b'], ['1', 'x'], ['2', 'y']])
    expect(rows('+---+---+\n| a | b |\n+===+===+\n| 1 | x |\n|   | y |\n+---+---+\n| 2 | z |\n+---+---+')).toEqual([['a', 'b'], ['1', 'x y'], ['2', 'z']])
  })

  it('reads psql output without its row count', () => {
    expect(rows(' id | name \n----+------\n  1 | a\n  2 | \n(2 rows)\n')).toEqual([['id', 'name'], ['1', 'a'], ['2', '']])
  })

  it('reads dash-ruled columns; a long value stays whole', () => {
    expect(rows('id  name\n--  ----\n1   Анна Петрова\n2   b')).toEqual([['id', 'name'], ['1', 'Анна Петрова'], ['2', 'b']])
    expect(rows('id  name\n--  ----\nlonger  b')).toBeNull()
  })

  it('leaves diagrams, ragged rows and source languages as text', () => {
    expect(rows('┌───┐  ┌───┐\n│ a │  │ b │\n└───┘  └───┘')).toBeNull()
    expect(rows('┌───┐\n│ a │\n└───┘')).toBeNull()
    expect(rows('+---+---+\n| a | b |\n+---+---+\n| 1 |\n+---+---+')).toBeNull()
    expect(rows('Total:\n+---+---+\n| a | b |\n+---+---+')).toBeNull()
    for (const language of ['diff', 'patch', 'mermaid', 'markdown', 'MD']) expect(rows('a | b\n--+--\n1 | 2', language)).toBeNull()
  })

  it('marks columns of numbers', () => {
    expect(parseDrawnTable('', 'a | b | c | d\n--+---+---+--\n$1,200 | 5% | v1 |\n−3 | | 2 |')?.numeric).toEqual([true, true, false, false])
  })
})

describe('copied blocks', () => {
  const table = (cells: string, tag = 'div class="x"') =>
    element<HTMLTableElement>(`<${tag}><table><tr><th>H</th><th align="right">N</th></tr><tr>${cells}</tr></table></div>`, 'table')

  it('writes inline marks and links back as Markdown and escapes pipes', () => {
    const marked = table('<td><a href="https://e.com/a">A <strong>b</strong></a> <code>x|y</code><br><em>i</em> <del>d</del></td><td><a href="https://e.com">https://e.com</a></td>')
    expect(tableMarkdown(marked)).toBe('| H | N |\n| --- | ---: |\n| [A **b**](https://e.com/a) `x\\|y` *i* ~~d~~ | https://e.com |')
    expect(tableTSV(marked)).toBe('H\tN\nA b x|y i d\thttps://e.com')
  })

  it('keeps chat references and drops the restore control', () => {
    const chats = table('<td><button data-restore="ID">Plan</button></td><td><span>Old</span><button class="restore-button" data-restore="ID">Open</button></td>')
    expect(tableMarkdown(chats).split('\n')[2]).toBe('| [Plan](switchboard-chat:ID) | Old |')
  })

  it('gives a drawn table no alignment', () => {
    expect(tableMarkdown(table('<td>a</td><td>1</td>', 'div class="drawn-table-block"'))).toContain('| --- | --- |')
  })

  it('keeps the paragraphs, lists and code of a quote', () => {
    const quote = element('<blockquote>\n<p>one\n<strong>two</strong></p>\n<ol start="3"><li>x<ul><li>y</li></ul></li><li>z</li></ol>\n<div class="code-block"><span>sh</span><button>Copy</button><pre><code>a\n  b</code></pre></div></blockquote>', 'blockquote')
    expect(quoteText(quote)).toBe('one\ntwo\n\n3. x\n   - y\n4. z\n\na\n  b')
  })
})

describe('web sources', () => {
  it('lists Markdown links first, then bare addresses, without duplicates and fenced code', () => {
    const text = 'See https://tail.example/path?q=1, and (https://docs.example/guide).\n[**doc**](https://www.docs.example/guide/) [again](https://www.docs.example/guide)\n'
      + '```\nhttps://code.example\n```\n[wiki](https://w.example/A_(b)) <https://auto.example/> www.plain.example'
    expect(extractWebSources(text).map(({ url, host, title }) => [url, host, title])).toEqual([
      ['https://www.docs.example/guide/', 'docs.example', 'doc'],
      ['https://w.example/A_(b)', 'w.example', 'wiki'],
      ['https://tail.example/path?q=1', 'tail.example', null],
      ['https://docs.example/guide', 'docs.example', null],
      ['https://auto.example/', 'auto.example', null],
      ['http://www.plain.example', 'plain.example', null],
    ])
  })

  it('accepts web addresses only', () => {
    expect(extractWebSources('[a](javascript:alert(1)) [b](file:///x) ftp://c.example [d](https://) https://')).toEqual([])
  })
})
