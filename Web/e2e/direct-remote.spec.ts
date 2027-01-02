// Direct Tailscale mode on the built page (`npm run build` first), in Chromium and WebKit against a fake Mac.
import { createServer } from 'node:http'
import type { AddressInfo } from 'node:net'
import type { Page } from '@playwright/test'
import { bridgeId, chatId, FakeDirectServer, longFile, pairingCode, projectId, runningRunId } from './fakeDirectServer.ts'
import { captureScreen, collectErrors, chatRoute, expect, expectNoOverflowX, openPreview, openSidebar, test as base } from './helpers.ts'

const test = base.extend<{ mac: FakeDirectServer; origin: string }>({
  mac: async ({}, use) => { await use(new FakeDirectServer()) },
  origin: async ({ mac, page }, use) => {
    const origin = await mac.start()
    await use(origin)
    // Otherwise the page reports the lost server as an error.
    await page.goto('about:blank')
    await mac.stop()
  },
})

const strip = (page: Page) => page.locator('.dev-servers')
const alert = (page: Page) => strip(page).getByRole('alert')

/** Pairs this browser through the page and opens the chat. */
async function pair(page: Page, origin: string): Promise<void> {
  await page.goto(origin + '/#/pair')
  await page.locator('input[name="pair-code"]').fill(pairingCode)
  await page.getByRole('button', { name: 'Pair', exact: true }).click()
  await expect(page.locator('main.main')).toBeVisible()
  await page.goto(origin + '/' + chatRoute(chatId))
  await expect(page.locator('.composer-input')).toBeVisible()
  await expect(page.locator('.message.assistant')).toBeVisible()
}

/** The whole composer is inside the window, and the transcript keeps room above it. */
async function expectComposerInView(page: Page): Promise<void> {
  const { height } = page.viewportSize()!
  const dock = (await page.locator('.dock').boundingBox())!, transcript = (await page.locator('.transcript').boundingBox())!
  expect(dock.y + dock.height).toBeLessThanOrEqual(height + 0.5)
  expect((await page.locator('.composer-input').boundingBox())!.y).toBeGreaterThan(0)
  expect(transcript.height).toBeGreaterThan(200)
  await expectNoOverflowX(page)
}

test('boots into pairing without the cloud, and needs both secrets', async ({ page, mac, origin }) => {
  const foreign: string[] = []
  page.on('request', (request) => { if (new URL(request.url()).origin !== origin && !request.url().startsWith('data:')) foreign.push(request.url()) })
  await page.goto(origin + '/')
  await expect(page.locator('input[name="pair-code"]')).toBeVisible()
  expect(mac.requests.filter(({ call }) => call.includes('/api/') || call.includes('.well-known'))).toEqual([])

  await pair(page, origin)
  await expect.poll(() => mac.signedInSockets).toBeGreaterThan(0)
  // The browser sends the cookie to every port of the host, so alone it must not be enough.
  expect((await page.request.get(origin + '/api/v1/snapshot')).status()).toBe(401)
  expect(await page.evaluate(async () => (await navigator.serviceWorker?.getRegistrations())?.length ?? 0)).toBe(0)
  expect(mac.requests.some(({ call }) => call.endsWith('/sw.js'))).toBe(false)
  expect(foreign).toEqual([])
})

test('keeps eight servers in one strip, with the composer in view', async ({ page, mac, origin }, testInfo) => {
  mac.servers = Array.from({ length: 8 }, (_, index) => ({ name: index === 1 ? 'a-dev-server-with-a-long-name' : 'next', port: 3000 + index }))
  mac.mappings = [
    { remotePort: 3000, localPort: 3000, status: 'exact' },
    { remotePort: 3001, localPort: 43_001, status: 'fallback', conflictOwner: 'same_user', conflictPid: 812, conflictName: 'node' },
    { remotePort: 3002, localPort: 3002, status: 'cap_queued' },
  ]
  await pair(page, origin)
  await expect(strip(page).locator('.dev-server')).toHaveCount(4)
  await expect(strip(page).locator('a').nth(1)).toHaveAttribute('title', /node \(PID 812\)/)
  await expect(strip(page).locator('a').nth(1)).toContainText(':3001 → :43001')
  await expect(strip(page)).toContainText('queued')
  await expectComposerInView(page)
  await page.getByRole('button', { name: 'More servers: 5' }).click()
  const popover = page.locator('.dev-servers-popover')
  await expect(popover.locator('.dev-server')).toHaveCount(5)
  const box = (await popover.boundingBox())!
  expect(box.x).toBeGreaterThanOrEqual(0)
  expect(box.x + box.width).toBeLessThanOrEqual(page.viewportSize()!.width)
  // Nothing covers the list.
  await popover.locator('.dev-server').last().click({ trial: true })
  await expectComposerInView(page)
  await captureScreen(page, testInfo, 'direct-overflow')
  await page.keyboard.press('Escape')
  await expect(popover).toHaveCount(0)

  mac.servers = []
  mac.publish()
  await expect(strip(page)).toHaveCount(0)
})

