/** Line icons drawn after the SF Symbols the Mac app uses, so the site needs no icon font. Decorative by default. */
export type IconName =
  | 'home' | 'sidebar' | 'compose' | 'search' | 'folder' | 'folderFill' | 'chevronRight' | 'arrowUp' | 'stop' | 'globe' | 'mail'
  | 'signOut' | 'copy' | 'check' | 'sparkle' | 'lock' | 'lockOpen' | 'desktop' | 'bubbles' | 'warning' | 'diamond'
  | 'hourglass' | 'close' | 'arrowDown' | 'tray' | 'cpu' | 'person' | 'phone' | 'interrupt'
  | 'sun' | 'moon' | 'paperclip' | 'audio' | 'image' | 'download' | 'external' | 'pencil' | 'pin' | 'bell' | 'bellOff' | 'link' | 'mic' | 'refresh' | 'calendar' | 'play' | 'document' | 'more' | 'gear' | 'terminal' | 'gauge' | 'sliders' | 'calendarClock' | 'archiveBox'
  | 'repeat' | 'archive' | 'trash' | 'branch' | 'clock' | 'pause' | 'question'
  | 'code' | 'diff' | 'checklist' | 'circle' | 'circleHalf' | 'checkCircle' | 'minusCircle' | 'xCircle'

