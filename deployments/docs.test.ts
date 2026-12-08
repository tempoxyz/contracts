import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { dirname, join, normalize } from 'node:path'
import { fileURLToPath } from 'node:url'
import { expect, test } from 'vitest'

const root = fileURLToPath(new URL('../', import.meta.url))
// Membership in the Git file list is case-sensitive, like Linux CI and GitHub, unlike macOS.
const files = execFileSync('git', ['ls-files', '--cached', '--others', '--exclude-standard'], {
  cwd: root,
  encoding: 'utf8',
})
  .split('\n')
  .filter((path) => path && !path.startsWith('lib/'))
const paths = new Set(
  files.flatMap((path) => path.split('/').map((_, i, parts) => parts.slice(0, i + 1).join('/'))),
)

/** GitHub's heading anchors of one Markdown file, outside code fences. */
const anchorCache = new Map<string, Set<string>>()
function anchors(path: string) {
  let found = anchorCache.get(path)
  if (found) return found
  found = new Set()
  const counts = new Map<string, number>()
  let fence = false
  for (const line of readFileSync(join(root, path), 'utf8').split('\n')) {
    if (/^\s*(```|~~~)/.test(line)) fence = !fence
    const heading = fence ? null : /^#{1,6}\s+(.*?)\s*#*\s*$/.exec(line)
    if (!heading) continue
    const slug = heading[1]!
      .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
      .replace(/<[^>]+>/g, '')
      .toLowerCase()
      .replace(/[^\p{L}\p{N}\s_-]/gu, '')
      .replace(/\s/g, '-')
    const count = counts.get(slug) ?? 0
    counts.set(slug, count + 1)
    found.add(count === 0 ? slug : `${slug}-${count}`)
  }
  anchorCache.set(path, found)
  return found
}

/** Why `target`, relative to `from`'s directory (or the root when `fromRoot`), does not resolve. */
function broken(from: string, target: string, fromRoot = false) {
  const [pathPart = '', anchor] = target.split('#')
  const path = pathPart
    ? normalize(join(fromRoot ? '' : dirname(from), decodeURI(pathPart))).replace(/\/$/, '')
    : from
  if (!paths.has(path)) return `${target} does not exist`
  if (anchor && path.endsWith('.md') && !anchors(path).has(anchor))
    return `${target} has no #${anchor}`
  return undefined
}

// Capture a path-shaped code label, if present, along with its destination.
function brokenInlineLinks(file: string, line: string) {
  const links = /(?:\[`([\w.-]+\/[\w./-]*)`)?\]\(([^)\s]+)(?:\s+(?:"[^"]*"|'[^']*'|\([^()]*\)))?\)/g
  const problems: string[] = []
  for (const [, label, target] of line.matchAll(links)) {
    if (!target || /^(https?:|mailto:)/.test(target)) continue
    const problem = broken(file, target)
    if (problem) problems.push(problem)
    if (label && !target.startsWith('#') && broken(file, label, true) && broken(file, label))
      problems.push(`displayed path ${label} does not exist`)
  }
  return problems
}

test('a renamed top-level directory cannot hide a stale path label', () => {
  const from = 'docs/README.md'
  const missing = 'removed-directory/EarnFactory.sol'
  const file = 'src/earn/core/EarnFactory.sol'
  expect(brokenInlineLinks(from, `[\`${missing}\`](../${file})`)).toEqual([
    `displayed path ${missing} does not exist`,
  ])
  for (const label of [file, `../${file}`])
    expect(brokenInlineLinks(from, `[\`${label}\`](../${file})`)).toEqual([])
  expect(brokenInlineLinks(from, `[\`${missing}\`](https://example.com/)`)).toEqual([])
})

test('a link title does not hide a stale displayed path', () => {
  const label = 'src/earn/core/EarnFactory-old.sol'
  expect(
    brokenInlineLinks(
      'docs/README.md',
      `[\`${label}\`](../src/earn/core/EarnFactory.sol "Factory")`,
    ),
  ).toEqual([`displayed path ${label} does not exist`])
})

test('fragment links may label sections with slash-delimited terms', () => {
  expect(brokenInlineLinks('docs/README.md', '[`HTTP/HTTPS`](#domains)')).toEqual([])
  expect(brokenInlineLinks('docs/README.md', '[`HTTP/HTTPS`](#missing)')).toEqual([
    '#missing has no #missing',
  ])
})

test('local documentation links and anchors resolve', () => {
  const problems: string[] = []
  // Changing the two historical citations would change deployed bytecode. Allow one per source.
  const legacyGuide = new Set([
    'src/earn/rewards/EarnMerkleRewardDistributor.sol',
    'src/earn/router/SingleZoneEarnRouter.sol',
  ])
  for (const file of files.filter((path) => /\.(md|tsx?|ya?ml|sol|json|toml)$/.test(path))) {
    let fence = false
    readFileSync(join(root, file), 'utf8')
      .split('\n')
      .forEach((line, index) => {
        const report = (problem: string | undefined) =>
          problem && problems.push(`${file}:${index + 1}: ${problem}`)
        if (!file.endsWith('.md')) {
          // Contract NatSpec also cites repository Markdown outside docs/.
          const contract = file.startsWith('src/') && file.endsWith('.sol')
          const references = contract
            ? /(?<![\w/.-])((?:[\w.-]+\/)+[\w.-]+\.md(?:#[\w-]+)?)/g
            : /(?<![\w/.-])(?:\.\.\/)*(docs\/[\w./-]+\.md(?:#[\w-]+)?)/g
          for (const [, target] of line.matchAll(references)) {
            if (target === 'earn/src/AGENTS.md' && legacyGuide.delete(file)) continue
            report(broken(file, target!, !contract || !/^\.{1,2}\//.test(target!)))
          }
          return
        }
        if (/^\s*(```|~~~)/.test(line)) fence = !fence
        if (fence) return
        for (const problem of brokenInlineLinks(file, line)) report(problem)
        for (const [, target] of line.matchAll(/\b(?:src|srcset|href)="([^"#][^"]*)"/g))
          if (!/^https?:/.test(target!)) report(broken(file, target!))
      })
  }
  expect(problems).toEqual([])
})

test('first-party guides link to address records instead of freezing a network address', () => {
  const copies = files
    .filter(
      (path) =>
        path.endsWith('.md') &&
        (path === 'README.md' || /^(docs|deployments|profiles)\//.test(path)) &&
        path !== 'docs/audits.md' &&
        !path.startsWith('docs/threat-models/'),
    )
    .flatMap((path) =>
      readFileSync(join(root, path), 'utf8')
        .split('\n')
        .flatMap((line, index) =>
          /\b0x[\da-f]{40}\b/i.test(line) ? [`${path}:${index + 1}`] : [],
        ),
    )
  expect(copies).toEqual([])
})