test('opens a forwarded page at once, and asks the bridge for the others', async ({ page, mac, origin, context }) => {
  const dev = createServer((_, response) => { response.end('dev page') })
  await new Promise<void>((done) => dev.listen(0, done))
  try {
    const { port } = dev.address() as AddressInfo
    mac.mappings = [{ remotePort: 3000, localPort: port, status: 'fallback' }]
    mac.servers = [{ name: 'next', port: 3000 }]
    mac.answer = 'Open http://127.0.0.1:3000/a?b=1 or [the admin page](http://localhost:9100/admin).\n\n[bad](vscode://file/x) [bad](switchboard://wake)'
    await pair(page, origin)
    const message = page.locator('.message.assistant .markdown')
    const mapped = message.getByRole('link', { name: 'http://127.0.0.1:3000/a?b=1' })
    await expect(mapped).toHaveAttribute('href', `http://localhost:${port}/a?b=1`)
    await expect(mapped).toHaveAttribute('target', '_blank')
    await expect(mapped).toHaveAttribute('rel', 'noopener noreferrer nofollow')
    await expect(message.locator('a[href^="vscode"], a[href^="switchboard"]')).toHaveCount(0)
    const opened = context.waitForEvent('page')
    await mapped.click()
    const tab = await opened
    await expect(tab.locator('body')).toHaveText('dev page')
    expect(tab.url()).toBe(`http://localhost:${port}/a?b=1`)
    await tab.close()
    expect(mac.calls('/api/v1/bridge/open')).toEqual([])

    await message.getByRole('button', { name: 'the admin page' }).click()
    await expect.poll(() => mac.calls('/api/v1/bridge/open')).toEqual([{ bridgeDeviceId: bridgeId, kind: 'preview', port: 9100, path: '/admin' }])
    mac.ack = { status: 'approval_required' }
    await expect(message.getByRole('button', { name: 'the admin page' })).toBeEnabled()
    await expect(page.getByRole('button', { name: 'Open a terminal in the chat folder' })).toBeEnabled()
    await message.getByRole('button', { name: 'the admin page' }).click()
    await expect(alert(page)).toContainText('Confirm this port in the Switchboard Bridge menu')
  } finally {
    dev.closeAllConnections()
    dev.close()
  }
})

test('opens the terminal and the editor, with links when the bridge stays silent', async ({ page, mac, origin }, testInfo) => {
  await pair(page, origin)
  const terminal = page.getByRole('button', { name: 'Open a terminal in the chat folder' })
  const editor = page.getByRole('button', { name: 'Open the chat folder in VS Code' })
  await terminal.click()
  await expect.poll(() => mac.calls('/api/v1/bridge/open')).toEqual([{ bridgeDeviceId: bridgeId, kind: 'terminal', chatId }])
  await expect(terminal).toBeEnabled()
  await expect(strip(page)).toHaveCount(0)

  mac.ack = { status: 'timeout' }
  await editor.click()
  await expect(editor).toBeDisabled()
  await expect(alert(page).getByRole('link')).toHaveAttribute('href', 'vscode://vscode-remote/ssh-remote+me@studio.example.ts.net/work/app')
  expect(mac.calls('/api/v1/bridge/open').at(-1)).toEqual({ bridgeDeviceId: bridgeId, kind: 'editor', chatId, editor: 'vscode' })
  await expectComposerInView(page)
  await captureScreen(page, testInfo, 'direct-timeout')
  await terminal.click()
  await expect(alert(page).getByRole('link')).toHaveAttribute('href', `switchboard://terminal?chat=${chatId}`)
  await page.getByRole('button', { name: 'Dismiss' }).click()
  await expect(strip(page)).toHaveCount(0)
})

test('links this browser, and explains an absent bridge', async ({ page, mac, origin }, testInfo) => {
  mac.servers = [{ name: 'next', port: 3000 }, { name: 'vite', port: 5173 }]
  mac.mappings = [{ remotePort: 3000, localPort: 3000, status: 'exact' }]
  mac.bridgeState = 'bridge_unlinked'
  mac.bridges = [{ ...mac.bridges[0]!, isLinked: false }]
  await pair(page, origin)
  await expect(strip(page)).toContainText('Bridge on MacBook Pro is not linked to this browser')
  await expect(strip(page).locator('a')).toHaveCount(0)
  await expectComposerInView(page)
  await page.getByRole('button', { name: 'Link this browser' }).click()
  await expect(strip(page).locator('a')).toHaveAttribute('href', 'http://localhost:3000/')
  expect(mac.calls('/api/v1/bridge/link')).toEqual([{ bridgeDeviceId: bridgeId }])

  mac.bridgeState = 'bridge_offline'
  mac.bridges = []
  // The page asks for the state of the bridge when it comes to the front.
  await page.evaluate(() => { document.dispatchEvent(new Event('visibilitychange')) })
  await expect(page.getByRole('link', { name: 'Launch Bridge' })).toHaveAttribute('href', 'switchboard://wake')
  await expectComposerInView(page)
  await captureScreen(page, testInfo, 'direct-offline')
  await page.getByRole('button', { name: 'Set up…' }).click()
  const sheet = page.getByRole('dialog', { name: 'Bridge for the MacBook' })
  await expect(sheet).toContainText('ssh -N -L 3000:localhost:3000 -L 5173:localhost:5173 me@studio.example.ts.net')
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'direct-setup')
})

