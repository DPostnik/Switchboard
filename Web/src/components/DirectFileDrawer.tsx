// Direct mode: the changes and files of the chat's folder on the Mac, read-only. Media opens in the viewer of message images.
import { memo, useCallback, useEffect, useMemo, useRef, useState, type MouseEvent, type ReactNode } from 'react'
import { createPortal } from 'react-dom'
import {
  DirectFileError, downloadDirectFile, fetchDirectDiff, fetchDirectFile, fetchDirectFiles, fetchDirectMedia, fetchDirectMediaToken, type DirectDiffFileSummary,
} from '../direct'
import { language } from '../i18n'
import { openInEditor, openLineInEditor, previewFile, s, type StringKey } from '../i18n/strings'
import { formatBytes } from '../protocol/attachments'
import { classifyFileLink } from '../protocol/fileLinks'
import { editorTitle, type FilePlace } from '../protocol/remoteEditors'
import { Notice } from './DevServersStrip'
import { useDirectBridge, type DirectBridge } from './DirectBridgeContext'
import { Icon } from './Icon'
import { copyText, renderMarkdown, runMarkdownAction } from './markdown'
import { MermaidBlock } from './MermaidBlock'
import { hasMermaidFence, splitMarkdownMermaid } from './mermaid'
import { ImageLightbox, type ShownImage } from './MessageImages'
import { SheetModal } from './SheetModal'

type Tab = 'diff' | 'files'
const isVideo = (path: string) => classifyFileLink(path) === 'video'
const isImage = (path: string) => classifyFileLink(path) === 'image'
const isMedia = (path: string) => isVideo(path) || isImage(path)
const folderOf = (path: string) => path.split('/').slice(0, -1).join('/')
const nameOf = (path: string) => path.slice(path.lastIndexOf('/') + 1)

const errorKeys = new Map<string, StringKey>([
  ['outside_root', 'bridgeOutsideRoot'], ['not_found', 'bridgeNotFound'], ['secret_file', 'directSecretFile'], ['git_dir', 'directGitDir'],
  ['too_large', 'directTooLarge'], ['unauthorized', 'directUnauthorized'],
])
export const errorKey = (code: string): StringKey => errorKeys.get(code) ?? 'directLoadFailed'
export const codeOf = (error: unknown) => (error instanceof DirectFileError ? error.code : 'request')

/** The answer for `key`. The last one stays visible while it loads again. */
function useAnswer<T>(key: string, load: () => Promise<T>) {
  const [answer, setAnswer] = useState<{ key: string; data?: T; error?: string } | null>(null)
  const [request, setRequest] = useState(0)
  const [loading, setLoading] = useState(true)
  const latest = useRef(load)
  latest.current = load
  useEffect(() => {
    let stale = false
    setLoading(true)
    latest.current().then((data) => ({ key, data }), (error: unknown) => ({ key, error: codeOf(error) })).then((next) => {
      if (stale) return
      setAnswer(next)
      setLoading(false)
    })
    return () => { stale = true }
  }, [key, request])
  const reload = useCallback(() => setRequest((value) => value + 1), [])
  const current = answer?.key === key ? answer : null
  return { data: current?.data, error: current?.error, loading, reload }
}

type Answer = Pick<ReturnType<typeof useAnswer>, 'data' | 'error' | 'loading' | 'reload'>

/** What stands in place of the content until it is here. */
function Waiting({ answer: { error, loading, reload }, missing }: { answer: Answer; missing?: StringKey }) {
  if (error === undefined) return <p className="direct-note" role="status"><span className="spinner small" aria-hidden="true" /> {s('loading')}</p>
  return (
    <p className="direct-note" role="alert">
      {s(error === 'not_found' && missing ? missing : errorKey(error))}{' '}
      <button type="button" className="turn-details-link" disabled={loading} onClick={reload}>{s('tryAgain')}</button>
    </p>
  )
}

// MARK: lines

export interface CodeRow {
  kind: 'text' | 'added' | 'removed' | 'hunk'
  /** Of the file as it is now; a removed line has only `old`. */
  line?: number
  old?: number
  text: string
}

