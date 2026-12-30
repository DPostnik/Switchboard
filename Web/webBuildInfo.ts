import { createHash } from 'node:crypto'
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs'
import { join, relative, sep } from 'node:path'

/** `webSourceHash` of `web-build-info.json`. `source_hash()` in `scripts/build-app.sh` computes the same value
 *  and stages `Web/dist` only when both agree. */
export function computeWebSourceHash(repoRoot: string): string {
  const web = join(repoRoot, 'Web')
  const top = readdirSync(web)
    .filter((name) => ['index.html', 'package.json', 'package-lock.json'].includes(name) || /^tsconfig.*\.json$/.test(name) || name.startsWith('vite.config.'))
    .map((name) => join(web, name))
  const nested = ['public', 'src'].map((name) => join(web, name)).filter((folder) => existsSync(folder))
    .flatMap((folder) => readdirSync(folder, { recursive: true, withFileTypes: true }).map((entry) => join(entry.parentPath, entry.name)))
  const names = [...top, ...nested]
    .filter((path) => !path.endsWith(sep + '.DS_Store') && statSync(path, { throwIfNoEntry: false })?.isFile())
    .map((path) => Buffer.from(relative(repoRoot, path).split(sep).join('/')))
    .sort(Buffer.compare)
  const hash = createHash('sha256')
  for (const name of names) {
    const digest = createHash('sha256').update(readFileSync(join(repoRoot, name.toString()))).digest('hex')
    hash.update(name).update(`\0${digest}\n`)
  }
  return hash.digest('hex')
}