test('shows changes, files and images of the chat folder in a drawer', async ({ page, mac, origin }, testInfo) => {
  await pair(page, origin)
  await page.getByRole('button', { name: 'Files and changes' }).click()
  const drawer = page.getByRole('dialog', { name: 'Files and changes' }), lightbox = page.locator('.lightbox')
  await expect(drawer.locator('.direct-line.added')).toContainText('+const title')
  await expect(drawer).toContainText('Secret file: its changes are hidden.')
  await expect(drawer).toContainText('only a part is shown')
  await expect.poll(async () => { const box = (await drawer.boundingBox())!; return Math.round(box.x + box.width) }).toBe(page.viewportSize()!.width)
  await expectComposerInView(page)
  await captureScreen(page, testInfo, 'direct-diff')
  await drawer.getByRole('button', { name: `Open ${longFile} in VS Code` }).click()
  await expect.poll(() => mac.calls('/api/v1/bridge/open')).toEqual([{ bridgeDeviceId: bridgeId, kind: 'editor', chatId, editor: 'vscode', path: longFile, line: 701 }])

  await drawer.getByRole('button', { name: `Show ${longFile}` }).click()
  await expect(drawer.locator('.direct-line')).toHaveCount(1200)
  await expect(drawer.locator('.direct-crumbs [aria-current]')).toBeInViewport({ ratio: 0.9 })
  await expectComposerInView(page)
  await captureScreen(page, testInfo, 'direct-file')
  const line = drawer.locator('[data-line="1150"]')
  await line.scrollIntoViewIfNeeded()
  await line.click()
  await expect.poll(() => mac.calls('/api/v1/bridge/open').at(-1)).toEqual({ bridgeDeviceId: bridgeId, kind: 'editor', chatId, editor: 'vscode', path: longFile, line: 1150 })

  await drawer.getByRole('button', { name: 'Chat folder' }).click()
  await expect(drawer.getByRole('button', { name: 'src' })).toBeVisible()
  await captureScreen(page, testInfo, 'direct-folder')
  await drawer.getByRole('button', { name: 'shot.png' }).click()
  await expect(lightbox).toHaveCount(1)
  await expect.poll(() => lightbox.locator('img').evaluate((image: HTMLImageElement) => image.naturalWidth)).toBe(192)
  // The viewer stands above the drawer.
  await lightbox.getByRole('button', { name: 'Close' }).click({ trial: true })
  await captureScreen(page, testInfo, 'direct-image')
  await page.keyboard.press('Escape')
  await expect(lightbox).toHaveCount(0)
  await expect(drawer).toBeVisible()
  await page.keyboard.press('Escape')
  await expect(drawer).toHaveCount(0)
  await expectComposerInView(page)
})

test('opens Markdown and JSON of an answer in a viewer of one file, and copies the path', async ({ page, mac, origin }, testInfo) => {
  await page.addInitScript(() => {
    Object.defineProperty(navigator, 'clipboard', { value: { writeText: async (text: string) => { (window as unknown as { copied: string }).copied = text } } })
  })
  const copied = () => page.evaluate(() => (window as unknown as { copied: string }).copied)
  mac.answer = 'See [the plan](/work/app/docs/plan.md), `docs/plan.md:3` and [config](file:///work/app/data/config.json).'
  await pair(page, origin)
  const message = page.locator('.message.assistant .markdown')
  await expect(message.locator('a')).toHaveCount(0)
  await message.locator('.md-file-copy').first().click()
  expect(await copied()).toBe('/work/app/docs/plan.md')
  await captureScreen(page, testInfo, 'direct-file-links')

  await message.getByRole('button', { name: 'the plan' }).click()
  const plan = page.getByRole('dialog', { name: 'plan.md' })
  await expect(plan.getByRole('heading', { name: 'Release plan' })).toBeVisible()
  await expect(plan.locator('.direct-markdown table')).toBeVisible()
  await expect(plan.locator('.direct-markdown img, .direct-tabs, .direct-crumbs')).toHaveCount(0)
  // The other links of the file are text: neither scripts nor addresses of this page.
  await expect(plan.locator('.direct-markdown a[href]')).toHaveCount(1)
  await plan.getByRole('link', { name: 'up' }).click()
  await expect(plan).toBeVisible()
  expect(page.context().pages()).toHaveLength(1)
  await plan.getByRole('button', { name: 'Copy section' }).click()
  expect(await copied()).toContain('# Release plan')
  await plan.getByRole('button', { name: 'Copy path' }).click()
  expect(await copied()).toBe('/work/app/docs/plan.md')
  await expect(plan.locator('.modal-sheet-footer')).toBeInViewport({ ratio: 0.95 })
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'direct-markdown')
  await page.keyboard.press('Escape')
  await expect(plan).toHaveCount(0)

  await message.getByRole('button', { name: 'docs/plan.md:3', exact: true }).click()
  await expect(plan.locator('.direct-line.target')).toContainText('- [x] **Build** it')
  await page.keyboard.press('Escape')
  await message.getByRole('button', { name: 'config' }).click()
  const config = page.getByRole('dialog', { name: 'config.json' })
  await expect(config.locator('.direct-text').nth(2)).toHaveText('  "id": 12345678901234567890,')
  await captureScreen(page, testInfo, 'direct-json')
  await config.getByRole('button', { name: 'Raw' }).click()
  await expect(config.locator('.direct-text')).toHaveCount(1)
})

