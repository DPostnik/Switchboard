import { captureScreen, expect, expectNoOverflowX, openCategory, openPreview, openSidebar, test } from './helpers.ts'

test('the landing page opens a category and goes back', async ({ page }, testInfo) => {
  await openPreview(page)
  await expect(page.getByRole('heading', { name: 'Overview', exact: true })).toBeVisible()
  await expect(page.getByRole('heading', { name: 'Needed from you' })).toBeVisible()
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'overview')

  await openCategory(page, 'questions')
  await expect(page.getByRole('article', { name: 'Reply to Example Recruiter' })).toBeVisible()
  await expectNoOverflowX(page)
  await page.locator('.overview-back').click()
  await expect(page.locator('.overview-tile.tone-questions')).toBeVisible()
})

test('the sidebar opens a chat and returns to Overview', async ({ page }) => {
  await openPreview(page)
  await openSidebar(page)
  await page.locator('#sidebar').getByText('Queue waits for the agent').click()
  await expect(page.getByRole('heading', { name: 'Queue waits for the agent' })).toBeVisible()
  await openSidebar(page)
  await page.locator('#sidebar .sidebar-head').getByRole('button', { name: /^Overview/ }).click()
  await expect(page.locator('.overview-tile.tone-merge')).toBeVisible()
  await expectNoOverflowX(page)
})

test('the sidebar footer buttons fill its width, and the sidebar has no New chat row', async ({ page }, testInfo) => {
  await openPreview(page)
  await openSidebar(page)
  await expect(page.locator('#sidebar').getByRole('button', { name: 'New chat', exact: true })).toHaveCount(0)
  const footer = page.locator('.sidebar-footer')
  await expect(footer.getByRole('button')).toHaveCount(4)
  const free = await footer.evaluate((element) => {
    const style = getComputedStyle(element)
    const widths = [...element.children].map((child) => child.getBoundingClientRect().width)
    return element.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight) - parseFloat(style.columnGap) * (widths.length - 1) - widths.reduce((sum, width) => sum + width, 0)
  })
  expect(Math.abs(free)).toBeLessThan(1)
  await captureScreen(page, testInfo, 'sidebar-footer')
})

test('a run stopped on protected files shows them and hands off to the coordinator in one click', async ({ page }, testInfo) => {
  await openPreview(page)
  await openCategory(page, 'attention')
  const card = page.getByRole('article', { name: 'Simplify the access check' })
  await expect(card.getByText('The agent changed protected files')).toBeVisible()
  await expect(card.getByRole('list', { name: 'Protected files' }).getByRole('listitem')).toHaveText(['AGENTS.md', 'Sources/AppCore/AccessPresets.swift'])
  // A calm card: the stop is the expected result, not a warning.
  await expect(card.locator('.item-chip.warning')).toHaveCount(0)
  await card.scrollIntoViewIfNeeded()
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'protected-path-violation')

  await card.getByRole('button', { name: 'Run via Coordinator' }).click()
  await expect(card).toHaveCount(0)
})

test('a self-healing repair keeps its long branch inside the card, and one button gives the tasks to an agent', async ({ page }, testInfo) => {
  await openPreview(page)
  await openCategory(page, 'merge')
  const card = page.getByRole('article', { name: 'Restore message delivery after a restart' })
  await expect(card.getByText('Self-healing', { exact: true })).toBeVisible()
  await expect(card.locator('.item-head .item-chip.warning')).toHaveText('Needs a decision')
  await card.scrollIntoViewIfNeeded()
  const [outer, chip] = await Promise.all([card.boundingBox(), card.getByText(/^switchboard\/self-healing-/).boundingBox()])
  expect(chip!.x + chip!.width).toBeLessThanOrEqual(outer!.x + outer!.width)
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'self-healing')

  await expect(page.getByRole('button', { name: /Deliver|publish/i })).toHaveCount(0)
  await expect(page.getByText('Finished and stuck tasks: 5')).toBeVisible()
  await page.getByRole('button', { name: 'Give to an agent' }).click()
  await expect(page.getByRole('heading', { name: 'Sort out autonomous tasks' })).toBeVisible({ timeout: 15_000 })
  await expectNoOverflowX(page)
})

test('the new cards have Russian copy', async ({ page }, testInfo) => {
  await openPreview(page, '', 'ru')
  await openCategory(page, 'merge')
  await expect(page.getByRole('article', { name: 'Уточнить правила ролей' }).getByText('Ждёт твоего решения')).toBeVisible()
  await expect(page.getByText('Самолечение', { exact: true })).toBeVisible()
  await expect(page.getByRole('button', { name: 'Разобрать агентом' })).toBeVisible()
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'merge-ru')
})
