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
  const from = 'docs/audits.md'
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
      'docs/audits.md',
      `[\`${label}\`](../src/earn/core/EarnFactory.sol "Factory")`,
    ),
  ).toEqual([`displayed path ${label} does not exist`])
})

test('fragment links may label sections with slash-delimited terms', () => {
  expect(brokenInlineLinks('docs/audits.md', '[`HTTP/HTTPS`](#coverage)')).toEqual([])
  expect(brokenInlineLinks('docs/audits.md', '[`HTTP/HTTPS`](#missing)')).toEqual([
    '#missing has no #missing',
  ])
})

test('valid section anchors do not excuse stale source filenames in code labels', () => {
  expect(brokenInlineLinks('docs/audits.md', '[`retired/Factory.sol`](#coverage)')).toEqual([
    'displayed path retired/Factory.sol does not exist',
  ])
})

test('literal link syntax cannot consume an adjacent reference link', () => {
  const source = [
    "The literal `[sample](https://example.com/ '` precedes [real][dest] and `')`.",
    '',
    '[dest]: vanished-file.md',
  ].join('\n')
  expect(brokenInlineLinks('docs/audits.md', source)).toEqual(['vanished-file.md does not exist'])
  expect(brokenInlineLinks('docs/audits.md', '`[sample](vanished-file.md)`')).toEqual([])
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

test('fee specification headings quoted in Solidity still resolve', () => {
  const headings = new Set<string>()
  marked.walkTokens(documentTokens('docs/earn/architecture/fees.md'), (token) => {
    if (token.type === 'heading') headings.add(token.text)
  })
  const references = files
    .filter((file) => file.startsWith('src/earn/') && file.endsWith('.sol'))
    .flatMap((file) => {
      const source = readFileSync(join(root, file), 'utf8').replace(/\s*\n\s*\/\/\/\s*/g, ' ')
      return [...source.matchAll(/fees\.md, "([^"]+)"(?: and "([^"]+)")?/g)].flatMap(
        ([, first, second]) => (second ? [first!, second] : [first!]),
      )
    })
  expect(references.length).toBeGreaterThan(0)
  expect(references.filter((name) => !headings.has(name))).toEqual([])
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

// Prose cannot run, so the commands and paths it names are checked against the repository instead.
const guides = files.filter((path) => path.endsWith('.md') && path !== 'vendor/VENDORED.md')
const directories = new Set(
  files.filter((path) => path.includes('/')).map((path) => path.split('/')[0]!),
)

/** Backticked repository paths a guide names that neither exist nor are ignored outputs. */
function missingPaths(file: string, tokens: TokensList, ignored: (paths: string[]) => Set<string>) {
  const named: string[] = []
  marked.walkTokens(tokens, (token) => {
    if (token.type !== 'codespan') return
    const text = token.text
      .replace(/&#39;/g, "'")
      .replace(/&quot;/g, '"')
      .replace(/&amp;/g, '&')
    if (!/^\.?[\w-]+\/[\w./@-]*(?::\d+(?:-\d+)?)?$/.test(text)) return
    const path = text.replace(/:\d+(?:-\d+)?$/, '').replace(/\/$/, '')
    if (directories.has(path.split('/')[0]!) && !paths.has(path)) named.push(path)
  })
  const outputs = named.length ? ignored(named) : new Set<string>()
  return named
    .filter((path) => !outputs.has(path))
    .map((path) => `${file}: \`${path}\` does not exist`)
}

function gitIgnored(candidates: string[]) {
  try {
    const out = execFileSync('git', ['check-ignore', '--no-index', '--stdin'], {
      cwd: root,
      encoding: 'utf8',
      // A directory pattern such as `e2e/.results/` matches only the path with its trailing slash.
      input: candidates.flatMap((path) => [path, `${path}/`]).join('\n'),
    })
    return new Set(
      out
        .split('\n')
        .filter(Boolean)
        .map((path) => path.replace(/\/$/, '')),
    )
  } catch {
    // check-ignore exits 1 when it matches nothing.
    return new Set<string>()
  }
}

test('a backticked path counts only when it exists or is an ignored output', () => {
  const tokens = (source: string) => marked.lexer(source)
  const none = () => new Set<string>()
  expect(missingPaths('README.md', tokens('`src/earn/core/EarnFees.sol:62`'), none)).toEqual([])
  expect(missingPaths('README.md', tokens('`src/earn/core/Retired.sol`'), none)).toEqual([
    'README.md: `src/earn/core/Retired.sol` does not exist',
  ])
  expect(missingPaths('README.md', tokens('`src/out/`'), () => new Set(['src/out']))).toEqual([])
  // Shell, globs and paths outside the repository's own directories are not repository paths.
  expect(missingPaths('README.md', tokens('`test/**/*.t.sol` `owner/name` `a b/c`'), none)).toEqual(
    [],
  )
})

test('guides name repository paths that exist', () => {
  expect(guides.flatMap((file) => missingPaths(file, documentTokens(file), gitIgnored))).toEqual([])
})

// pnpm's own commands, which guides may run without a script of that name.
const pnpmCommands = new Set(
  'add audit bin create dlx env exec fetch i import init install link list ls outdated pack patch prune publish rebuild remove root run setup store test up update why x'.split(
    ' ',
  ),
)

function scripts() {
  const names = new Set<string>()
  for (const manifest of files.filter(
    (path) => path === 'package.json' || path.endsWith('/package.json'),
  ))
    for (const name of Object.keys(
      (JSON.parse(readFileSync(join(root, manifest), 'utf8')) as { scripts?: object }).scripts ??
        {},
    ))
      names.add(name)
  return names
}

test('guides run package scripts that exist', () => {
  const known = scripts()
  const missing = guides.flatMap((file) =>
    [...readFileSync(join(root, file), 'utf8').matchAll(/\bpnpm (?:run )?([a-z][\w:-]*)/g)]
      .map(([, name]) => name!)
      .filter((name) => !pnpmCommands.has(name) && !known.has(name))
      .map((name) => `${file}: pnpm ${name}`),
  )
  expect(missing).toEqual([])
})

test('guides select Foundry profiles that exist', () => {
  const profiles = new Set(
    [
      ...readFileSync(join(root, 'foundry.toml'), 'utf8').matchAll(/^\[profile\.([\w-]+)[.\]]/gm),
    ].map(([, name]) => name!),
  )
  const missing = guides.flatMap((file) =>
    [...readFileSync(join(root, file), 'utf8').matchAll(/FOUNDRY_PROFILE=([\w-]+)/g)]
      .filter(([, name]) => !profiles.has(name!))
      .map(([, name]) => `${file}: FOUNDRY_PROFILE=${name}`),
  )
  expect(missing).toEqual([])
})

test('guides state the toolchain versions the repository pins', () => {
  const [, solidity] = /SOLC_WRAPPER_VERSION=([\d.]+)/.exec(
    readFileSync(join(root, 'solar-solc'), 'utf8'),
  )!
  const pins = [
    ...readFileSync(join(root, '.github/actions/setup/action.yml'), 'utf8').matchAll(
      /^\s+version: v(\d+\.\d+\.\d+)\s*$/gm,
    ),
  ]
  expect(pins).toHaveLength(1)
  const foundry = pins[0]![1]!
  const order = (version: string) => version.split('.').map(Number)
  const atMost = (a: string, b: string) => {
    const [x, y] = [order(a), order(b)]
    const i = x.findIndex((part, index) => part !== y[index])
    return i === -1 || x[i]! < y[i]!
  }
  const stale = guides.flatMap((file) =>
    readFileSync(join(root, file), 'utf8')
      .split('\n')
      .flatMap((line, index) => {
        const at = `${file}:${index + 1}`
        const found: string[] = []
        for (const [, version] of line.matchAll(/\bSolidity\s+`?(\d+\.\d+\.\d+)/g))
          if (version !== solidity) found.push(`${at}: Solidity ${version}, pinned ${solidity}`)
        for (const [, version, later] of line.matchAll(/\bFoundry v(\d+\.\d+\.\d+)( or later)?/g))
          if (later ? !atMost(version!, foundry) : version !== foundry)
            found.push(`${at}: Foundry v${version}${later ?? ''}, pinned v${foundry}`)
        return found
      }),
  )
  expect(stale).toEqual([])
})