test('opens a PDF in a tab and downloads a DOCX', async ({ page, mac, origin, context }) => {
  mac.answer = '[spec](docs/spec.pdf) and [letter](/work/app/docs/letter.docx)'
  await pair(page, origin)
  const message = page.locator('.message.assistant .markdown')
  // Headless browsers may download a PDF instead of showing it, so the request of the tab is the proof.
  const asked = context.waitForEvent('request', (request) => request.url().includes('/api/v1/media-signed?path=docs%2Fspec.pdf'))
  const opened = context.waitForEvent('page')
  await message.getByRole('button', { name: 'spec' }).click()
  const tab = await opened
  expect((await asked).isNavigationRequest()).toBe(true)
  await tab.close()

  const download = page.waitForEvent('download')
  await message.getByRole('button', { name: 'letter' }).click()
  expect((await download).suggestedFilename()).toBe('letter.docx')
  await expect(page.locator('.direct-file-notice')).toHaveCount(0)
})

test('opens a page of the project in a tab, away from the cookie, storage and API of the app', async ({ page, mac, origin, context }, testInfo) => {
  mac.answer = 'Open [the page](/work/app/site/index.html).'
  await pair(page, origin)
  const opened = context.waitForEvent('page')
  await page.getByRole('button', { name: 'the page', exact: true }).click()
  const tab = await opened
  await expect(tab.locator('#proof')).toContainText('origin')
  expect(tab.url()).toContain('/api/v1/html-signed/')
  const proof = JSON.parse((await tab.locator('#proof').textContent())!) as Record<string, string>
  expect(proof).toEqual({ origin: 'null', cookie: 'refused SecurityError', storage: 'refused SecurityError', api: 'refused TypeError', opener: 'null' })
  await expect(tab.locator('h1')).toHaveCSS('color', 'rgb(1, 2, 3)')
  await expect.poll(() => tab.locator('#logo').evaluate((image: HTMLImageElement) => image.naturalWidth)).toBe(192)
  await captureScreen(tab, testInfo, 'direct-html')

  mac.areHTMLLinksExpired = true
  expect((await tab.reload())!.status()).toBe(401)
  await expect(tab.locator('h1')).toHaveCount(0)
  await tab.close()
})

test('offers a link when the browser blocks the new tab', async ({ page, mac, origin, context }, testInfo) => {
  await page.addInitScript(() => { window.open = () => null })
  mac.answer = 'Open [the page](site/index.html).'
  await pair(page, origin)
  await page.getByRole('button', { name: 'the page', exact: true }).click()
  const link = page.locator('.direct-file-notice').getByRole('link', { name: 'Open in a new tab' })
  await expect(link).toHaveAttribute('rel', 'noopener noreferrer')
  await expectComposerInView(page)
  await captureScreen(page, testInfo, 'direct-popup-blocked')
  const opened = context.waitForEvent('page')
  await link.click()
  await expect((await opened).locator('h1')).toHaveText('Local page')
  await expect(page.locator('.direct-file-notice')).toHaveCount(0)
})

/** The browser itself reports each refused request in the console. */
const refusalTest = test.extend({
  noErrors: async ({ page }, use) => {
    const errors = collectErrors(page)
    await use()
    expect(errors.filter((error) => !/Failed to load resource.*403/.test(error)), 'console and page errors').toEqual([])
  },
})

refusalTest('explains why the Mac refuses a secret file and a link out of the folder', async ({ page, mac, origin, context }, testInfo) => {
  mac.answer = '[secrets](/work/app/.env) and [leak](site/leak.html)'
  await pair(page, origin)
  await page.getByRole('button', { name: 'secrets', exact: true }).click()
  const viewer = page.getByRole('dialog', { name: '.env' })
  await expect(viewer.getByRole('alert')).toContainText('The Mac does not open secret files.')
  await expect(viewer.locator('.direct-line')).toHaveCount(0)
  await captureScreen(page, testInfo, 'direct-secret')
  await page.keyboard.press('Escape')
  await page.getByRole('button', { name: 'leak', exact: true }).click()
  await expect(page.locator('.direct-file-notice')).toContainText('leak.html: The file is outside the folder of the chat.')
  await expect.poll(() => context.pages().length).toBe(1)
  await expectComposerInView(page)
  await captureScreen(page, testInfo, 'direct-refused')
  await page.locator('.direct-file-notice').getByRole('button', { name: 'Dismiss' }).click()
  await expect(page.locator('.direct-file-notice')).toHaveCount(0)
})

test('has its own settings', async ({ page, origin }, testInfo) => {
  await pair(page, origin)
  await page.goto(origin + '/#/settings')
  await expect(page.getByRole('heading', { name: 'Direct Tailscale' })).toBeVisible()
  await expect(page.getByText(/remote\.autoForwardPorts|Bridge on the MacBook|SSH sign-in/)).toHaveCount(0)
  await expectNoOverflowX(page)
  await page.getByRole('button', { name: 'Русский' }).click()
  await expect(page.getByRole('heading', { name: 'Прямой Tailscale' })).toBeVisible()
  await page.getByRole('heading', { name: 'Прямой Tailscale' }).scrollIntoViewIfNeeded()
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'direct-settings-ru')
  await page.getByRole('button', { name: 'English' }).click()
  await page.goto(origin + '/' + chatRoute(chatId))
  await expect(page.getByRole('button', { name: 'Open the chat folder in VS Code' })).toBeVisible()
  await page.goto(origin + '/#/settings')
  await page.getByRole('button', { name: 'Sign out' }).click()
  await expect(page.locator('input[name="pair-code"]')).toBeVisible()
})

