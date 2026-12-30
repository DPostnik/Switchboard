import { captureScreen, chatRoute, expect, expectNoOverflowX, openPreview, test } from './helpers.ts'

const chats = {
  approval: 'web:55555555-5555-4555-8555-555555555555',
  question: 'web:66666666-6666-4666-8666-666666666666',
  idle: 'web:99999999-9999-4999-8999-999999999999',
  queueWait: 'web:aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  worktreeMissing: 'web:bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
}

test('a message goes to an idle chat and gets an answer', async ({ page }, testInfo) => {
  await openPreview(page, chatRoute(chats.idle))
  await expect(page.getByText('retention stays at')).toBeVisible()
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'chat')
  await page.getByPlaceholder('Write a message…').fill('Check the nightly cleanup.')
  await page.getByRole('button', { name: 'Send', exact: true }).click()
  await expect(page.locator('.transcript').getByText('Check the nightly cleanup.')).toBeVisible()
  await expect(page.getByText('Sample answer from the preview.')).toBeVisible()
  await expectNoOverflowX(page)
})

test('an approval is allowed', async ({ page }, testInfo) => {
  await openPreview(page, chatRoute(chats.approval))
  const card = page.locator('.approval-card')
  await expect(card).toContainText('npm install --save-exact marked@18.1.3')
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'chat-approval')
  await card.getByRole('button', { name: 'Allow once' }).click()
  await expect(card).toHaveCount(0)
})

test('a question is answered', async ({ page }) => {
  await openPreview(page, chatRoute(chats.question))
  const card = page.locator('.action-card')
  const send = card.getByRole('button', { name: 'Send answer' })
  await expect(send).toBeDisabled()
  await card.getByText('Local only').click()
  await expectNoOverflowX(page)
  await send.click()
  await expect(card).toHaveCount(0)
})

test('a waiting queue is retried', async ({ page }, testInfo) => {
  await openPreview(page, chatRoute(chats.queueWait))
  const queue = page.locator('.queue')
  await expect(queue).toContainText('Queue paused on the Mac')
  await expect(queue).toContainText('The agent is not connected. Retry the queue to connect it.')
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'queue-wait')
  await queue.getByRole('button', { name: 'Retry', exact: true }).click()
  await expect(queue).toContainText('Queued · 2')
  await expect(queue.locator('.queue-wait-hint')).toHaveCount(0)
  await expect(queue.getByText('Add the missing changelog line.')).toBeVisible()
})

test('a waiting queue is cleared', async ({ page }) => {
  await openPreview(page, chatRoute(chats.queueWait))
  await page.getByRole('button', { name: 'Clear queue' }).click()
  await expect(page.locator('.queue')).toHaveCount(0)
  await expect(page.getByPlaceholder('Write a message…')).toBeVisible()
  await expectNoOverflowX(page)
})

test('a chat without its worktree is archived', async ({ page }, testInfo) => {
  await openPreview(page, chatRoute(chats.worktreeMissing))
  const card = page.getByRole('group', { name: "The chat's folder was deleted" })
  await expect(card.getByLabel('Unsent text')).toHaveValue('Add a filter by project to the search page.')
  await expect(page.getByPlaceholder('Write a message…')).toHaveCount(0)
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'worktree-missing')
  await card.getByRole('button', { name: 'Archive', exact: true }).click()
  await expect(card).toHaveCount(0)
  await expect(page.getByText('Chat not found.')).toBeVisible()
})

test('the unsent text of a chat without its worktree starts a new chat', async ({ page }) => {
  await openPreview(page, chatRoute(chats.worktreeMissing))
  const text = 'Add a filter by project and by date.'
  await page.getByLabel('Unsent text').fill(text)
  await page.getByRole('button', { name: 'New chat with this message' }).click()
  await expect(page).not.toHaveURL(new RegExp(encodeURIComponent(chats.worktreeMissing)))
  await expect(page.locator('.transcript').getByText(text)).toBeVisible()
  await expectNoOverflowX(page)
})

test('a Mermaid diagram opens over the page and zooms', async ({ page }, testInfo) => {
  await openPreview(page, chatRoute(chats.idle))
  await page.locator('.mermaid-diagram').click()
  const viewer = page.getByRole('dialog', { name: 'Mermaid diagram' })
  const diagram = viewer.locator('.mermaid-lightbox-canvas svg')
  await expect(diagram).toBeInViewport({ ratio: 1 })
  const window = page.viewportSize()!
  expect(await viewer.boundingBox()).toEqual({ x: 0, y: 0, ...window })
  await captureScreen(page, testInfo, 'mermaid-viewer')

  const before = (await diagram.boundingBox())!
  const zoomIn = viewer.getByRole('button', { name: 'Zoom in' })
  for (let step = 0; step < 12; step += 1) await zoomIn.click()
  await expect(viewer.getByRole('button', { name: 'Reset zoom' })).toHaveText('400%')
  expect((await diagram.boundingBox())!.width).toBeCloseTo(before.width * 4, 0)

  // The zoomed diagram scrolls to its far edge, and the toolbar stays in place.
  const body = viewer.locator('.diagram-lightbox-body')
  const end = await body.evaluate((element) => {
    element.scrollTo(element.scrollWidth, element.scrollHeight)
    return { overflows: element.scrollHeight > element.clientHeight, top: element.scrollTop }
  })
  expect(end.overflows).toBe(true)
  expect(end.top).toBeGreaterThan(0)
  await expect(viewer.getByRole('button', { name: 'Close' })).toBeInViewport({ ratio: 1 })

  await viewer.getByRole('button', { name: 'Reset zoom' }).click()
  await expect(diagram).toBeInViewport({ ratio: 1 })
  await page.keyboard.press('Escape')
  await expect(viewer).toHaveCount(0)
})