const chunkSize = 500

/** A chunk outside the window costs no layout, so a file of many thousand lines stays quick. */
const Chunk = memo(function Chunk({ rows, target, hint }: { rows: CodeRow[]; target?: number; hint: string }) {
  return (
    <div className="direct-chunk" style={{ containIntrinsicSize: `auto ${rows.length * 18}px` }}>
      {rows.map(({ kind, line, old, text }, index) => (
        <div key={index} className={`direct-line ${kind}${target !== undefined && line === target ? ' target' : ''}`}>
          {line === undefined
            ? <span className="direct-number">{old}</span>
            : <span className="direct-number" data-line={line} title={hint}>{line}</span>}
          <span className="direct-text">{text}</span>
        </div>
      ))}
    </div>
  )
})

/** Numbered lines; a click on a number opens the line in the editor. The keyboard has the editor button of the file instead of a stop at each line. */
function Lines({ bridge, chatID, path, rows, target }: { bridge: DirectBridge; chatID: string; path: string; rows: CodeRow[]; target?: number }) {
  const chunks = useMemo(() => Array.from({ length: Math.ceil(rows.length / chunkSize) }, (_, index) => rows.slice(index * chunkSize, (index + 1) * chunkSize)), [rows])
  const hint = openLineInEditor(editorTitle(bridge.editor))
  const onClick = (event: MouseEvent) => {
    const line = Number((event.target as Element).closest('[data-line]')?.getAttribute('data-line'))
    if (line) void bridge.open(chatID, { kind: 'editor', file: { path, line } })
  }
  return (
    <div className="direct-code" onClick={onClick}>
      {chunks.map((chunk, index) => (
        <Chunk key={index} rows={chunk} hint={hint} target={chunk.some((row) => row.line === target) ? target : undefined} />
      ))}
    </div>
  )
}

// MARK: changes