test('shows nothing of this without Direct mode', async ({ page }) => {
  await openPreview(page)
  await page.evaluate((route) => { location.hash = route }, chatRoute('web:44444444-4444-4444-8444-444444444444'))
  await expect(page.locator('.composer-input')).toBeVisible()
  await expect(page.locator('.dev-servers, .bridge-link, .bridge-fallback')).toHaveCount(0)
  await expect(page.getByRole('button', { name: /VS Code|Open a terminal|Files and changes/ })).toHaveCount(0)
  await openPreview(page, '#/settings')
  await expect(page.getByRole('heading', { name: 'Settings' })).toBeVisible()
  await expect(page.getByText(/Tailscale|Bridge|remote\.autoForwardPorts/)).toHaveCount(0)
})

const routineId = (index: number) => `5b1f2c1e-0000-4000-8000-00000000000${index}`
const waitingRunId = '88888888-8888-4888-8888-888888888888'
const longName = 'Check replies in every mailbox and calendar of the project'

/** Three routines: one that can run, one that waits for quota and a paused one. */
function addRoutines(mac: FakeDirectServer): void {
  const schedule = { scheduleRule: 'FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=9;BYMINUTE=0', timeZone: 'Europe/Warsaw' }
  mac.scheduler = { ready: true }
  mac.routines = [
    { id: routineId(1), name: 'Morning search', enabled: true, ...schedule, next: '2026-12-31T08:00:00Z', status: 'failed', at: '2026-12-30T08:01:00Z', runID: 'r-1' },
    { id: routineId(2), name: longName, enabled: true, ...schedule, status: 'waitingForQuota', at: '2026-12-30T08:01:00Z', runID: waitingRunId, blocker: 'quota', quotaNextCheckAt: '2026-12-30T12:00:00Z' },
    { id: routineId(3), name: 'Weekly report', enabled: false, scheduleRule: 'FREQ=MONTHLY;BYMONTHDAY=1;BYHOUR=9;BYMINUTE=0;BYSETPOS=-1;WKST=MO', timeZone: 'UTC' },
  ]
  mac.routineDetails = {
    [routineId(1)]: {
      engineTitle: 'Claude Code', model: 'opus', effort: 'high', roleTitle: 'Reader', roleAudit: true, hasPrecondition: true, preconditionCommand: './check', browserSessionImport: 'example.com',
      prompt: `Find news.\n${'/a/long/path'.repeat(30)}`, totalRuns: 8,
      runs: [
        { id: 'r-1', status: 'failed', started: '2026-12-30T08:00:00Z', finished: '2026-12-30T08:01:00Z', output: `No access to ${'x'.repeat(300)}` },
        { id: 'r-2', status: 'skipped', started: '2026-12-29T08:00:00Z', skippedCount: 6, skippedSince: '2026-12-22T08:00:00Z' },
        { id: 'r-3', status: 'completed', started: '2026-12-21T08:00:00Z', finished: '2026-12-21T08:04:05Z', chat: chatId },
      ],
    },
    [routineId(2)]: { engineTitle: 'Codex', runs: [{ id: waitingRunId, status: 'waitingForQuota', started: '2026-12-30T08:00:00Z', coalescedOccurrences: 2 }], totalRuns: 1 },
    [routineId(3)]: { engineTitle: 'Codex', prompt: 'Write the report.' },
  }
}

const isNarrow = (page: Page) => page.viewportSize()!.width < 900
const routineRow = (page: Page, name: string) => page.locator('.routine-row').filter({ hasText: name })
const routineCommands = (mac: FakeDirectServer) => mac.calls('/api/v1/commands')
  .filter(({ chat }) => String(chat).startsWith('job')).map(({ chat, text }) => [chat, JSON.parse(String(text)) as unknown])

async function openRoutines(page: Page, origin: string): Promise<void> {
  await pair(page, origin)
  await openSidebar(page)
  await page.locator('#sidebar').getByRole('button', { name: 'Routines', exact: true }).click()
  await expect(page.getByRole('heading', { name: 'Routines', exact: true })).toBeVisible()
  await expect(routineRow(page, 'Morning search')).toBeVisible()
}

async function backToList(page: Page): Promise<void> {
  if (isNarrow(page)) await page.getByRole('button', { name: 'Back to routines' }).click()
  await expect(page.locator('.routines-list')).toBeVisible()
}

/** Nothing on the page is cut off at its side. */
async function expectRoutinesFit(page: Page): Promise<void> {
  await expectNoOverflowX(page)
  expect(await page.evaluate(() => [...document.querySelectorAll('.routines-body, .routines-list, .routines-detail, .routine-detail, .routine-text > pre')]
    .filter((element) => element.scrollWidth > element.clientWidth + 1).map((element) => element.className))).toEqual([])
}

