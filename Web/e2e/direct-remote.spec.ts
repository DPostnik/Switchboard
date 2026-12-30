// Direct Tailscale mode on the built page (`npm run build` first), in Chromium and WebKit against a fake Mac.
import { createServer } from 'node:http'
import type { AddressInfo } from 'node:net'
import type { Page } from '@playwright/test'
import { bridgeId, chatId, FakeDirectServer, longFile, pairingCode } from './fakeDirectServer.ts'
import { captureScreen, collectErrors, chatRoute, expect, expectNoOverflowX, openPreview, test as base } from './helpers.ts'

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
  await page.getByRole('button', { name: 'Cursor' }).click()
  await expect(page.getByText('{"remote.autoForwardPorts": false}')).toBeVisible()
  await expect(page.getByText('Connected: MacBook Pro')).toBeVisible()
  await expectNoOverflowX(page)
  await page.getByRole('button', { name: 'Русский' }).click()
  await expect(page.getByRole('heading', { name: 'Прямой Tailscale' })).toBeVisible()
  await page.getByText('Порты в VS Code').scrollIntoViewIfNeeded()
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'direct-settings-ru')
  await page.getByRole('button', { name: 'English' }).click()
  await page.goto(origin + '/' + chatRoute(chatId))
  await expect(page.getByRole('button', { name: 'Open the chat folder in Cursor' })).toBeVisible()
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
