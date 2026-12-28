import { defineConfig } from 'vitest/config'

export default defineConfig({
  // For a checkout whose node_modules is read-only.
  cacheDir: process.env.VITE_CACHE_DIR || undefined,
  test: { environment: 'node', include: ['src/**/*.{test,spec}.{ts,tsx}'] },
})