test('routines: filters the list and loads one with its history', async ({ page, mac, origin }, testInfo) => {
  addRoutines(mac)
  await openRoutines(page, origin)
  await expect(routineRow(page, 'Morning search')).toContainText('app · Weekdays at 09:00')
  await expect(page.locator('.routine-row')).toHaveCount(3)
  await expectRoutinesFit(page)
  await captureScreen(page, testInfo, 'routines-list')
  await page.goto(origin + '/#/overview')
  await page.locator('.overview-routines-link').click()
  await page.getByRole('button', { name: 'Paused 1' }).click()
  await expect(page.locator('.routine-row')).toHaveCount(1)
  await page.getByRole('button', { name: 'Active 2' }).click()
  await expect(page.locator('.routine-row')).toHaveCount(2)
  await page.getByRole('button', { name: 'All 3' }).click()

  await routineRow(page, 'Morning search').click()
  expect(new URL(page.url()).hash).toBe('#/routines/' + routineId(1))
  await expect(page.locator('.routines-list')).toHaveCount(isNarrow(page) ? 0 : 1)
  await expect(page.locator('.routine-badges')).toContainText('Reader · audit')
  await expect(page.locator('.routine-output pre')).toBeVisible()
  await expect(page.getByText('This run stopped before a chat was created.')).toBeVisible()
  await expect(page.getByText('Checks: 6')).toBeVisible()
  await page.locator('.routine-prompt summary').click()
  await expect(page.locator('.routine-prompt pre')).toContainText('Find news.')
  await expectRoutinesFit(page)
  await captureScreen(page, testInfo, 'routines-detail')
  await page.getByRole('button', { name: 'Open chat' }).click()
  await expect(page.locator('.composer-input')).toBeVisible()
})

test('routines: runs, stops, pauses and deletes one', async ({ page, mac, origin }, testInfo) => {
  addRoutines(mac)
  await openRoutines(page, origin)
  await routineRow(page, 'Morning search').click()
  const detail = page.locator('.routines-detail'), schedule = detail.getByRole('switch', { name: 'Routine schedule' })
  await detail.getByRole('button', { name: 'Run now' }).click()
  await expect(detail.locator('.routine-head')).toContainText('Running')
  await expect(detail.getByRole('button', { name: 'Run now' })).toBeDisabled()
  await expect(schedule).toBeDisabled()
  await expect(detail.getByRole('button', { name: 'Delete routine' })).toBeDisabled()
  await detail.getByRole('button', { name: 'Stop', exact: true }).click()
  await expect(detail.locator('.routine-head')).toContainText('Stopped')
  await schedule.click()
  await expect(schedule).toHaveAttribute('aria-checked', 'false')
  await schedule.click()
  await expect(schedule).toHaveAttribute('aria-checked', 'true')

  await detail.getByRole('button', { name: 'Delete routine' }).click()
  const dialog = page.getByRole('dialog', { name: 'Delete this routine?' })
  await expect(dialog).toContainText('Morning search')
  await captureScreen(page, testInfo, 'routines-delete')
  await dialog.getByRole('button', { name: 'Cancel' }).click()
  await expect(dialog).toHaveCount(0)
  const job = routineId(1)
  const sent = [
    ['job:' + job, { action: 'run_job', job }],
    ['job-stop:' + runningRunId, { action: 'stop_job_run', job, request: runningRunId }],
    ['job-toggle:' + job, { action: 'toggle_job', job, enabled: false }],
    ['job-toggle:' + job, { action: 'toggle_job', job, enabled: true }],
  ]
  expect(routineCommands(mac)).toEqual(sent)
  await detail.getByRole('button', { name: 'Delete routine' }).click()
  await dialog.getByRole('button', { name: 'Delete', exact: true }).click()
  await expect(dialog).toHaveCount(0)
  await expect(page.locator('.routines-list')).toBeVisible()
  await expect(routineRow(page, 'Morning search')).toHaveCount(0)
  expect(routineCommands(mac)).toEqual([...sent, ['job-delete:' + job, { action: 'delete_job', job }]])
})

test('routines: checks the quota and cancels the wait', async ({ page, mac, origin }, testInfo) => {
  addRoutines(mac)
  await openRoutines(page, origin)
  await routineRow(page, longName).click()
  const card = page.getByRole('region', { name: 'Waiting for quota reset' })
  await expect(card).toContainText('Quota reset time is unknown')
  await expect(card).toContainText('Next check: Dec 30')
  await expect(card).toContainText('Later occurrences coalesced: 2')
  await expectRoutinesFit(page)
  await captureScreen(page, testInfo, 'routines-quota')
  await card.getByRole('button', { name: 'Check quota' }).click()
  await expect(card.getByRole('button', { name: 'Checking quota…' })).toBeDisabled()
  await card.getByRole('button', { name: 'Cancel wait' }).click()
  await expect(card).toHaveCount(0)
  const job = routineId(2), request = waitingRunId
  expect(routineCommands(mac)).toEqual([
    ['job-quota:' + request, { action: 'check_job_quota', job, request }], ['job-stop:' + request, { action: 'stop_job_run', job, request }],
  ])
})

test('routines: says what to do when the scheduler does not work, in Russian too', async ({ page, mac, origin }, testInfo) => {
  addRoutines(mac)
  mac.scheduler = { ready: false, errorKind: 'storage', error: 'The file “scheduled-jobs.json” could not be opened.' }
  await openRoutines(page, origin)
  const banner = page.locator('.scheduler-banner')
  await expect(banner).toContainText('Could not read or save the schedules')
  await expect(banner).toContainText('scheduled-jobs.json')
  await routineRow(page, 'Morning search').click()
  await expect(page.getByRole('button', { name: 'Run now' })).toBeDisabled()
  await expectRoutinesFit(page)
  await backToList(page)

  mac.scheduler = { ready: false, errorKind: 'lock_busy', error: 'Busy' }
  mac.changed()
  await expect(banner).toContainText('Another copy of Switchboard manages the schedules')
  await page.goto(origin + '/#/settings')
  await page.getByRole('button', { name: 'Русский' }).click()
  await page.goto(origin + '/#/routines/' + routineId(1))
  await expect(banner).toContainText('Закрой другую копию на Mac')
  await expect(page.locator('.routine-summary')).toContainText('По будням в 09:00')
  await expect(page.getByText('История запусков')).toBeVisible()
  await expectRoutinesFit(page)
  await captureScreen(page, testInfo, 'routines-scheduler-ru')
})

