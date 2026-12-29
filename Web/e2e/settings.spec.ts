import { captureScreen, expect, expectNoOverflowX, openPreview, openSidebar, test } from './helpers.ts'

test('the sidebar opens Settings, and the theme changes', async ({ page }, testInfo) => {
  await openPreview(page)
  await openSidebar(page)
  await page.locator('#sidebar').getByRole('button', { name: 'Settings' }).click()
  await expect(page.getByRole('heading', { name: 'Settings' })).toBeVisible()
  await expect(page.locator('.settings-host')).toContainText('MacBook Pro')
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'settings')

  const root = page.locator('html')
  const dark = page.getByRole('button', { name: 'Midnight Slate' })
  await dark.click()
  await expect(dark).toHaveAttribute('aria-pressed', 'true')
  await expect(root).toHaveAttribute('data-theme', 'midnight-slate')
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'settings-dark')

  await page.getByRole('switch', { name: 'Match system' }).click()
  await expect(root).toHaveAttribute('data-theme', 'swiss-zinc')
})

test('the language changes and changes back', async ({ page }, testInfo) => {
  await openPreview(page, '#/settings')
  await page.getByRole('button', { name: 'Русский' }).click()
  await expect(page.getByRole('heading', { name: 'Настройки' })).toBeVisible()
  await expectNoOverflowX(page)
  await captureScreen(page, testInfo, 'settings-ru')
  await page.getByRole('button', { name: 'English' }).click()
  await expect(page.getByRole('heading', { name: 'Settings' })).toBeVisible()
})

test('sign out asks the client to end the session', async ({ page }) => {
  await openPreview(page, '#/settings')
  const message = page.waitForEvent('dialog').then(async (dialog) => {
    const text = dialog.message()
    await dialog.accept()
    return text
  })
  await page.getByRole('button', { name: 'Sign out' }).click()
  expect(await message).toBe('Preview: signing out does nothing.')
})