/** A path as Git writes it in a header: in quotes when it holds a quote, a backslash or a control character. */
function gitPath(path: string): string {
  if (!/["\\\u0000-\u001f\u007f]/.test(path)) return path
  const short: Record<string, string> = { '"': '\\"', '\\': '\\\\', '\t': '\\t', '\n': '\\n', '\r': '\\r' }
  return `"${path.replace(/["\\\u0000-\u001f\u007f]/g, (char) => short[char] ?? '\\' + char.charCodeAt(0).toString(8).padStart(3, '0'))}"`
}

/** The lines of each file of a unified diff without renames, by path. */
export function parsePatch(patch: string, paths: readonly string[]): Map<string, CodeRow[]> {
  const byHeader = new Map(paths.map((path) => [`diff --git ${gitPath('a/' + path)} ${gitPath('b/' + path)}`, path]))
  const files = new Map<string, CodeRow[]>()
  let rows: CodeRow[] | null = null, inHunk = false, old = 0, line = 0
  for (const text of patch.replace(/\n$/, '').split('\n')) {
    if (text.startsWith('diff --git ')) {
      const path = byHeader.get(text)
      // A file that changed its type has two parts: the old one removed, the new one added.
      rows = path === undefined ? null : files.get(path) ?? []
      if (rows && path !== undefined) files.set(path, rows)
      inHunk = false
      continue
    }
    if (!rows) continue
    const hunk = /^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/.exec(text)
    if (hunk) {
      inHunk = true
      old = Number(hunk[1])
      line = Number(hunk[2])
      rows.push({ kind: 'hunk', text })
    } else if (!inHunk) continue
    else if (text.startsWith('+')) rows.push({ kind: 'added', line: line++, text })
    else if (text.startsWith('-')) rows.push({ kind: 'removed', old: old++, text })
    else if (text.startsWith('\\')) rows.push({ kind: 'hunk', text })
    else if (text === '' || text.startsWith(' ')) {
      rows.push({ kind: 'text', line: line++, text })
      old += 1
    }
  }
  return files
}

/** Files are open from the start up to this many lines together. */
const openLines = 2000

const statusKeys = new Map<string, StringKey>([
  ['added', 'directAdded'], ['modified', 'directModified'], ['deleted', 'directDeleted'], ['unmerged', 'directUnmerged'], ['untracked', 'directUntrackedTag'],
  ['type_changed', 'directTypeChanged'],
])

interface ViewProps {
  bridge: DirectBridge
  chatID: string
  onOpenFile: (path: string) => void
}

function DiffView({ answer, ...props }: ViewProps & { answer: Answer & { data?: Awaited<ReturnType<typeof fetchDirectDiff>> } }) {
  const { data } = answer
  const [toggled, setToggled] = useState<ReadonlySet<string>>(new Set())
  const { patches, opened } = useMemo(() => {
    const patches = parsePatch(data?.patch ?? '', data?.files.map((file) => file.path) ?? [])
    const opened = new Set<string>()
    let total = 0
    for (const { path } of data?.files ?? []) {
      total += patches.get(path)?.length ?? 1
      if (total <= openLines) opened.add(path)
    }
    return { patches, opened }
  }, [data])
  if (!data) return <Waiting answer={answer} missing="directNoRepository" />
  const toggle = (path: string) => {
    const next = new Set(toggled)
    if (!next.delete(path)) next.add(path)
    setToggled(next)
  }
  return (
    <>
      {data.truncated && <p className="direct-note cut" role="status">{s('directDiffCut')}</p>}
      {data.files.length === 0 && !data.truncated && <p className="direct-note">{s('directNoChanges')}</p>}
      {data.files.map((file) => (
        <DiffFile key={file.path} {...props} file={file} rows={patches.get(file.path)} cut={data.truncated}
          open={opened.has(file.path) !== toggled.has(file.path)} onToggle={() => toggle(file.path)} />
      ))}
    </>
  )
}

function omission(file: DirectDiffFileSummary, cut: boolean): StringKey {
  if (file.omitted) return file.omitted === 'secret_file' ? 'directSecretOmitted' : 'directOmitted'
  if (file.isBinary) return 'directBinary'
  if (file.status === 'untracked') return 'directUntracked'
  return cut ? 'directPatchMissing' : 'directNoTextChanges'
}

function DiffFile({ bridge, chatID, file, rows, cut, open, onToggle, onOpenFile }: ViewProps & {
  file: DirectDiffFileSummary; rows: CodeRow[] | undefined; cut: boolean; open: boolean; onToggle: () => void
}) {
  const { path, status, added, removed, omitted } = file
  const statusKey = statusKeys.get(status)
  const editor = openInEditor(editorTitle(bridge.editor), path)
  const isThere = status !== 'deleted' && !omitted
  const firstChange = rows?.find((row) => row.kind === 'added')?.line ?? rows?.find((row) => row.line !== undefined)?.line
  return (
    <section className="direct-diff-file" aria-label={path}>
      <div className="direct-diff-head">
        <button type="button" className="direct-diff-toggle" aria-expanded={open} title={path} onClick={onToggle}>
          <Icon name="chevronRight" size={12} className={'turn-progress-chevron' + (open ? ' open' : '')} />
          <span className="direct-path"><bdi dir="ltr">{path}</bdi></span>
          <span className={'direct-status ' + status}>{statusKey ? s(statusKey) : status}</span>
          {added !== undefined && <span className="direct-count added">+{added}</span>}
          {removed !== undefined && <span className="direct-count removed">−{removed}</span>}
        </button>
        {isThere && (
          <>
            <button type="button" className="icon-button small" aria-label={previewFile(path)} title={previewFile(path)} onClick={() => onOpenFile(path)}><Icon name="document" size={14} /></button>
            <button type="button" className="icon-button small" disabled={bridge.busy} aria-label={editor} title={editor}
              onClick={() => void bridge.open(chatID, { kind: 'editor', file: { path, ...(firstChange ? { line: firstChange } : {}) } })}><Icon name="code" size={14} /></button>
          </>
        )}
      </div>
      {open && (rows?.length ? <Lines bridge={bridge} chatID={chatID} path={path} rows={rows} /> : <p className="direct-note">{s(omission(file, cut))}</p>)}
    </section>
  )
}

// MARK: files

function FolderView({ answer, onOpenFolder, onOpenFile }: {
  answer: Answer & { data?: Awaited<ReturnType<typeof fetchDirectFiles>> }; onOpenFolder: (path: string) => void; onOpenFile: (path: string) => void
}) {
  const { data } = answer
  if (!data) return <Waiting answer={answer} />
  return (
    <>
      {data.truncated && <p className="direct-note cut" role="status">{s('directListCut')}</p>}
      {data.entries.length === 0 && <p className="direct-note">{s('directEmptyFolder')}</p>}
      <ul className="direct-entries">
        {data.entries.map(({ name, path, kind, size }) => (
          <li key={path}>
            <button type="button" className="direct-entry" onClick={() => (kind === 'directory' ? onOpenFolder : onOpenFile)(path)}>
              <Icon name={kind === 'directory' ? 'folder' : isVideo(name) ? 'play' : isImage(name) ? 'image' : 'document'} size={15} />
              <span className="ellipsis">{name}</span>
              {size !== undefined && <span className="direct-size">{formatBytes(size)}</span>}
            </button>
          </li>
        ))}
      </ul>
    </>
  )
}

/** Pretty-printed JSON, or null when `text` is not valid JSON or JSON Lines. It moves only the spaces: `JSON.stringify` would round long numbers. */
export function formatJSON(text: string): string | null {
  try {
    JSON.parse(text)
    return indentJSON(text)
  } catch {
    // Each line may be a value of its own.
  }
  const lines = text.split('\n').filter((line) => line.trim())
  try {
    lines.forEach((line) => JSON.parse(line))
  } catch {
    return null
  }
  return lines.length ? lines.map(indentJSON).join('\n') : null
}

function indentJSON(text: string): string {
  const tokens = text.match(/"(?:\\.|[^"\\])*"|[[\]{},:]|[^\s[\]{},:"]+/g) ?? []
  const opens = (token?: string) => token === '{' || token === '[', closes = (token?: string) => token === '}' || token === ']'
  let depth = 0
  const breakLine = () => '\n' + '  '.repeat(depth)
  return tokens.map((token, index) => {
    if (opens(token)) {
      if (closes(tokens[index + 1])) return token
      depth += 1
      return token + breakLine()
    }
    if (closes(token)) {
      if (opens(tokens[index - 1])) return token
      depth -= 1
      return breakLine() + token
    }
    return token === ',' ? token + breakLine() : token === ':' ? ': ' : token
  }).join('')
}