const autonomyCommands = (mac: FakeDirectServer) => mac.calls('/api/v1/commands')
  .filter(({ chat }) => /^(autonomy-|coordinator)/.test(String(chat))).map(({ chat, text }) => [chat, JSON.parse(String(text)) as unknown])
const executed = (mac: FakeDirectServer) => mac.calls('/api/v1/actions/execute').map(({ action, target }) => [action, target])

/** Agrees to the action in the words of the Mac. */
async function agree(page: Page, action: string): Promise<void> {
  const dialog = page.getByRole('dialog')
  await expect(dialog).toContainText(`Confirm ${action}?`)
  await expectNoOverflowX(page)
  await dialog.locator('.direct-confirm-button').click()
  await expect(dialog).toHaveCount(0)
}

test('autonomy: turns on and off, clears the pause and installs the Watchdog', async ({ page, mac, origin }, testInfo) => {
  mac.project = { autonomy: {
    enabled: false, breakerOpen: true, watchdogStatus: 'not_installed', watchdogCanInstall: true,
    pauseReasons: { ru: 'Автономная работа остановлена после повторных сбоев', en: 'Autonomous work stopped after repeated failures' },
  } }
  await pair(page, origin)
  await page.goto(origin + '/#/settings')
  const toggle = page.getByRole('switch', { name: 'Coordinator autonomy' })
  await expect(toggle).not.toBeChecked()
  await expect(page.getByText('Autonomous work stopped after repeated failures')).toBeVisible()
  await toggle.scrollIntoViewIfNeeded()
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'autonomy-settings')

  await toggle.click()
  await agree(page, 'enable_autonomy')
  await expect(toggle).toBeChecked()
  await page.getByRole('button', { name: 'Clear pause' }).click()
  await agree(page, 'clear_autonomy_pause')
  await expect(page.getByRole('button', { name: 'Clear pause' })).toHaveCount(0)
  await page.getByRole('button', { name: 'Install Watchdog' }).click()
  await agree(page, 'install_watchdog')
  await expect(page.getByRole('button', { name: 'Install Watchdog' })).toHaveCount(0)
  await toggle.click()
  await expect(toggle).not.toBeChecked()
  expect(executed(mac)).toEqual([['enable_autonomy', 'autonomy'], ['clear_autonomy_pause', 'autonomy'], ['install_watchdog', 'watchdog']])
  await expect.poll(() => autonomyCommands(mac)).toEqual([['autonomy-enabled:' + projectId, { action: 'set_autonomy_enabled', enabled: false }]])

  mac.project.autonomy = { ...mac.project.autonomy, watchdogStatus: 'changed', watchdogCanInstall: true, breakerOpen: true }
  mac.changed()
  await page.getByRole('button', { name: 'Русский' }).click()
  await expect(page.getByRole('button', { name: 'Обновить Watchdog' })).toBeVisible()
  await expect(page.getByRole('button', { name: 'Снять паузу' })).toBeVisible()
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'autonomy-settings-ru')
})

test('autonomy: a project lowers its mode at once and raises it with a confirmation', async ({ page, mac, origin }, testInfo) => {
  mac.project = { narrowerProjectRoles: [], autonomyMode: 'branchOnly' }
  await pair(page, origin)
  await page.goto(`${origin}/#/project-settings/${projectId}`)
  const mode = page.getByRole('button', { name: /^Autonomy:/ })
  await mode.click()
  await expect(page.getByRole('menuitemradio')).toHaveText(['Off', 'Backlog grooming only', 'Work on branches', 'Full cycle'])
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'autonomy-mode')
  await page.getByRole('menuitemradio', { name: 'Backlog grooming only' }).click()
  await expect(mode).toHaveText('Backlog grooming only')
  expect(autonomyCommands(mac)).toEqual([['autonomy-mode:' + projectId, { action: 'set_project_autonomy_mode', input: 'groomingOnly' }]])
  await mode.click()
  await page.getByRole('menuitemradio', { name: 'Full cycle' }).click()
  await agree(page, 'raise_project_autonomy_mode')
  await expect(mode).toHaveText('Full cycle')
  expect(executed(mac)).toEqual([['raise_project_autonomy_mode', JSON.stringify({ project: projectId, value: 'fullCycle' })]])
})

