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

for (const copy of [
  { lang: 'en', group: 'Backups', run: 'Back up now', running: 'Backing up…', fresh: 'just now · daily', upload: 'Encrypted R2 / S3 upload', endpoint: 'Endpoint', save: 'Save', invalid: 'Enter an HTTPS origin', missing: 'Access keys missing' },
  { lang: 'ru', group: 'Резервные копии', run: 'Сделать дамп сейчас', running: 'Идёт дамп…', fresh: 'только что · ежедневный', upload: 'Зашифрованная загрузка в R2 / S3', endpoint: 'Адрес (endpoint)', save: 'Сохранить', invalid: 'Укажи HTTPS-адрес', missing: 'Нет ключей доступа' },
] as const) {
  test(`backups run and save the R2 settings (${copy.lang})`, async ({ page }, testInfo) => {
    await openPreview(page, '#/settings', copy.lang)
    const group = page.locator('.settings-group').filter({ has: page.getByRole('heading', { name: copy.group }) })
    await expect(group).toContainText('46 MB')
    await expect(group).toContainText('6 / 7')
    await expect(group).toContainText('/Applications/Switchboard.app/Contents/MacOS/Switchboard --backup-set-credentials')
    await expectNoOverflowX(page)

    const run = group.getByRole('button', { name: copy.run })
    await run.click()
    await expect(run).toBeDisabled()
    await expect(group.getByText(copy.running)).toBeVisible()
    await expect(group.getByText(copy.fresh)).toBeVisible()
    await expect(group).toContainText('7 / 7')
    await expect(run).toBeEnabled()

    const save = group.getByRole('button', { name: copy.save, exact: true })
    await expect(save).toBeDisabled()
    await group.getByRole('switch', { name: copy.upload }).click()
    await expect(group.getByRole('alert')).toContainText(copy.invalid)
    await expect(save).toBeDisabled()
    await expectNoOverflowX(page)
    await group.getByLabel(copy.endpoint).fill('https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/')
    await group.getByLabel('Bucket').fill('switchboard-backups')
    await expect(group.getByRole('alert')).toHaveCount(0)
    await save.click()
    await expect(group.locator('.backup-remote-status')).toHaveText(copy.missing)
    await expect(group.getByLabel(copy.endpoint)).toHaveValue('https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com')
    await expect(save).toBeDisabled()
    await expectNoOverflowX(page)
    await group.scrollIntoViewIfNeeded()
    await captureScreen(page, testInfo, `settings-backups-${copy.lang}`)
    await group.locator('.backup-keys').scrollIntoViewIfNeeded()
    await captureScreen(page, testInfo, `settings-backups-keys-${copy.lang}`)
  })
}
