import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'

export type BuildVersion = { version: string; source: 'env' | 'git' | 'git-unshallow' | 'fallback' }

type Options = {
  repoRoot: string
  env: NodeJS.ProcessEnv
  /** The dev server may show the release number; a production build must stop instead of publishing a wrong version. */
  allowFallback: boolean
  logger: { warn(message: string): void }
}

const VERSION_PATTERN = /^\d+\.\d+\.\d+$/

function failureText(error: unknown): string {
  const stderr = (error as { stderr?: string }).stderr?.trim()
  // A remote URL in git's message can carry credentials.
  return (stderr || String(error)).replace(/\/\/[^/@\s]+@/g, '//')
}

/** The version of the checked-out commit, from the same script that versions the Mac app. */
export function resolveBuildVersion({ repoRoot, env, allowFallback, logger }: Options): BuildVersion {
  const override = env.SWITCHBOARD_APP_VERSION?.trim()
  if (override) {
    if (!VERSION_PATTERN.test(override)) throw new Error(`SWITCHBOARD_APP_VERSION is not X.Y.Z: ${JSON.stringify(override)}`)
    return { version: override, source: 'env' }
  }

  const run = (command: string, ...args: string[]) => execFileSync(command, args, {
    cwd: repoRoot,
    env: { ...env, GIT_TERMINAL_PROMPT: '0' },
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
    timeout: 120_000,
  }).trim()
  const failures: string[] = []
  const attempt = <T>(action: () => T): T | undefined => {
    try {
      return action()
    } catch (error) {
      failures.push(failureText(error))
      return undefined
    }
  }
  const compute = () => attempt(() => {
    const version = run('python3', '-B', 'scripts/app-version.py')
    if (!VERSION_PATTERN.test(version)) throw new Error(`scripts/app-version.py printed ${JSON.stringify(version)}`)
    return version
  })

  const version = compute()
  if (version) return { version, source: 'git' }

  // Vercel clones only the latest commits, usually without the release that the count starts from.
  const onVercel = env.VERCEL === '1' || env.VERCEL === 'true'
  if (onVercel && attempt(() => run('git', 'rev-parse', '--is-shallow-repository')) === 'true') {
    const unshallow = (...source: string[]) => attempt(() => {
      run('git', 'fetch', '--unshallow', '--tags', ...source)
      return true
    })
    const github = githubSource(env)
    if (unshallow('origin') || (github && unshallow(...github))) {
      const full = compute()
      if (full) return { version: full, source: 'git-unshallow' }
    }
  }

  const reason = failures.join('\n')
  if (!allowFallback) {
    throw new Error(`Cannot compute the app version:\n${reason}\n`
      + 'Run `git fetch --unshallow --tags`, or set SWITCHBOARD_APP_VERSION=X.Y.Z for a build without git history.')
  }
  const release = releaseVersion(repoRoot)
  logger.warn(`[switchboard-build] Cannot compute the app version, using ${release}:\n${reason}`)
  return { version: release, source: 'fallback' }
}

/** Vercel's clone can lack the `origin` remote; a public GitHub repository is readable by URL. */
function githubSource(env: NodeJS.ProcessEnv): [url: string, ref: string] | undefined {
  const { VERCEL_GIT_PROVIDER: provider, VERCEL_GIT_REPO_OWNER: owner = '', VERCEL_GIT_REPO_SLUG: slug = '' } = env
  const name = /^[A-Za-z0-9._-]+$/
  if (provider !== 'github' || !name.test(owner) || !name.test(slug)) return undefined
  const ref = env.VERCEL_GIT_COMMIT_REF ?? ''
  return [`https://github.com/${owner}/${slug}.git`, /^[A-Za-z0-9_][A-Za-z0-9._/-]*$/.test(ref) ? ref : 'HEAD']
}

function releaseVersion(repoRoot: string): string {
  try {
    const release = readFileSync(resolve(repoRoot, 'VERSION'), 'utf8').trim()
    return VERSION_PATTERN.test(release) ? release : 'dev'
  } catch {
    return 'dev'
  }
}
