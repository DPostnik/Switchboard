// Links and commands for the MacBook that reach the Mac over SSH. The links match `BridgeLinks` and `BridgeURLRouter` in the bridge.
import { store, stored } from '../components/storage'

export type RemoteEditor = 'vscode' | 'cursor' | 'zed'

export const remoteEditors: ReadonlyArray<{ id: RemoteEditor; title: string }> = [
  { id: 'vscode', title: 'VS Code' }, { id: 'cursor', title: 'Cursor' }, { id: 'zed', title: 'Zed' },
]

const editorKey = 'switchboard.direct.editor'

export function editorTitle(editor: RemoteEditor): string {
  return remoteEditors.find((item) => item.id === editor)!.title
}

export function readRemoteEditor(): RemoteEditor {
  const value = stored(editorKey)
  return remoteEditors.find((item) => item.id === value)?.id ?? 'vscode'
}

export function storeRemoteEditor(editor: RemoteEditor): void {
  store(editorKey, editor)
}

export interface SSHTarget {
  host: string
  user: string
}

/** Names that need no quotes in a shell and cannot be read as an option. */
function isPlain(ssh: SSHTarget): boolean {
  return /^[A-Za-z0-9][A-Za-z0-9.-]*$/.test(ssh.host) && /^[A-Za-z0-9_][A-Za-z0-9._-]*$/.test(ssh.user)
}

const hasControlCharacters = (text: string) => /[\u0000-\u001f\u007f]/.test(text)

export interface FilePlace {
  path: string
  line?: number
  col?: number
}

/** A file of a turn's action, `path[:line[:col]]`. Null for a path the Mac has shortened with `…`: it names no single file. */
export function parseFilePlace(location: string): FilePlace | null {
  if (location.includes('…') || location.includes('://') || hasControlCharacters(location)) return null
  const [, path, line, col] = /^(.*?)(?::([1-9]\d*))?(?::([1-9]\d*))?$/.exec(location)!
  if (!path) return null
  return { path, ...(line ? { line: Number(line) } : {}), ...(col ? { col: Number(col) } : {}) }
}

/** The editor's own Remote-SSH link to the chat's folder, or to a file in it. Editors take a link without a line for a folder. */
export function editorURL(editor: RemoteEditor, ssh: SSHTarget, folder: string, file?: FilePlace): string | null {
  const path = !file ? folder : file.path.startsWith('/') ? file.path : `${folder}/${file.path}`
  if (!isPlain(ssh) || !path.startsWith('/') || hasControlCharacters(path)) return null
  const position = file ? `:${file.line ?? 1}${file.line && file.col ? `:${file.col}` : ''}` : ''
  const place = `${ssh.user}@${ssh.host}${path.split('/').map(encodeURIComponent).join('/')}${position}`
  return editor === 'zed' ? `zed://ssh/${place}` : `${editor}://vscode-remote/ssh-remote+${place}`
}

export const bridgeWakeURL = 'switchboard://wake'

/** The bridge takes only a bare UUID; for another chat ID the link just starts it. */
export function terminalURL(chat: string): string {
  return /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(chat) ? `switchboard://terminal?chat=${chat}` : bridgeWakeURL
}

const installerPath = 'Public/self-projects/switchboard/scripts/install-bridge-from-studio.sh'

/** Installs or updates the bridge without a quarantine flag. */
export function bridgeInstallCommand(ssh: SSHTarget | null): string | null {
  if (!ssh || !isPlain(ssh)) return null
  const place = `${ssh.user}@${ssh.host}`
  return `scp ${place}:${installerPath} "$TMPDIR" && zsh "$TMPDIR/install-bridge-from-studio.sh" ${place}`
}

/** Forwards the ports without the bridge, each to the same number. */
export function sshForwardCommand(ssh: SSHTarget | null, ports: readonly number[]): string | null {
  if (!ssh || !isPlain(ssh) || ports.length === 0) return null
  return `ssh -N ${[...new Set(ports)].map((port) => `-L ${port}:localhost:${port}`).join(' ')} ${ssh.user}@${ssh.host}`
}
