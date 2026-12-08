import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { dirname, join, normalize } from 'node:path'
import { fileURLToPath } from 'node:url'
import { marked, type TokensList } from 'marked'
import { expect, test, vi } from 'vitest'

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

const tokenCache = new Map<string, TokensList>()
function documentTokens(path: string) {
  let tokens = tokenCache.get(path)
  if (!tokens) {
    tokens = marked.lexer(readFileSync(join(root, path), 'utf8'))
    tokenCache.set(path, tokens)
  }
  return tokens
}

function collectAnchors(tokens: TokensList, found = new Set<string>()) {
  const nextSuffix = new Map<string, number>()
  marked.walkTokens(tokens, (token) => {
    if (token.type !== 'heading') return
    const slug = token.text
      .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
      .replace(/<[^>]+>/g, '')
      .toLowerCase()
      .replace(/[^\p{L}\p{N}\s_-]/gu, '')
      .replace(/\s/g, '-')
    let anchor = slug
    if (found.has(anchor)) {
      let suffix = nextSuffix.get(slug) ?? 1
      do {
        anchor = `${slug}-${suffix++}`
      } while (found.has(anchor))
      nextSuffix.set(slug, suffix)
    }
    found.add(anchor)
  })
  return found
}

const anchorCache = new Map<string, Set<string>>()
function anchors(path: string) {
  const cached = anchorCache.get(path)
  if (cached) return cached
  const found = collectAnchors(documentTokens(path))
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

function brokenMarkdown(file: string, tokens: TokensList) {
  const problems: string[] = []
  const external = (href: string) => /^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(href)
  const check = (href: string) => {
    if (!href || external(href)) return
    const problem = broken(file, href)
    if (problem) problems.push(problem)
  }
  marked.walkTokens(tokens, (token) => {
    if (token.type === 'html') {
      if (!token.raw.startsWith('<!--'))
        for (const [, href] of token.raw.matchAll(/\b(?:src|srcset|href)="([^"#][^"]*)"/g))
          check(href!)
      return
    }
    if (token.type !== 'link' && token.type !== 'image') return
    check(token.href)
    if (token.type !== 'link' || external(token.href) || token.tokens?.length !== 1) return
    const [first] = token.tokens
    if (first?.type !== 'codespan') return
    const label = first.text
    if (!/^[\w.-]+\/[\w./-]*$/.test(label)) return
    // A same-page link may label a concept such as HTTP/HTTPS rather than a source file.
    if (token.href.startsWith('#') && !/\.[\w-]+$/.test(label)) return
    if (broken(file, label, true) && broken(file, label))
      problems.push(`displayed path ${label} does not exist`)
  })
  return problems
}

function brokenInlineLinks(file: string, source: string) {
  return brokenMarkdown(file, marked.lexer(source))
}

test('duplicate headings skip occupied suffixes without rescanning earlier ones', () => {
  const count = 256
  const found = new Set<string>()
  const probes = vi.spyOn(found, 'has')
  collectAnchors(marked.lexer('# Same-1\n' + '# Same\n'.repeat(count) + '# Same-2\n'), found)
  expect(probes.mock.calls.length).toBeLessThanOrEqual(3 * count)
  expect(found.size).toBe(count + 2)
  expect(found.has(`same-${count}`)).toBe(true)
  expect(found.has('same-2-1')).toBe(true)
})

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

test('valid section anchors do not excuse stale source filenames in code labels', () => {
  expect(brokenInlineLinks('docs/README.md', '[`retired/Factory.sol`](#domains)')).toEqual([
    'displayed path retired/Factory.sol does not exist',
  ])
})

test('literal link syntax cannot consume an adjacent reference link', () => {
  const source = [
    "The literal `[sample](https://example.com/ '` precedes [real][dest] and `')`.",
    '',
    '[dest]: vanished-file.md',
  ].join('\n')
  expect(brokenInlineLinks('docs/README.md', source)).toEqual(['vanished-file.md does not exist'])
  expect(brokenInlineLinks('docs/README.md', '`[sample](vanished-file.md)`')).toEqual([])
})

test('local documentation links and anchors resolve', () => {
  const problems: string[] = []
  // Changing the two historical citations would change deployed bytecode. Allow one per source.
  const legacyGuide = new Set([
    'src/earn/rewards/EarnMerkleRewardDistributor.sol',
    'src/earn/router/SingleZoneEarnRouter.sol',
  ])
  for (const file of files.filter((path) => /\.(md|tsx?|ya?ml|sol|json|toml)$/.test(path))) {
    if (file.endsWith('.md')) {
      for (const problem of brokenMarkdown(file, documentTokens(file)))
        problems.push(`${file}: ${problem}`)
      continue
    }
    // Contract NatSpec also cites repository Markdown outside docs/.
    const contract = file.startsWith('src/') && file.endsWith('.sol')
    const references = contract
      ? /(?<![\w/.-])((?:[\w.-]+\/)+[\w.-]+\.md(?:#[\w-]+)?)/g
      : /(?<![\w/.-])(?:\.\.\/)*(docs\/[\w./-]+\.md(?:#[\w-]+)?)/g
    readFileSync(join(root, file), 'utf8')
      .split('\n')
      .forEach((line, index) => {
        for (const [, target] of line.matchAll(references)) {
          if (target === 'earn/src/AGENTS.md' && legacyGuide.delete(file)) continue
          const problem = broken(file, target!, !contract || !/^\.{1,2}\//.test(target!))
          if (problem) problems.push(`${file}:${index + 1}: ${problem}`)
        }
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