const headingSlug = (text: string) => text.trim().toLowerCase().replace(/[^\p{L}\p{N}\s_-]/gu, '').replace(/\s/g, '-')

function MarkdownFile({ path, text }: { path: string; text: string }) {
  const lang = language()
  const hasMermaid = hasMermaidFence(text)
  const segments = useMemo(() => (hasMermaid ? splitMarkdownMermaid(text) : null), [hasMermaid, text])
  const segmentHtmls = useMemo(
    () => (segments ? segments.map((segment) => (segment.kind === 'markdown' ? renderMarkdown(segment.text) : '')) : null),
    [segments, lang],
  )
  const html = useMemo(() => (hasMermaid ? '' : renderMarkdown(text)), [hasMermaid, text, lang])
  const onClick = (event: MouseEvent<HTMLElement>) => {
    // A text diagram already scrolls here, so its button of the chat is hidden.
    if (runMarkdownAction(event, [{ id: path, text }], () => {})) return
    const href = (event.target as Element).closest('a')?.getAttribute('href')
    if (!href?.startsWith('#')) return
    // On this page a `#` address is a route of the app.
    event.preventDefault()
    let name = href.slice(1)
    try {
      name = decodeURIComponent(name)
    } catch {
      // Keep it as written.
    }
    const headings = [...event.currentTarget.querySelectorAll('h1, h2, h3, h4, h5, h6')]
    headings.find((heading) => headingSlug(heading.textContent ?? '') === name.toLowerCase())?.scrollIntoView?.({ block: 'start' })
  }
  return (
    <article data-message-id={path} onClick={onClick}>
      {segments && segmentHtmls ? (
        <div className="markdown direct-markdown md">
          {segments.map((segment, index) => (
            segment.kind === 'mermaid' ? (
              <MermaidBlock
                key={`mermaid-${index}`}
                source={segment.source}
                closed={segment.closed}
                streaming={false}
                lang={lang}
              />
            ) : (
              <div key={`md-${index}`} dangerouslySetInnerHTML={{ __html: segmentHtmls[index] }} />
            )
          ))}
        </div>
      ) : (
        <div className="markdown direct-markdown md" dangerouslySetInnerHTML={{ __html: html }} />
      )}
    </article>
  )
}

