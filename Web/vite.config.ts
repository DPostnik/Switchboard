import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, readFileSync, writeFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { defineConfig, type Plugin } from 'vite'
import react from '@vitejs/plugin-react'

/** Dev server only: `/?preview=1` loads `src/preview/main.tsx` (sample data, no Supabase) instead of the app.
 *  `apply: 'serve'` keeps it out of `vite build`, so the preview code and its fixtures never reach the bundle. */
const preview: Plugin = {
  name: 'switchboard-preview',
  apply: 'serve',
  transformIndexHtml(html, context) {
    const url = new URL(context.originalUrl ?? context.path, 'http://localhost')
    return url.searchParams.get('preview') === '1' ? html.replace('/src/main.tsx', '/src/preview/main.tsx') : html
  },
}

function buildVersion(): string {
  const repoRoot = resolve(import.meta.dirname, '..')
  try {
    return execFileSync('python3', ['-B', 'scripts/app-version.py', '--allow-shallow-fallback'],
      { cwd: repoRoot, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim()
  } catch {
    // No Python, git history or script, as in a Vercel build: show the release number.
  }
  try {
    return readFileSync(resolve(repoRoot, 'VERSION'), 'utf8').trim()
  } catch {
    return 'dev'
  }
}

function buildCommit(): string {
  const sha = process.env.VERCEL_GIT_COMMIT_SHA
  if (sha) return sha.slice(0, 8)
  try {
    return execFileSync('git', ['rev-parse', '--short=8', 'HEAD'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim()
  } catch {
    return ''
  }
}

/** Writes the release identity into `index.html`, not into the bundle: a commit that leaves the web code unchanged
 *  must keep the asset names, or every deploy would offer an update. `src/version.ts` reads it. */
const stampBuild: Plugin = {
  name: 'switchboard-stamp-build',
  transformIndexHtml: () => [{
    tag: 'meta',
    attrs: { name: 'switchboard-build', content: buildVersion(), 'data-commit': buildCommit(), 'data-built': new Date().toISOString() },
    injectTo: 'head',
  }],
}

/** Stamps `dist/sw.js` with a deterministic hash of the built assets so every Vercel deploy triggers a SW update. */
const stampServiceWorker: Plugin = {
  name: 'switchboard-stamp-sw',
  apply: 'build',
  writeBundle(options, bundle) {
    const outDir = options.dir ?? resolve(import.meta.dirname, 'dist')
    const swPath = resolve(outDir, 'sw.js')
    if (!existsSync(swPath)) return
    const swSource = readFileSync(swPath, 'utf8')
    const offlinePath = resolve(outDir, 'offline.html')
    const offlineSource = existsSync(offlinePath) ? readFileSync(offlinePath, 'utf8') : ''
    const hash = createHash('sha256')
      .update(Object.keys(bundle).sort().join('\n'))
      .update('\n')
      .update(swSource)
      .update('\n')
      .update(offlineSource)
      .digest('hex')
      .slice(0, 12)
    writeFileSync(swPath, `// switchboard-build: ${hash}\n${swSource}`)
  },
}

export default defineConfig({
  plugins: [react(), preview, stampBuild, stampServiceWorker],
  // One bundle (React, supabase-js, marked, DOMPurify) of about 170 KB gzipped.
  build: { sourcemap: false, target: 'es2022', chunkSizeWarningLimit: 800 },
})
