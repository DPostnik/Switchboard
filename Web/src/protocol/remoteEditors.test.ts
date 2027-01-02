// @vitest-environment happy-dom
import { beforeEach, describe, expect, it } from 'vitest'
import { bridgeInstallCommand, editorURL, parseFilePlace, readRemoteEditor, sshForwardCommand, terminalURL } from './remoteEditors'

const ssh = { host: 'mac.tail.ts.net', user: 'me' }

describe('remote editors', () => {
  beforeEach(() => localStorage.clear())

  it('remembers the editor and starts with VS Code', () => {
    expect(readRemoteEditor()).toBe('vscode')
    localStorage.setItem('switchboard.direct.editor', 'zed')
    expect(readRemoteEditor()).toBe('zed')
    localStorage.setItem('switchboard.direct.editor', 'emacs')
    expect(readRemoteEditor()).toBe('vscode')
  })

  it('builds the links of the bridge', () => {
    expect(editorURL('vscode', ssh, '/p/my app')).toBe('vscode://vscode-remote/ssh-remote+me@mac.tail.ts.net/p/my%20app')
    expect(editorURL('cursor', ssh, '/p', { path: 'src/a#b.ts', line: 3, col: 5 })).toBe('cursor://vscode-remote/ssh-remote+me@mac.tail.ts.net/p/src/a%23b.ts:3:5')
    expect(editorURL('zed', ssh, '/p', { path: '/p/x' })).toBe('zed://ssh/me@mac.tail.ts.net/p/x:1')
    expect(editorURL('vscode', { host: '-oProxyCommand=x', user: 'me' }, '/p')).toBeNull()
    expect(editorURL('vscode', ssh, '/p', { path: 'a\nb' })).toBeNull()
  })

  it('reads a file with its position, but not a shortened path', () => {
    expect(parseFilePlace('src/a.ts:12:4')).toEqual({ path: 'src/a.ts', line: 12, col: 4 })
    expect(parseFilePlace('src/a.ts:12')).toEqual({ path: 'src/a.ts', line: 12 })
    expect(parseFilePlace('README.md')).toEqual({ path: 'README.md' })
    for (const location of ['…/components/a.ts:12', '', ':12', 'https://example.com/a', 'a\u0000b']) expect(parseFilePlace(location), location).toBeNull()
  })

  it('writes commands only for names that need no quotes', () => {
    expect(sshForwardCommand(ssh, [3000, 5173, 3000])).toBe('ssh -N -L 3000:localhost:3000 -L 5173:localhost:5173 me@mac.tail.ts.net')
    expect(sshForwardCommand(ssh, [])).toBeNull()
    expect(bridgeInstallCommand(ssh)).toMatch(/^scp me@mac\.tail\.ts\.net:\S+\/install-bridge-from-studio\.sh "\$TMPDIR" && zsh "\$TMPDIR\/install-bridge-from-studio\.sh" me@mac\.tail\.ts\.net$/)
    for (const bad of [null, { host: 'a;rm', user: 'me' }, { host: 'a', user: '$(x)' }, { host: '-v', user: 'me' }]) {
      expect(bridgeInstallCommand(bad)).toBeNull()
      expect(sshForwardCommand(bad, [3000])).toBeNull()
    }
    const id = '44444444-4444-4444-8444-444444444444'
    expect(terminalURL(id)).toBe(`switchboard://terminal?chat=${id}`)
    expect(terminalURL('web:' + id)).toBe('switchboard://wake')
  })
})