function BinaryFile({ chatID, path }: { chatID: string; path: string }) {
  const [state, setState] = useState<{ busy: boolean; error?: string }>({ busy: false })
  const download = async () => {
    setState({ busy: true })
    try {
      await downloadDirectFile(chatID, path)
      setState({ busy: false })
    } catch (error) {
      setState({ busy: false, error: codeOf(error) })
    }
  }
  return (
    <div className="direct-binary">
      <p className="direct-note">{s('directBinary')}</p>
      <button type="button" className="button" disabled={state.busy} onClick={() => void download()}><Icon name="download" size={14} />{s('downloadFile')}</button>
      {state.error && <p className="direct-note" role="alert">{s(errorKey(state.error))}</p>}
    </div>
  )
}

const textRows = (text: string) => text.replace(/\n$/, '').split('\n')

function FileView({ bridge, chatID, file, answer }: {
  bridge: DirectBridge; chatID: string; file: FilePlace; answer: Answer & { data?: Awaited<ReturnType<typeof fetchDirectFile>> }
}) {
  const { data } = answer
  const content = useRef<HTMLDivElement>(null)
  // A link to a line means the lines of the file itself.
  const [isSource, setIsSource] = useState(file.line !== undefined)
  const kind = classifyFileLink(file.path)
  const formatted = useMemo(() => {
    if (kind !== 'json' || !data?.content || data.truncated) return null
    const text = formatJSON(data.content)
    return text === null || text.trim() === data.content.trim() ? null : text
  }, [kind, data])
  const rows = useMemo(() => (formatted !== null && !isSource
    // `old` only shows a number: a formatted line is not a line of the file that the editor could open.
    ? textRows(formatted).map((text, index): CodeRow => ({ kind: 'text', old: index + 1, text }))
    : textRows(data?.content ?? '').map((text, index): CodeRow => ({ kind: 'text', line: index + 1, text }))), [data, formatted, isSource])
  const isLoaded = data !== undefined
  useEffect(() => {
    if (isLoaded && file.line) content.current?.querySelector(`[data-line="${file.line}"]`)?.scrollIntoView?.({ block: 'center' })
  }, [isLoaded, file])
  if (!data) return <Waiting answer={answer} />
  if (data.isBinary || data.content === undefined) return <BinaryFile chatID={chatID} path={file.path} />
  if (!data.content) return <p className="direct-note">{s('directEmptyFile')}</p>
  const isMarkdown = kind === 'markdown'
  return (
    <div ref={content}>
      {data.truncated && <p className="direct-note cut" role="status">{s('directFileCut')}</p>}
      {(isMarkdown || formatted !== null) && (
        <div className="direct-view-toggle">
          <div className="segmented" role="group" aria-label={s('fileViewMode')}>
            <button type="button" aria-pressed={!isSource} onClick={() => setIsSource(false)}>{s(isMarkdown ? 'markdownRendered' : 'jsonFormatted')}</button>
            <button type="button" aria-pressed={isSource} onClick={() => setIsSource(true)}>{s(isMarkdown ? 'markdownSource' : 'jsonRaw')}</button>
          </div>
        </div>
      )}
      {isMarkdown && !isSource ? <MarkdownFile path={file.path} text={data.content} />
        : <Lines bridge={bridge} chatID={chatID} path={file.path} rows={rows} target={file.line} />}
    </div>
  )
}