const paths: Record<IconName, string> = {
  home: 'M2 7.6 8 2.4l6 5.2M3.6 6.4v6.2a1 1 0 0 0 1 1h6.8a1 1 0 0 0 1-1V6.4M6.5 13.4V9.8h3v3.6',
  sidebar: 'M2.5 3.5h11a1 1 0 0 1 1 1v7a1 1 0 0 1-1 1h-11a1 1 0 0 1-1-1v-7a1 1 0 0 1 1-1ZM6 3.5v9M3.3 5.6h1.3M3.3 7.4h1.3',
  compose: 'M13.6 2.4a1.4 1.4 0 0 1 0 2L8 10l-2.3.6.6-2.3 5.6-5.6a1.4 1.4 0 0 1 1.7-.3ZM12 8.6V12.5a1 1 0 0 1-1 1H3.5a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1h3.9',
  search: 'M7 12A5 5 0 1 0 7 2a5 5 0 0 0 0 10ZM10.6 10.6 14 14',
  folder: 'M1.8 4.2a1 1 0 0 1 1-1h3.4l1.5 1.5h5.5a1 1 0 0 1 1 1v6.6a1 1 0 0 1-1 1H2.8a1 1 0 0 1-1-1V4.2Z',
  folderFill: 'M1.8 4.2a1 1 0 0 1 1-1h3.4l1.5 1.5h5.5a1 1 0 0 1 1 1v6.6a1 1 0 0 1-1 1H2.8a1 1 0 0 1-1-1V4.2Z',
  chevronRight: 'M6 3.5 10.5 8 6 12.5',
  arrowUp: 'M8 13V3.4M3.8 7.4 8 3.2l4.2 4.2',
  stop: 'M4.5 4.5h7v7h-7z',
  globe: 'M8 14.2A6.2 6.2 0 1 0 8 1.8a6.2 6.2 0 0 0 0 12.4ZM1.9 8h12.2M8 1.8c1.7 1.7 2.5 3.8 2.5 6.2S9.7 12.5 8 14.2C6.3 12.5 5.5 10.4 5.5 8S6.3 3.5 8 1.8Z',
  mail: 'M2.2 3.8h11.6a1 1 0 0 1 1 1v6.4a1 1 0 0 1-1 1H2.2a1 1 0 0 1-1-1V4.8a1 1 0 0 1 1-1ZM2 4.6l6 4.2 6-4.2',
  signOut: 'M9.5 3V2.5a1 1 0 0 0-1-1h-5a1 1 0 0 0-1 1v11a1 1 0 0 0 1 1h5a1 1 0 0 0 1-1V13M6.5 8h8M12 5.5 14.5 8 12 10.5',
  copy: 'M5.5 5.5V3a1 1 0 0 1 1-1H13a1 1 0 0 1 1 1v6.5a1 1 0 0 1-1 1h-2.5M3 5.5h6.5a1 1 0 0 1 1 1V13a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1V6.5a1 1 0 0 1 1-1Z',
  check: 'M3 8.5 6.4 12 13 4.5',
  sparkle: 'M8 1.5c.5 3.4 1.6 4.8 5.5 6.5-3.9 1.7-5 3.1-5.5 6.5-.5-3.4-1.6-4.8-5.5-6.5 3.9-1.7 5-3.1 5.5-6.5Z',
  lock: 'M4 7.2h8a1 1 0 0 1 1 1v5a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1v-5a1 1 0 0 1 1-1ZM5.3 7.2V5.1a2.7 2.7 0 0 1 5.4 0v2.1',
  lockOpen: 'M4 7.2h8a1 1 0 0 1 1 1v5a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1v-5a1 1 0 0 1 1-1ZM5.3 7.2V5.1a2.7 2.7 0 0 1 5.2-1',
  desktop: 'M2.5 2.5h11a1 1 0 0 1 1 1v6.5a1 1 0 0 1-1 1h-11a1 1 0 0 1-1-1V3.5a1 1 0 0 1 1-1ZM6 14h4M8 11v3',
  bubbles: 'M2 3.2a1 1 0 0 1 1-1h6.5a1 1 0 0 1 1 1v4a1 1 0 0 1-1 1H5.2L3 10V8.2H3a1 1 0 0 1-1-1v-4ZM12.2 5.5h.8a1 1 0 0 1 1 1v4a1 1 0 0 1-1 1v1.8l-2.2-1.8H7.5a1 1 0 0 1-1-1V10',
  warning: 'M7.1 2.4a1 1 0 0 1 1.8 0l5.5 10a1 1 0 0 1-.9 1.5H2.5a1 1 0 0 1-.9-1.5l5.5-10ZM8 6v3.3M8 11.4v.2',
  diamond: 'M7.3 1.7a1 1 0 0 1 1.4 0l5.6 5.6a1 1 0 0 1 0 1.4l-5.6 5.6a1 1 0 0 1-1.4 0L1.7 8.7a1 1 0 0 1 0-1.4l5.6-5.6ZM8 4.8v3.8M8 10.8v.2',
  hourglass: 'M4 1.8h8M4 14.2h8M5 1.8v2.4L8 8l3-3.8V1.8M5 14.2v-2.4L8 8l3 3.8v2.4',
  close: 'M4 4l8 8M12 4l-8 8',
  arrowDown: 'M8 3v9.6M3.8 8.6 8 12.8l4.2-4.2',
  tray: 'M1.8 9.2 3.6 3.4a1 1 0 0 1 1-.7h6.8a1 1 0 0 1 1 .7l1.8 5.8v3.3a1 1 0 0 1-1 1H2.8a1 1 0 0 1-1-1V9.2Zm0 0h3.6l.8 1.6h3.6l.8-1.6h3.6',
  cpu: 'M4.5 4.5h7v7h-7zM6.5 2v2.5M9.5 2v2.5M6.5 11.5V14M9.5 11.5V14M2 6.5h2.5M2 9.5h2.5M11.5 6.5H14M11.5 9.5H14',
  person: 'M8 7.5a2.7 2.7 0 1 0 0-5.4 2.7 2.7 0 0 0 0 5.4ZM2.8 14c.4-2.7 2.5-4.4 5.2-4.4s4.8 1.7 5.2 4.4',
  phone: 'M5 1.5h6a1 1 0 0 1 1 1v11a1 1 0 0 1-1 1H5a1 1 0 0 1-1-1v-11a1 1 0 0 1 1-1ZM7 12.5h2',
  interrupt: 'M3 3v10M7 8h6.5M10.5 5l3 3-3 3',
  sun: 'M8 11a3 3 0 1 0 0-6 3 3 0 0 0 0 6ZM8 1.5v1.6M8 12.9v1.6M1.5 8h1.6M12.9 8h1.6M3.4 3.4l1.1 1.1M11.5 11.5l1.1 1.1M12.6 3.4l-1.1 1.1M4.5 11.5l-1.1 1.1',
  moon: 'M12.7 9.9A5.4 5.4 0 0 1 6.1 3.3 5.7 5.7 0 1 0 12.7 9.9Z',
  paperclip: 'M11.6 6.7 6.8 11.5a2.4 2.4 0 0 1-3.4-3.4l5.8-5.8a1.6 1.6 0 0 1 2.3 2.3L6 10.1a.8.8 0 0 1-1.1-1.1l4.6-4.6',
  audio: 'M3 6.5v3M6 4v8M9 2.5v11M12 5v6M14.5 7v2',
  image: 'M2.5 3.2h11a1 1 0 0 1 1 1v7.6a1 1 0 0 1-1 1h-11a1 1 0 0 1-1-1V4.2a1 1 0 0 1 1-1ZM2.5 11l3.2-3.2 2.4 2.4 2-2 3.4 2.8M5.8 6a.7.7 0 1 0 0 .1',
  download: 'M8 2.5v7.6M4.8 7.2 8 10.4l3.2-3.2M2.8 12.8h10.4',
  external: 'M9.5 2.5h4v4M13.5 2.5 7.5 8.5M12 9v3.5a1 1 0 0 1-1 1H3.5a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1H7',
  pencil: 'M11.6 2.4a1.5 1.5 0 0 1 2.1 2.1L5.8 12.4l-3.1.9.9-3.1 8-7.8Z',
  pin: 'M9.8 2.2 13.8 6.2l-1.4 1.4-1.2-.3-2.5 2.5.4 1.8-1.2 1.2-2.7-2.7-2.5 2.5-.9-.9 2.5-2.5-2.7-2.7 1.2-1.2 1.8.4 2.5-2.5-.3-1.2 1.4-1.4Z',
  bell: 'M8 2a4 4 0 0 0-4 4v2.6L2.7 11a.7.7 0 0 0 .6 1h9.4a.7.7 0 0 0 .6-1L12 8.6V6a4 4 0 0 0-4-4ZM6.4 12a1.7 1.7 0 0 0 3.2 0',
  bellOff: 'M2.2 2.2 13.8 13.8M11.6 12H3.3a.7.7 0 0 1-.6-1L4 8.6V6c0-.6.1-1.2.4-1.7M6.3 2.4A4 4 0 0 1 12 6v2.6l.6 1M6.4 12a1.7 1.7 0 0 0 3.2 0',
  link: 'M6.5 5.2H4.8a2.8 2.8 0 0 0 0 5.6h1.7M9.5 5.2h1.7a2.8 2.8 0 0 1 0 5.6H9.5M5.8 8h4.4',
  mic: 'M8 2a2.2 2.2 0 0 0-2.2 2.2v3.6a2.2 2.2 0 0 0 4.4 0V4.2A2.2 2.2 0 0 0 8 2ZM4 7.8a4 4 0 0 0 8 0M8 11.8V14M5.8 14h4.4',
  refresh: 'M13.2 8a5.2 5.2 0 1 1-1.3-3.5M13.2 2.5v2.7h-2.7',
  calendar: 'M3 3.5h10a1 1 0 0 1 1 1v8a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1v-8a1 1 0 0 1 1-1ZM2 6.5h12M5.2 2v2.5M10.8 2v2.5',
  document: 'M4 1.8h5l3.5 3.5v8.9H4V1.8ZM9 1.8v3.5h3.5M6 8.5h4.5M6 11h4.5',
  play: 'M5 3.2v9.6L12.5 8 5 3.2Z',
  gear: 'M8 10.2a2.2 2.2 0 1 0 0-4.4 2.2 2.2 0 0 0 0 4.4ZM6.9 1.8h2.2l.4 1.8 1.2.7 1.8-.6 1.1 1.9-1.4 1.3v1.4l1.4 1.3-1.1 1.9-1.8-.6-1.2.7-.4 1.8H6.9l-.4-1.8-1.2-.7-1.8.6-1.1-1.9 1.4-1.3V6.9L2.4 5.6l1.1-1.9 1.8.6 1.2-.7.4-1.8Z',
  more: 'M3.5 8h.01M8 8h.01M12.5 8h.01',
  terminal: 'M2.2 3.2h11.6a1 1 0 0 1 1 1v7.6a1 1 0 0 1-1 1H2.2a1 1 0 0 1-1-1V4.2a1 1 0 0 1 1-1ZM4.5 6.3 6.8 8 4.5 9.7M8.2 9.8h3.2',
  gauge: 'M3.5 12.6a6.2 6.2 0 1 1 9 0M8 9.6a1.2 1.2 0 1 0 0-2.4 1.2 1.2 0 0 0 0 2.4ZM8.9 7.5l2-2',
  sliders: 'M2 5h6.2M12 5h2M10.1 6.9a1.9 1.9 0 1 0 0-3.8 1.9 1.9 0 0 0 0 3.8ZM2 11h2M7.8 11H14M5.9 12.9a1.9 1.9 0 1 0 0-3.8 1.9 1.9 0 0 0 0 3.8Z',
  calendarClock: 'M13.8 5.4v-.8a1.4 1.4 0 0 0-1.4-1.4H3.6a1.4 1.4 0 0 0-1.4 1.4v7.6a1.4 1.4 0 0 0 1.4 1.4h2.2M2.2 6.4H7M5.2 1.8v2.6M10.8 1.8v2.6M11 14.4a3.4 3.4 0 1 0 0-6.8 3.4 3.4 0 0 0 0 6.8ZM11 9.4V11l1.1.8',
  archiveBox: 'M2.8 2.4h10.4a1 1 0 0 1 1 1v1.4a1 1 0 0 1-1 1H2.8a1 1 0 0 1-1-1V3.4a1 1 0 0 1 1-1ZM2.9 5.8v6a1.8 1.8 0 0 0 1.8 1.8h6.6a1.8 1.8 0 0 0 1.8-1.8v-6M8 7.8v3.6M6.4 9.9 8 11.5l1.6-1.6',
  repeat: 'M2.6 7.4V6.2a2 2 0 0 1 2-2h8.6M10.8 1.8l2.4 2.4-2.4 2.4M13.4 8.6v1.2a2 2 0 0 1-2 2H2.8M5.2 14.2l-2.4-2.4 2.4-2.4',
  archive: 'M2.3 2.8h11.4a.8.8 0 0 1 .8.8v1.9a.8.8 0 0 1-.8.8H2.3a.8.8 0 0 1-.8-.8V3.6a.8.8 0 0 1 .8-.8ZM2.8 6.3v5.9a1 1 0 0 0 1 1h8.4a1 1 0 0 0 1-1V6.3M6.4 8.8h3.2',
  trash: 'M2.5 4.2h11M6 4.2V2.8a.8.8 0 0 1 .8-.8h2.4a.8.8 0 0 1 .8.8v1.4M3.9 4.2l.6 8.9a1 1 0 0 0 1 .9h5a1 1 0 0 0 1-.9l.6-8.9M6.7 7v4.2M9.3 7v4.2',
  branch: 'M4.5 5.4v5.2M4.5 5.4a1.7 1.7 0 1 0 0-3.4 1.7 1.7 0 0 0 0 3.4ZM4.5 14a1.7 1.7 0 1 0 0-3.4 1.7 1.7 0 0 0 0 3.4ZM11.5 6.4a1.7 1.7 0 1 0 0-3.4 1.7 1.7 0 0 0 0 3.4ZM11.5 6.4c0 2.6-2.4 3-7 3.4',
  clock: 'M8 14.2A6.2 6.2 0 1 0 8 1.8a6.2 6.2 0 0 0 0 12.4ZM8 4.6V8l2.4 1.6',
  pause: 'M8 14.2A6.2 6.2 0 1 0 8 1.8a6.2 6.2 0 0 0 0 12.4ZM6.4 5.8v4.4M9.6 5.8v4.4',
  question: 'M8 14.2A6.2 6.2 0 1 0 8 1.8a6.2 6.2 0 0 0 0 12.4ZM6.2 6.4a1.8 1.8 0 1 1 2.6 1.6c-.5.3-.8.6-.8 1.2M8 11.3v.1',
  code: 'M5.4 4.4 1.9 8l3.5 3.6M10.6 4.4 14.1 8l-3.5 3.6M9.1 3.2 6.9 12.8',
  diff: 'M4 1.8h5l3.5 3.5v8.9H4V1.8ZM9 1.8v3.5h3.5M6.3 7.6h3.4M8 5.9v3.4M6.3 11.6h3.4',
  checklist: 'M1.8 4.2 3 5.4 5.2 3M1.8 10.8 3 12l2.2-2.4M8 4.5h6.2M8 11.2h6.2',
  circle: 'M8 13.7A5.7 5.7 0 1 0 8 2.3a5.7 5.7 0 0 0 0 11.4Z',
  // The strokes overlap, so the left half looks solid.
  circleHalf: 'M8 13.7A5.7 5.7 0 1 0 8 2.3a5.7 5.7 0 0 0 0 11.4ZM8 2.5v11M6.7 2.8v10.4M5.4 3.4v9.2M4.1 4.4v7.2M3 6v4',
  checkCircle: 'M8 13.7A5.7 5.7 0 1 0 8 2.3a5.7 5.7 0 0 0 0 11.4ZM5.4 8.2 7.2 10l3.5-3.9',
  minusCircle: 'M8 13.7A5.7 5.7 0 1 0 8 2.3a5.7 5.7 0 0 0 0 11.4ZM5.6 8h4.8',
  xCircle: 'M8 13.7A5.7 5.7 0 1 0 8 2.3a5.7 5.7 0 0 0 0 11.4ZM6 6l4 4M10 6l-4 4',
}

const filled = new Set<IconName>(['folderFill', 'stop', 'sparkle', 'moon', 'play'])

export function Icon({ name, size = 16, label, className }: { name: IconName; size?: number; label?: string; className?: string }) {
  const fill = filled.has(name)
  return (
    <svg className={'icon' + (className ? ' ' + className : '')} width={size} height={size} viewBox="0 0 16 16"
      fill={fill ? 'currentColor' : 'none'} stroke="currentColor" strokeWidth={fill ? 1.2 : 1.5} strokeLinecap="round" strokeLinejoin="round"
      role={label ? 'img' : undefined} aria-label={label} aria-hidden={label ? undefined : true} focusable="false">
      <path d={paths[name]} />
    </svg>
  )
}
