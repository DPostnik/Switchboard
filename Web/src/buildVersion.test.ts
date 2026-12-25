import { execFileSync } from 'node:child_process'
import { copyFileSync, cpSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import { resolveBuildVersion } from '../buildVersion'

const script = resolve(import.meta.dirname, '../../scripts/app-version.py')
const root = realpathSync(mkdtempSync(join(tmpdir(), 'switchboard-build-version-')))
const origin = join(root, 'origin')
const originURL = pathToFileURL(origin).href

// The host's git settings and a real Vercel or override environment must not reach the fixtures.
const env: NodeJS.ProcessEnv = {
  ...Object.fromEntries(Object.entries(process.env).filter(([key]) => !/^(GIT_|VERCEL|SWITCHBOARD_APP_VERSION$)/.test(key))),
  GIT_CONFIG_GLOBAL: '/dev/null',
  GIT_CONFIG_SYSTEM: '/dev/null',
  GIT_CEILING_DIRECTORIES: root,
  GIT_AUTHOR_NAME: 'Test',
  GIT_AUTHOR_EMAIL: 'test@example.com',
  GIT_COMMITTER_NAME: 'Test',
  GIT_COMMITTER_EMAIL: 'test@example.com',
}

function git(cwd: string, ...args: string[]): string {
  return execFileSync('git', args, { cwd, env, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
}

function clone(name: string, ...args: string[]): string {
  const directory = join(root, name)
  git(root, 'clone', '-q', ...args, originURL, directory)
  return directory
}

function shallowDetachedClone(name: string): string {
  const directory = clone(name, '--depth=2')
  git(directory, 'checkout', '-q', '--detach')
  return directory
}

function build(repoRoot: string, extra: NodeJS.ProcessEnv = {}, allowFallback = false) {
  const logger = { warn: vi.fn<(message: string) => void>() }
  return { logger, resolve: () => resolveBuildVersion({ repoRoot, env: { ...env, ...extra }, allowFallback, logger }) }
}

/** Switchboard's external sandbox wraps git and refuses `git fetch` from `file://`; CI and a normal shell allow it. */
function fileFetchBlocked(): boolean {
  const probe = join(root, 'probe')
  git(root, 'init', '-q', probe)
  try {
    git(probe, 'fetch', '-q', pathToFileURL(probe).href)
    return false
  } catch (error) {
    return /transport 'file' not allowed/.test(String((error as { stderr?: string }).stderr))
  }
}
const skipFetch = fileFetchBlocked()

beforeAll(() => {
  mkdirSync(join(origin, 'scripts'), { recursive: true })
  git(origin, 'init', '-q', '-b', 'main')
  copyFileSync(script, join(origin, 'scripts/app-version.py'))
  writeFileSync(join(origin, 'VERSION'), '1.2.0\n')
  git(origin, 'add', '.')
  git(origin, 'commit', '-q', '-m', 'Release 1.2.0')
  git(origin, 'tag', 'v1.2.0')
  for (let number = 1; number <= 5; number++) git(origin, 'commit', '-q', '--allow-empty', '-m', `Change ${number}`)
})

afterAll(() => rmSync(root, { recursive: true, force: true }))

describe('build version', () => {
  it('counts the commits since the release in a full clone', () => {
    expect(build(clone('full')).resolve()).toEqual({ version: '1.2.5', source: 'git' })
  })

  it('stops a production build in a shallow clone outside Vercel', () => {
    const directory = shallowDetachedClone('shallow')
    expect(build(directory).resolve).toThrow(/shallow clone[^]*git fetch --unshallow --tags[^]*SWITCHBOARD_APP_VERSION=X\.Y\.Z/)
    expect(git(directory, 'rev-parse', '--is-shallow-repository')).toBe('true')
  })

  it.skipIf(skipFetch)('completes the shallow clone on Vercel from origin', () => {
    expect(build(shallowDetachedClone('vercel'), { VERCEL: '1' }).resolve()).toEqual({ version: '1.2.5', source: 'git-unshallow' })
  })

  it.skipIf(skipFetch)('completes the shallow clone on Vercel from GitHub when origin is missing', () => {
    const directory = shallowDetachedClone('vercel-no-origin')
    git(directory, 'remote', 'remove', 'origin')
    const vercel = {
      VERCEL: '1',
      VERCEL_GIT_PROVIDER: 'github',
      VERCEL_GIT_REPO_OWNER: 'owner',
      VERCEL_GIT_REPO_SLUG: 'repo',
      VERCEL_GIT_COMMIT_REF: 'main',
      // Serves the GitHub URL from the local origin, so the test needs no network.
      GIT_CONFIG_COUNT: '1',
      GIT_CONFIG_KEY_0: `url.${originURL}.insteadOf`,
      GIT_CONFIG_VALUE_0: 'https://github.com/owner/repo.git',
    }
    expect(build(directory, { ...vercel, VERCEL_GIT_REPO_OWNER: '../owner' }).resolve).toThrow(/Cannot compute the app version/)
    expect(build(directory, vercel).resolve()).toEqual({ version: '1.2.5', source: 'git-unshallow' })
  })

  it('needs a valid SWITCHBOARD_APP_VERSION without git', () => {
    const directory = join(root, 'no-git')
    cpSync(join(origin, 'scripts'), join(directory, 'scripts'), { recursive: true })
    copyFileSync(join(origin, 'VERSION'), join(directory, 'VERSION'))
    expect(build(directory).resolve).toThrow(/SWITCHBOARD_APP_VERSION=X\.Y\.Z/)
    expect(build(directory, { SWITCHBOARD_APP_VERSION: '1.2.5' }).resolve()).toEqual({ version: '1.2.5', source: 'env' })
    expect(build(directory, { SWITCHBOARD_APP_VERSION: 'v1.2' }).resolve).toThrow(/not X\.Y\.Z/)
  })

  it('warns and shows the release number in the dev server', () => {
    const { logger, resolve: run } = build(shallowDetachedClone('serve'), {}, true)
    expect(run()).toEqual({ version: '1.2.0', source: 'fallback' })
    expect(logger.warn).toHaveBeenCalledOnce()
  })
})