function Breadcrumbs({ path, isFile, onOpenFolder }: { path: string; isFile: boolean; onOpenFolder: (path: string) => void }) {
  const parts = path ? path.split('/') : []
  const crumb = (label: string, target: string, isLast: boolean): ReactNode => (isLast
    ? <span className="direct-crumb" aria-current={isFile ? 'true' : 'location'}>{label}</span>
    : <button type="button" className="direct-crumb" onClick={() => onOpenFolder(target)}>{label}</button>)
  const row = useRef<HTMLElement>(null)
  // A long path keeps its end in view: it names the file.
  useEffect(() => { if (row.current) row.current.scrollLeft = row.current.scrollWidth }, [path])
  return (
    <nav ref={row} className="direct-crumbs" aria-label={s('directPath')}>
      {crumb(s('directRoot'), '', parts.length === 0)}
      {parts.map((part, index) => {
        const target = parts.slice(0, index + 1).join('/')
        return <span key={target} className="direct-crumb-part"><span aria-hidden="true">/</span>{crumb(part, target, index === parts.length - 1)}</span>
      })}
    </nav>
  )
}

// MARK: drawer

interface DrawerProps {
  chatID: string
  file?: FilePlace
  /** Shows only `file`, without the changes and folders around it. */
  fileOnly?: boolean
  onClose: () => void
}

/** Absent without Direct mode, where no such request exists. */
export function DirectFileDrawer({ file, fileOnly = false, ...props }: DrawerProps) {
  const bridge = useDirectBridge()
  return bridge && <Drawer {...props} bridge={bridge} start={file} only={fileOnly && file ? file : null} />
}

