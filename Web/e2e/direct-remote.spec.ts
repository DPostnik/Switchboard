// Direct Tailscale mode on the built page (`npm run build` first), in Chromium and WebKit against a fake Mac.
import { createServer } from 'node:http'
import type { AddressInfo } from 'node:net'
import type { Page } from '@playwright/test'
import { bridgeId, chatId, FakeDirectServer, longFile, pairingCode } from './fakeDirectServer.ts'
import { captureScreen, chatRoute, expect, expectNoOverflowX, openPreview, test as base } from './helpers.ts'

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
    await expect(alert(page)).toContainText('Confirm this port in the Bridge menu')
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
