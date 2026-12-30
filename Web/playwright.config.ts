import { defineConfig } from '@playwright/test'

const port = Number(process.env.PLAYWRIGHT_PORT || 4177)
const baseURL = `http://127.0.0.1:${port}`
const ci = Boolean(process.env.CI)

const directSpec = '**/direct-remote.spec.ts'
const mobile = { viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true }
const desktop = { viewport: { width: 1440, height: 900 } }

/** E2E tests on the offline preview (`/?preview=1`): sample data, no Supabase and no Mac.
 *  `direct-remote.spec.ts` runs on the built page instead, and in WebKit too, because the MacBook uses Safari. */
export default defineConfig({
  testDir: 'e2e',
  fullyParallel: true,
  forbidOnly: ci,
  retries: ci ? 1 : 0,
  reporter: [['list'], ['html', { open: 'never' }]],
  use: { baseURL, browserName: 'chromium', locale: 'en-US', colorScheme: 'light', screenshot: 'only-on-failure', trace: 'on-first-retry' },
  projects: [
    { name: 'mobile', testIgnore: directSpec, use: mobile },
    { name: 'desktop', testIgnore: directSpec, use: desktop },
    ...(['chromium', 'webkit'] as const).flatMap((browserName) => [
      { name: `direct-${browserName}-mobile`, testMatch: directSpec, use: { ...mobile, browserName } },
      { name: `direct-${browserName}-desktop`, testMatch: directSpec, use: { ...desktop, browserName } },
    ]),
  ],
  webServer: {
    command: `npm run dev -- --host 127.0.0.1 --port ${port} --strictPort`,
    url: `${baseURL}/?preview=1`,
    // A server left by another checkout would test other code.
    reuseExistingServer: false,
  },
})