test('project settings open one section at a time', async ({ page, mac, origin }, testInfo) => {
  mac.project = {
    narrowerProjectRoles: [], autonomyMode: 'branchOnly', deliveryBoundary: 'own', allowOfflineBacklogWorker: false,
    accessPresets: ['node'], accessPresetCatalog: [{ id: 'node', name: 'Node' }],
    settings: {
      options: { model: 'm' }, projectAccess: 'standard', canEdit: true, projectRole: 'developer', projectAddOns: ['mail'],
      roles: [{ id: 'developer', name: 'Developer' }], addOns: [{ id: 'mail', name: 'Mail' }],
    },
  }
  await pair(page, origin)
  await page.goto(`${origin}/#/project-settings/${projectId}`)
  const headings = page.locator('.project-settings h2')
  await expect(headings).toHaveText(['Role for new chats'])
  await page.getByRole('button', { name: 'Access sets', exact: true }).click()
  await expect(headings).toHaveText(['Access sets'])
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'project-settings-tabs')
  await page.getByRole('searchbox', { name: 'Search settings' }).fill('o')
  await expect(headings).toHaveCount(5)
  await expect(page.locator('.project-settings-tabs')).toHaveCount(0)
})

test('autonomy: gives the tasks to an agent and changes the agent of the coordinator', async ({ page, mac, origin }, testInfo) => {
  const card = { category: 'merge', tag: 'Verified', chips: ['autonomy/a-branch'], digest: 'v1', questions: [] }
  mac.project = {
    autonomy: { enabled: true, breakerOpen: false, watchdogStatus: 'current', watchdogCanInstall: false },
    canStartCoordinator: true, coordinatorAgent: 'claude', coordinatorAgents: ['claude', 'antigravity', 'codex'], canChangeCoordinatorAgent: true,
    backlogCards: [
      { ...card, id: 'run-ready:1', title: 'Tidy the header', actions: ['deliver'], secondaryActions: ['discard'] },
      { ...card, id: 'run-unpushed:1', title: 'Rename the logs', actions: ['retryPublish'] },
    ],
  }
  mac.chats = [{ id: 'talk', project: projectId, title: 'Old talk', coordinator: true, agent: 'claude', running: false, approvals: [], messages: [{ id: 't1', role: 'user', text: 'Hi' }] }]
  await pair(page, origin)
  await page.goto(origin + '/#/')
  // On a phone the start page opens with the sidebar in front.
  await page.locator('#sidebar .sidebar-head').getByRole('button', { name: /^Overview/ }).click()
  if (isNarrow(page)) await page.locator('.overview-tabs').getByRole('button', { name: /^Coordinator/ }).click()
  await page.getByRole('button', { name: 'Coordinator agent: Claude' }).click()
  await page.getByRole('menuitemradio', { name: 'Codex' }).click()
  // The Mac archived the conversation, so the next one starts here.
  await expect(page.getByRole('button', { name: 'Coordinator agent: Codex' })).toBeVisible()
  await page.getByRole('button', { name: 'Coordinator agent: Codex' }).click()
  await page.getByRole('menuitemradio', { name: 'Antigravity' }).click()
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'coordinator-agent')
  await page.getByRole('textbox', { name: 'First message' }).fill('What is next?')
  await page.getByRole('button', { name: 'Send', exact: true }).click()
  await expect(page.getByRole('button', { name: 'Coordinator agent: Antigravity' })).toBeVisible()

  if (isNarrow(page)) await page.locator('.overview-tabs').getByRole('button', { name: /^Summary/ }).click()
  await page.locator('.overview-tile.tone-merge').click()
  await expect(page.locator('.item-card')).toHaveCount(2)
  await expect(page.getByRole('button', { name: /Deliver|Retry publish|Merge/ })).toHaveCount(0)
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'autonomy-handoff')
  await page.getByRole('button', { name: 'Give to an agent' }).click()
  // The chat opens in full on a phone and beside the page on a desktop.
  await expect(page.getByRole(isNarrow(page) ? 'heading' : 'complementary', { name: 'Sort out autonomous tasks' })).toBeVisible()
  await expectNoOverflowX(page)
  expect(autonomyCommands(mac)).toEqual([
    ['coordinator-agent:' + projectId, { action: 'set_coordinator_agent', agent: 'codex', chat: 'talk' }],
    ['coordinator:new', { action: 'start_coordinator', input: 'What is next?', agent: 'antigravity' }],
    ['autonomy-handoff:all', { action: 'hand_off_autonomous_tasks', scope: 'all' }],
  ])
})

/** The browser itself reports the failed request in the console. */
const failedCommandTest = test.extend({
  noErrors: async ({ page }, use) => {
    const errors = collectErrors(page)
    await use()
    expect(errors.filter((error) => !/Failed to load resource.*500/.test(error)), 'console and page errors').toEqual([])
  },
})

failedCommandTest('routines: never starts one twice when the outcome is unknown', async ({ page, mac, origin }, testInfo) => {
  addRoutines(mac)
  mac.areCommandsUncertain = true
  await openRoutines(page, origin)
  await routineRow(page, 'Morning search').click()
  const start = page.getByRole('button', { name: 'Run now' }), check = page.getByRole('button', { name: 'Check', exact: true })
  await start.click()
  await expect(check).toBeVisible()
  await expect(start).toBeDisabled()
  await expectRoutinesFit(page)
  await captureScreen(page, testInfo, 'routines-uncertain')
  mac.areCommandsUncertain = false
  await page.reload()
  // The page may have found out by now that the queue has no such command. Only the user sends it again.
  await expect(check.or(page.getByRole('button', { name: 'Send again' }))).toBeVisible()
  await expect(start).toBeDisabled()
  expect(routineCommands(mac)).toHaveLength(1)
})
