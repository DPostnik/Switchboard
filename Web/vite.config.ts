import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, readFileSync, writeFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { defineConfig, type Plugin } from 'vite'
import react from '@vitejs/plugin-react'
import { resolveBuildVersion } from './buildVersion.ts'
import { DIRECT_PROTOCOL_VERSION } from './src/direct.ts'
import { computeWebSourceHash } from './webBuildInfo.ts'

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
function stampBuild(command: 'build' | 'serve'): Plugin {
  let version = ''
  const commit = buildCommit()
  return {
    name: 'switchboard-stamp-build',
    buildStart() {
      const build = resolveBuildVersion({
        repoRoot: resolve(import.meta.dirname, '..'),
        env: process.env,
        allowFallback: command === 'serve',
        logger: console,
      })
      version = build.version
      if (command === 'build') console.info(`[switchboard-build] version=${version} source=${build.source} commit=${commit}`)
    },
    transformIndexHtml: () => [{
      tag: 'meta',
      attrs: { name: 'switchboard-build', content: version, 'data-commit': commit, 'data-built': new Date().toISOString() },
      injectTo: 'head',
    }],
  }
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

let webSourceHash = ''

/** Names the sources of this build; `scripts/build-app.sh` puts `dist` into the Mac app only when they are current. */
const stampBuildInfo: Plugin = {
  name: 'switchboard-build-info',
  apply: 'build',
  // Before the sources are read: an edit during the build then makes the stamp stale, not wrong.
  buildStart() {
    webSourceHash = computeWebSourceHash(resolve(import.meta.dirname, '..'))
  },
  writeBundle(options) {
    const outDir = options.dir ?? resolve(import.meta.dirname, 'dist')
    const info = { commit: buildCommit(), protocolVersion: DIRECT_PROTOCOL_VERSION, webSourceHash }
    writeFileSync(resolve(outDir, 'web-build-info.json'), JSON.stringify(info) + '\n')
  },
}

export default defineConfig(({ command }) => ({
  plugins: [react(), preview, stampBuild(command), stampServiceWorker, stampBuildInfo],
  // For a checkout whose node_modules is read-only.
  cacheDir: process.env.VITE_CACHE_DIR || undefined,
  // One bundle (React, supabase-js, marked, DOMPurify) of about 170 KB gzipped.
  build: { sourcemap: false, target: 'es2022', chunkSizeWarningLimit: 800 },
}))
