import { expect, test as base, type Page, type TestInfo } from '@playwright/test'

/** Collects console errors and uncaught exceptions from now on. */
export function collectErrors(page: Page): string[] {
  const errors: string[] = []
  page.on('console', (message) => { if (message.type() === 'error') errors.push(`console: ${message.text()} (${message.location().url})`) })
  page.on('pageerror', (error) => errors.push(`page: ${error.stack ?? error.message}`))
  return errors
}

/** Every test fails on a console or page error, also one after its last step. */
export const test = base.extend<{ noErrors: void }>({
  noErrors: [async ({ page }, use) => {
    const errors = collectErrors(page)
    await use()
    expect(errors, 'console and page errors').toEqual([])
  }, { auto: true }],
})
export { expect }

/** Opens the preview at a hash route such as `#/settings`. */
export async function openPreview(page: Page, route = '', lang: 'en' | 'ru' = 'en'): Promise<void> {
  await page.goto(`/?preview=1&lang=${lang}${route}`)
  await expect(page.locator('main.main')).toBeVisible()
}

export const chatRoute = (id: string): string => '#/chat/' + encodeURIComponent(id)

/** The page does not scroll sideways, and neither do its main containers: the shell clips its overflow, so the document alone would hide it. */
export async function expectNoOverflowX(page: Page): Promise<void> {
  await expect(page.locator('main.main')).toBeVisible()
  const wide = await page.evaluate(() => {
    const root = document.documentElement
    const problems: string[] = []
    if (root.scrollWidth > root.clientWidth) problems.push(`document: ${root.scrollWidth} > ${root.clientWidth}`)
    const main = document.querySelector('main.main')!.getBoundingClientRect()
    if (main.left < 0 || main.right > root.clientWidth + 0.5) problems.push(`.main: ${main.left}..${main.right} outside 0..${root.clientWidth}`)
    for (const element of document.querySelectorAll('main.main, .page-body, .item-card, .modal-sheet-body, .dock')) {
      if (element.scrollWidth > element.clientWidth + 1) problems.push(`.${element.className}: ${element.scrollWidth} > ${element.clientWidth}`)
    }
    return problems
  })
  expect(wide, 'horizontal overflow').toEqual([])
}

/** Saves a named screenshot and attaches it to the report. */
export async function captureScreen(page: Page, testInfo: TestInfo, name: string): Promise<void> {
  const path = testInfo.outputPath(`${name}-${testInfo.project.name}.png`)
  await page.screenshot({ path, animations: 'disabled' })
  await testInfo.attach(name, { path, contentType: 'image/png' })
}

/** Opens a category of Overview by its tile. */
export async function openCategory(page: Page, category: 'questions' | 'decisions' | 'attention' | 'merge' | 'working'): Promise<void> {
  await page.locator(`.attention-page button.tone-${category}`).click()
  await expect(page.locator('.overview-back')).toBeVisible()
}

/** On a phone the sidebar is a drawer behind the toolbar's button. */
export async function openSidebar(page: Page): Promise<void> {
  if (await page.locator('.app.narrow').count()) await page.getByRole('button', { name: 'Show or hide the sidebar' }).click()
  await expect(page.locator('.app')).toHaveClass(/sidebar-shown/)
}