function Drawer({ bridge, chatID, start, only, onClose }: { bridge: DirectBridge; chatID: string; start?: FilePlace; only: FilePlace | null; onClose: () => void }) {
  const [tab, setTab] = useState<Tab>(start ? 'files' : 'diff')
  const [folder, setFolder] = useState(start ? folderOf(start.path) : '')
  const [file, setFile] = useState<FilePlace | null>(start && !isMedia(start.path) ? start : null)
  const { shown, problem, loading: mediaLoading, open: openMedia, close: closeMedia } = useMedia(chatID)
  const scroller = useRef<HTMLDivElement>(null)

  const openFolder = (path: string) => {
    closeMedia()
    setTab('files')
    setFile(null)
    setFolder(path)
  }
  const openFile = (path: string) => {
    if (isMedia(path)) return void openMedia(path)
    closeMedia()
    setTab('files')
    setFolder(folderOf(path))
    setFile({ path })
  }
  const first = useRef(start)
  useEffect(() => {
    if (first.current && isMedia(first.current.path)) void openMedia(first.current.path)
  }, [openMedia])

  // The pressed button goes away with the old view, so the keyboard moves to the new one.
  const isMediaOnly = only !== null && file === null
  const view = isMediaOnly ? 'media' : tab === 'diff' ? 'diff' : file ? 'file:' + file.path : 'folder:' + folder
  const lastView = useRef(view)
  useEffect(() => {
    if (lastView.current === view) return
    lastView.current = view
    scroller.current?.scrollTo?.(0, 0)
    if (!document.activeElement?.closest('.direct-tabs')) scroller.current?.focus({ preventScroll: true })
  }, [view])

  const answer = useAnswer<unknown>(view, async () => (isMediaOnly ? null : tab === 'diff' ? fetchDirectDiff(chatID) : file ? fetchDirectFile(chatID, file.path) : fetchDirectFiles(chatID, folder)))
  const editor = file && openInEditor(editorTitle(bridge.editor), nameOf(file.path))
  const size = file && (answer.data as Awaited<ReturnType<typeof fetchDirectFile>> | undefined)?.size
  const notice = bridge.notice?.chat === chatID && bridge.notice.target?.kind === 'editor' ? bridge.notice : null
  return (
    <SheetModal title={only ? nameOf(only.path) : s('directFiles')} className="direct-files" onClose={onClose} footer={tab === 'files' && file && (
      <>
        {typeof size === 'number' && <span className="direct-size">{formatBytes(size)}</span>}
        <button key={file.path} type="button" className="code-copy" onClick={(event) => void copyText(file.path, event.currentTarget)}>{s('copyFilePath')}</button>
        <button type="button" className="button" disabled={bridge.busy} onClick={() => void bridge.open(chatID, { kind: 'editor', file })}>
          <Icon name="code" size={14} />
          <span className="ellipsis">{editor}</span>
        </button>
      </>
    )}>
      <div className="direct-bar">
        {only ? <span className="direct-path" title={only.path}><bdi dir="ltr">{only.path}</bdi></span> : (
          <div className="segmented direct-tabs" role="group" aria-label={s('directFiles')}>
            <button type="button" aria-pressed={tab === 'diff'} onClick={() => setTab('diff')}>{s('directDiffTab')}</button>
            <button type="button" aria-pressed={tab === 'files'} onClick={() => setTab('files')}>{s('directFilesTab')}</button>
          </div>
        )}
        {!isMediaOnly && <button type="button" className="icon-button" disabled={answer.loading} onClick={answer.reload} aria-label={s('directRefresh')} title={s('directRefresh')}><Icon name="refresh" size={15} /></button>}
      </div>
      {tab === 'files' && !only && <Breadcrumbs path={file?.path ?? folder} isFile={file !== null} onOpenFolder={openFolder} />}
      {notice && <Notice bridge={bridge} notice={notice} />}
      {mediaLoading && <p className="direct-note" role="status"><span className="spinner small" aria-hidden="true" /> {s('loading')}</p>}
      {problem && <p className="direct-note" role="alert">{nameOf(problem.path)}: {s(errorKey(problem.code))} <button type="button" className="turn-details-link" onClick={() => void openMedia(problem.path)}>{s('tryAgain')}</button></p>}
      <div ref={scroller} className="direct-scroll" tabIndex={-1}>
        {isMediaOnly ? null : tab === 'diff' ? <DiffView answer={answer as Parameters<typeof DiffView>[0]['answer']} bridge={bridge} chatID={chatID} onOpenFile={openFile} />
          : file ? <FileView key={file.path} answer={answer as Parameters<typeof FileView>[0]['answer']} bridge={bridge} chatID={chatID} file={file} />
            : <FolderView answer={answer as Parameters<typeof FolderView>[0]['answer']} onOpenFolder={openFolder} onOpenFile={openFile} />}
      </div>
      {shown && createPortal(<ImageLightbox items={[shown]} index={0} onIndex={() => {}} onClose={isMediaOnly ? onClose : closeMedia} />, document.body)}
    </SheetModal>
  )
}

/** One image or video in the viewer. An image is loaded whole, a video streams from its link. */
function useMedia(chatID: string) {
  const [shown, setShown] = useState<ShownImage | null>(null)
  const [problem, setProblem] = useState<{ path: string; code: string } | null>(null)
  const [loading, setLoading] = useState(false)
  const request = useRef(0)
  const close = useCallback(() => {
    request.current += 1
    setShown(null)
    setProblem(null)
    setLoading(false)
  }, [])
  const open = useCallback(async (path: string) => {
    close()
    const id = request.current
    setLoading(true)
    try {
      const image = { id: path, name: nameOf(path), mimeType: '', data: '' }
      let next: ShownImage
      if (isVideo(path)) {
        const link = async () => (await fetchDirectMediaToken(chatID, path)).url
        next = { image: { ...image, video: true }, url: '', videoSrc: await link(), renewVideoSrc: link }
      } else {
        const blob = await fetchDirectMedia(chatID, path)
        if (id !== request.current) return
        next = { image: { ...image, mimeType: blob.type }, url: URL.createObjectURL(blob) }
      }
      if (id === request.current) setShown(next)
    } catch (error) {
      if (id === request.current) setProblem({ path, code: codeOf(error) })
    }
    if (id === request.current) setLoading(false)
  }, [chatID, close])
  useEffect(() => () => { request.current += 1 }, [])
  const url = shown?.url
  useEffect(() => () => { if (url) URL.revokeObjectURL(url) }, [url])
  return { shown, problem, loading, open, close }
}
