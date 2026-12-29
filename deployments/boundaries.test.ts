import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { dirname, join, normalize } from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  parseAbi,
  toEventSelector,
  toEventSignature,
  toFunctionSelector,
  toFunctionSignature,
  type Abi,
  type AbiEvent,
  type AbiFunction,
} from 'viem'
import { parseSync } from 'vp'
import { describe, expect, test } from 'vitest'

import * as generated from './abis/generated.js'
import { targets } from './mutation/mutation.js'

/*
 * Repository boundaries that used to live only in the agent guides. Each test names the rule it
 * holds; a failure means the change crosses the boundary, not that the test needs widening.
 */

const root = fileURLToPath(new URL('../', import.meta.url))
const tracked = (...patterns: string[]) =>
  execFileSync('git', ['ls-files', '--', ...patterns], { cwd: root, encoding: 'utf8' })
    .split('\n')
    .filter(Boolean)
const read = (path: string) => readFileSync(join(root, path), 'utf8')

/**
 * Lexes Solidity: the code with comments and string contents blanked (line breaks kept), and the
 * path string of every import directive. Strings and comments can hide neither code nor imports.
 */
function lex(source: string) {
  const unescape = (contents: string) =>
    contents.replace(
      /\\(?:x([\da-fA-F]{2})|u([\da-fA-F]{4})|(\r\n|[\n\r])|([\s\S]))/g,
      (_, hex?: string, unicode?: string, newline?: string, other?: string) => {
        if (hex || unicode) return String.fromCharCode(parseInt((hex ?? unicode)!, 16))
        if (newline) return ''
        return { n: '\n', r: '\r', t: '\t' }[other!] ?? other!
      },
    )
  const tokens =
    /\/\/[^\n\r]*|\/\*[\s\S]*?(?:\*\/|$)|"(?:[^"\\\n\r]|\\[\s\S])*"|'(?:[^'\\\n\r]|\\[\s\S])*'|[A-Za-z_$][\w$]*|\s+|[\s\S]/gy
  let code = ''
  const paths: string[] = []
  let importing = false
  let previous = ''
  for (const [token] of source.matchAll(tokens)) {
    if (/^\s|^\/[/*]/.test(token)) {
      code += token.replace(/[^\n\r]/g, ' ')
      continue
    }
    if (token.length > 1 && (token[0] === '"' || token[0] === "'")) {
      const contents = token.slice(1, -1)
      if (importing) paths.push(unescape(contents))
      code += token[0] + contents.replace(/[^\n\r]/g, ' ') + token[0]
    } else {
      if (token === 'import' && previous !== '.') importing = true
      if (token === ';') importing = false
      code += token
    }
    previous = token
  }
  return { code, paths }
}
const withoutComments = (source: string) => lex(source).code

const remappings = [...read('foundry.toml').matchAll(/^\s*"([^"=]+)=([^"]+)",?$/gm)].map(
  ([, from, to]) => [from!, to!] as const,
)

/** Every import of a Solidity file, resolved to a repository path. */
function imports(file: string) {
  return lex(read(file)).paths.map((path) => {
    if (path.startsWith('.')) return normalize(join(dirname(file), path))
    const mapping = remappings.find(([from]) => path.startsWith(from))
    return normalize(mapping ? mapping[1] + path.slice(mapping[0].length) : path)
  })
}

/** The card provider a path belongs to, its vendored code included. */
const provider = (path: string) => /^(?:src\/spend\/providers|vendor)\/([^/]+)\//.exec(path)?.[1]

/** Why importing the target from the file crosses a domain boundary, if it does. */
function crossing(file: string, target: string): string | undefined {
  if (/^src\/earn\/(core|router)\//.test(file) && target.startsWith('src/earn/engines/'))
    return 'the vault and router depend on engine interfaces, not venue implementations'
  if (
    /^src\/(earn|interfaces\/earn)\//.test(file) &&
    /^src\/(zone|spend|endpoints|interfaces\/(zone|spend|endpoints))\//.test(target)
  )
    return 'Earn imports neither the Zone router, the endpoints nor card spend'
  if (
    /^src\/(zone|interfaces\/zone)\//.test(file) &&
    /^src\/(earn|spend|endpoints|interfaces\/(spend|endpoints))\//.test(target)
  )
    return 'the Zone router imports only Earn interfaces'
  if (
    /^src\/(spend\/(?!providers\/)|interfaces\/spend\/)/.test(file) &&
    /^(src\/spend\/providers|vendor)\//.test(target)
  )
    return 'the card spend core names no provider'
  if (provider(file) && provider(target) && provider(file) !== provider(target))
    return 'one provider never imports another'
  if (/^src\/(earn|zone|interfaces)\//.test(file) && target.startsWith('vendor/'))
    return 'vendored provider code is reachable only from its provider'
  if (!file.startsWith('src/demo/') && target.startsWith('src/demo/'))
    return 'demo contracts are test scaffolding, never deployed'
  return undefined
}

describe('Solidity domain boundaries', () => {
  test('classifies crossings', () => {
    for (const file of [
      'src/earn/core/EarnVault.sol',
      'src/earn/router/SingleZoneEarnRouter.sol',
    ]) {
      expect(crossing(file, 'src/earn/engines/hold/HoldEngine.sol')).toBeDefined()
      expect(crossing(file, 'src/interfaces/earn/engines/IEarnEngine.sol')).toBeUndefined()
    }
    expect(crossing('src/spend/providers/new/X.sol', 'vendor/rain/Y.sol')).toBeDefined()
    expect(crossing('src/earn/core/EarnVault.sol', 'src/zone/ZoneRouter.sol')).toBeDefined()
    expect(
      crossing('src/zone/ZoneRouter.sol', 'src/interfaces/earn/IEarnVault.sol'),
    ).toBeUndefined()
    expect(crossing('src/zone/ZoneRouter.sol', 'src/earn/core/EarnVault.sol')).toBeDefined()
    expect(
      crossing('src/spend/CardSpender.sol', 'src/spend/providers/rain/RainProvider.sol'),
    ).toBeDefined()
    expect(
      crossing('src/spend/providers/rain/X.sol', 'src/spend/providers/bridge/Y.sol'),
    ).toBeDefined()
    expect(crossing('src/spend/providers/bridge/X.sol', 'vendor/bridge/Y.sol')).toBeUndefined()
    expect(crossing('src/spend/providers/rain/X.sol', 'vendor/bridge/Y.sol')).toBeDefined()
    expect(crossing('src/spend/CardSpender.sol', 'src/zone/ZoneRouter.sol')).toBeUndefined()
    expect(crossing('src/earn/core/EarnVault.sol', 'src/demo/DemoParPool.sol')).toBeDefined()
  })

  test('finds every import directive, whatever surrounds it', () => {
    const source = [
      'string constant A = "import x";',
      "import { B } from '../zone/B.sol';",
      '// import "c.sol";',
      'import "./D.sol" as D;',
      'bytes constant E = hex"00"; /* import "f.sol"; */ import {G} from "g/G.sol";',
      'string constant H = "a\\',
      '"; import {I} from "./I\\',
      '.sol"; uint x = y.import;',
      '// comment\rimport "\\x2e/J\\u002esol";',
    ].join('\n')
    expect(lex(source).paths).toEqual(['../zone/B.sol', './D.sol', 'g/G.sol', './I.sol', './J.sol'])
  })

  test('each domain has interfaces, tests and deployment scripts in the shared project', () => {
    const files = tracked('src/**.sol', 'test/**.sol', 'script/**.sol')
    const domains = new Set(
      files.flatMap((file) => {
        const domain = /^src\/(?!demo\/|interfaces\/)([^/]+)\//.exec(file)?.[1]
        return domain ? [domain] : []
      }),
    )
    for (const domain of domains) {
      for (const folder of ['src/interfaces', 'test', 'script']) {
        const prefix = folder + '/' + domain + '/'
        expect(
          files.some((path) => path.startsWith(prefix)),
          prefix,
        ).toBe(true)
      }
    }
    // The Rain fixture reproduces the upstream compiler settings for vendored sources.
    expect(
      tracked('foundry.toml', '*/foundry.toml', ':!vendor/**', ':!script/spend/rain/foundry.toml'),
    ).toEqual(['foundry.toml'])
  })

  test('first-party Solidity declares a license and imports local sources relatively', () => {
    const files = tracked('src/**.sol', 'test/**.sol', 'script/**.sol')
    expect(files.filter((file) => !/^\/\/ SPDX-License-Identifier: \S/.test(read(file)))).toEqual(
      [],
    )
    expect(
      tracked('src/**.sol').flatMap((file) =>
        lex(read(file))
          .paths.filter((path) => path.startsWith('src/'))
          .map((path) => file + ': ' + path),
      ),
    ).toEqual([])
  })

  test('imports flow from spend to Zone to Earn, with providers kept apart', () => {
    const files = tracked('src/**.sol')
    expect(files.length).toBeGreaterThan(50)
    const problems = files.flatMap((file) =>
      imports(file).flatMap((target) => {
        const why = crossing(file, target)
        return why ? [file + ' imports ' + target + ': ' + why] : []
      }),
    )
    expect(problems).toEqual([])
  })
})

test('no contract names the Zone callback senderTag outside the external interface', () => {
  // Zones hide activity from outsiders: a contract that names the tag can emit or store it.
  const hits = tracked('src/**.sol', ':!src/interfaces/external/**').filter((file) =>
    /\bsenderTag\b/.test(withoutComments(read(file))),
  )
  expect(hits).toEqual([])
  // Nor names it under another name: every callback leaves the tag parameter unnamed.
  const callbacks = tracked('src/**.sol', ':!src/interfaces/**').flatMap((file) =>
    [...withoutComments(read(file)).matchAll(/function\s+onWithdrawalReceived\s*\(([^)]*)\)/g)].map(
      ([, params]) => file + ': ' + params!.split(',')[2]!.trim(),
    ),
  )
  expect(callbacks.length).toBeGreaterThan(0)
  expect(callbacks.filter((entry) => !entry.endsWith(': bytes32'))).toEqual([])
})

/**
 * The only administrative functions among the routers, spenders, endpoints and card programs. An
 * endpoint has one operator, which adds routes and stops them. No entry may change a registered
 * route's terms, choose a payee outside a route or move a balance.
 */
const reviewedAdministration: Record<string, string> = {
  'src/endpoints/ZoneEndpoint.sol operator': 'names the operator',
  'src/endpoints/ZoneEndpoint.sol pendingOperator': 'names the nominated operator',
  'src/endpoints/ZoneEndpoint.sol transferOperator':
    'nominates the next operator, which gains nothing until it accepts',
  'src/endpoints/ZoneEndpoint.sol acceptOperator': 'only the nominated operator can call it',
  'src/endpoints/ZoneEndpoint.sol disable':
    'retires one route for good; its callbacks bounce, and no term changes',
  'src/endpoints/ZoneEndpoint.sol activateReturns':
    "one-way, per Portal: returns go to the withdrawal's fallback recipient, and only a Portal with returnToZone passes",
  'src/endpoints/EarnEndpoint.sol registerVault':
    'adds a route under a new ID; an existing ID never changes',
  'src/endpoints/BridgeCardEndpoint.sol registerProgram':
    'adds a route under a new ID, to a destination the program already authorizes',
  'src/endpoints/BridgeCardEndpoint.sol registerConvertedProgram':
    'as registerProgram, for a route that converts at par',
}

test('routers, spenders, endpoints and card programs are immutable apart from the reviewed endpoint operator', () => {
  const administrative =
    /^(owner|pendingOwner|transferOwnership|acceptOwnership|renounceOwnership|operator|pendingOperator|transferOperator|acceptOperator|set[A-Z]\w*|(?:register|disable|enable|activate)(?:[A-Z]\w*)?|pause|unpause|upgrade\w*|initialize|migrate\w*|grantRole|revokeRole)$/
  const immutable: Record<string, Abi> = {
    zoneRouterAbi: generated.zoneRouterAbi,
    zoneRouterFactoryAbi: generated.zoneRouterFactoryAbi,
    sendSpenderAbi: generated.sendSpenderAbi,
    earnRouterAbi: generated.earnRouterAbi,
    cardFactoryAbi: generated.cardFactoryAbi,
    cardSpenderAbi: generated.cardSpenderAbi,
    bridgeProviderAbi: generated.bridgeProviderAbi,
  }
  const found = Object.entries(immutable).flatMap(([name, abi]) =>
    abi.flatMap((item) =>
      item.type === 'function' && administrative.test(item.name) ? [name + '.' + item.name] : [],
    ),
  )
  expect(found).toEqual([])
  // The ABIs above miss contracts with no generated ABI, so also read every router and spend source.
  const declared = tracked(
    'src/zone/**.sol',
    'src/endpoints/**.sol',
    'src/spend/**.sol',
    'src/earn/router/**.sol',
  )
    .filter((file) => !/\/I[A-Z]\w*\.sol$/.test(file))
    .flatMap((file) => {
      const source = withoutComments(read(file))
      const functions = [
        ...source.matchAll(/function\s+(\w+)\s*\([^)]*\)[^{;]*\b(external|public)\b/g),
      ]
        .filter(([, name]) => administrative.test(name!))
        .map(([, name]) => file + ' ' + name)
      // A public state variable's getter is external too.
      const getters = [
        ...source.matchAll(
          /\bpublic\s+(?:(?:constant|immutable|transient|override)\s+)*(\w+)\s*[;=]/g,
        ),
      ]
        .filter(([, name]) => administrative.test(name!))
        .map(([, name]) => file + ' ' + name)
      const bases = [...source.matchAll(/\b(?:abstract\s+)?contract\s+\w+\s+is\s+([^{]+)\{/g)]
        .filter(([, list]) =>
          /\b(Ownable|Pausable|UUPS|AccessControl|Initializable)\w*/.test(list!),
        )
        .map(([, list]) => file + ' is ' + list!.trim())
      return [...functions, ...getters, ...bases]
    })
  expect([...declared].sort()).toEqual(Object.keys(reviewedAdministration).sort())
})

test('the EarnVault proxy implementation has no upgrade entrypoint', () => {
  const names = (generated.earnVaultAbi as Abi).flatMap((item) =>
    item.type === 'function' ? [item.name] : [],
  )
  expect(names.filter((name) => /upgrade|proxiable/i.test(name))).toEqual([])
})

/**
 * Hand-written fragments (functions, events, errors) of this repository's own ABIs, which drift from the build. The baseline
 * counts, per file, those that predate this check; remove an entry by importing the ABI from
 * '@tempoxyz/contracts/abis' instead. Generic ERC-20 and ownership reads are not ours alone.
 */
const handWrittenBaseline: Record<string, number> = {
  'deployments/modules/zone-router/inspection.ts PROVIDER()': 1,
  'deployments/modules/zone-router/inspection.ts ROUTER_FACTORY()': 1,
  'deployments/modules/zone-router/inspection.ts convertVault()': 1,
  'deployments/modules/zone-router/inspection.ts customerId()': 1,
  'deployments/modules/zone-router/inspection.ts isDeployed(address)': 1,
  'deployments/modules/zone-router/inspection.ts pool()': 1,
  'deployments/modules/zone-router/seeds.ts convertAsset()': 1,
  'deployments/modules/zone-router/seeds.ts parToken()': 1,
  'e2e/spend/bridge/src/router.ts deposit(uint256,address,uint256)': 1,
  'e2e/spend/bridge/src/router.ts event Deposited(address,address,uint256,uint256)': 1,
  'e2e/spend/bridge/src/router.ts fund(address,address,uint256)': 1,
  'e2e/spend/bridge/src/run.ts deposit(uint256,address,uint256)': 1,
  'e2e/spend/bridge/src/run.ts fund(address,address,uint256)': 1,
  'e2e/spend/bridge/src/targets-provenance.ts CLONE()': 1,
  'e2e/spend/bridge/src/targets-provenance.ts FACTORY()': 1,
  'e2e/spend/bridge/src/targets-provenance.ts PAYOUT_TARGET()': 1,
  'e2e/spend/bridge/src/targets-provenance.ts PROVIDER()': 1,
  'e2e/spend/bridge/src/targets-provenance.ts ROUTER_FACTORY()': 1,
  'e2e/spend/bridge/src/targets-provenance.ts SPENDER_ID()': 1,
  'e2e/spend/bridge/src/targets-provenance.ts isDeployed(address)': 1,
  'e2e/spend/bridge/src/targets-provenance.ts portal()': 1,
  'e2e/spend/bridge/src/targets-provenance.ts predict(bytes32,address)': 1,
}

/** An ABI item's identity: its selector or topic, with a readable label. */
function identify(item: Abi[number]): [string, string] | undefined {
  if (item.type === 'function') return [toFunctionSelector(item), toFunctionSignature(item)]
  if (item.type === 'event') return [toEventSelector(item), 'event ' + toEventSignature(item)]
  if (item.type === 'error') {
    const asFunction = {
      ...item,
      type: 'function',
      outputs: [],
      stateMutability: 'view',
    } as AbiFunction
    return [toFunctionSelector(asFunction), 'error ' + toFunctionSignature(asFunction)]
  }
  return undefined
}

test('TypeScript imports this repository ABIs rather than hand-writing them', () => {
  const generic = new Set<string>([
    ...[
      'owner()',
      'paused()',
      'treasury()',
      'transfer(address,uint256)',
      'approve(address,uint256)',
      'transferFrom(address,address,uint256)',
      'balanceOf(address)',
      'allowance(address,address)',
      'previewRedeem(uint256)',
      'previewWithdraw(uint256)',
      // An error several precompiles and Zone tokens also raise; it shares the function encoding.
      'Unauthorized()',
    ].map((signature) => toFunctionSelector('function ' + signature)),
    ...[
      'Transfer(address indexed,address indexed,uint256)',
      'Approval(address indexed,address indexed,uint256)',
    ].map((signature) => toEventSelector(parseAbi(['event ' + signature])[0] as AbiEvent)),
  ])
  const ours = new Map<string, string>()
  for (const [name, abi] of Object.entries(generated)) {
    if (!Array.isArray(abi) || /Script|bridgeSpenderFactory/.test(name)) continue
    for (const item of abi as Abi) {
      const id = identify(item)
      if (id && !generic.has(id[0])) ours.set(id[0], id[1])
    }
  }
  const named = new Set([...ours.values()].map((label) => label.replace(/\(.*$/, '')))
  // Copies per file, so a second copy of a grandfathered fragment still needs a baseline edit.
  const found: Record<string, number> = {}
  const add = (entry: string) => (found[entry] = (found[entry] ?? 0) + 1)
  type Node = { type?: string; [key: string]: unknown }
  /** A constant string, seen through `as const`, `satisfies` and plain template literals. */
  const text = (node: unknown): string | undefined => {
    const { type, value, expression, expressions, quasis } = (node ?? {}) as Node
    if (type === 'Literal') return typeof value === 'string' ? value : undefined
    if (type === 'TemplateLiteral' && (expressions as unknown[]).length === 0) {
      // A tagged template with an invalid escape has no cooked value.
      const { cooked } = (quasis as { value: { cooked: string | null } }[])[0]!.value
      return cooked ?? undefined
    }
    if (
      /^(TSAsExpression|TSSatisfiesExpression|TSNonNullExpression|ParenthesizedExpression)$/.test(
        type ?? '',
      )
    )
      return text(expression)
    return undefined
  }
  for (const file of tracked(
    '*.ts',
    ':!deployments/abis/generated.ts',
    ':!deployments/abis/external.ts',
    ':!*.test.ts',
  )) {
    // String fragments and object-form items come from the syntax tree, so comments never count.
    const strings: string[] = []
    const visit = (node: unknown): void => {
      if (Array.isArray(node)) return node.forEach(visit)
      if (!node || typeof node !== 'object') return
      const { type, properties } = node as Node
      const value = type === 'Literal' || type === 'TemplateLiteral' ? text(node) : undefined
      if (value !== undefined) strings.push(value)
      // Object-form items, as pasted from generated.ts: matched by kind and name.
      if (type === 'ObjectExpression') {
        const keys = new Map<string, string>()
        for (const property of properties as Node[]) {
          if (property.type !== 'Property') continue
          const { type: kind, name } = property.key as Node
          const key = property.computed
            ? text(property.key)
            : kind === 'Identifier'
              ? (name as string)
              : text(property.key)
          const value = text(property.value)
          if (key && value) keys.set(key, value)
        }
        const item = keys.get('type')
        const label = (item === 'function' ? '' : item + ' ') + keys.get('name')
        if (/^(function|event|error)$/.test(item ?? '') && named.has(label))
          add(file + ' ' + label + ' (object)')
      }
      for (const child of Object.values(node)) if (child && typeof child === 'object') visit(child)
    }
    visit(parseSync(file, read(file)).program)
    const fragments = strings
      .map((value) => value.replace(/\s+/g, ' ').trim())
      .filter((value) => /^(function|event|error|struct) \w+/.test(value))
    // Only the structs that parse, so one broken struct string hides no fragment.
    let structs: string[] = []
    for (let pending = fragments.filter((f) => f.startsWith('struct ')), grew = true; grew;) {
      grew = false
      for (const struct of pending) {
        try {
          parseAbi([...structs, struct, 'function probe()'])
        } catch {
          continue
        }
        structs = [...structs, struct]
        pending = pending.filter((other) => other !== struct)
        grew = true
      }
    }
    for (const fragment of fragments) {
      if (fragment.startsWith('struct ')) continue
      let item: Abi[number] | undefined
      try {
        item = (parseAbi([...structs, fragment]) as Abi).find(
          (entry) => entry.type !== 'constructor',
        )
      } catch {
        continue
      }
      const id = item && identify(item)
      if (!id) continue
      // A copy with our selector, or with our name and drifted parameters.
      const name = ours.get(id[0]) ?? (named.has(id[1].replace(/\(.*$/, '')) ? id[1] : undefined)
      if (name) add(file + ' ' + name)
    }
  }
  expect(found).toEqual(handWrittenBaseline)
})

test('the repository carries no implicit agent instructions', () => {
  const guidance = [
    'AGENTS.md',
    'AGENTS.override.md',
    'CLAUDE.md',
    'CLAUDE.local.md',
    'GEMINI.md',
    '.windsurfrules',
    '.windsurf/rules/**',
    '.github/agents/**',
    '.github/prompts/**',
    '.cursor/commands/**',
    '.claude/commands/**',
    'SKILL.md',
    '.cursorrules',
    '.cursor/rules/**',
    '.claude/rules/**',
    '.github/copilot-instructions.md',
    '*.instructions.md',
  ]
  expect(tracked(...guidance.map((path) => `:(glob)**/${path}`))).toEqual([])
})

/**
 * Accepted mutation survivors per contract. Accepting a survivor instead of killing it with a test
 * is a review decision, so growing a count means editing this table; lower it when survivors die.
 */
const acceptedSurvivors: Record<string, number> = {
  CardSpender: 1,
  ERC4626Engine: 2,
  EarnFeeMath: 7,
  EarnFees: 23,
  EarnRewardsFactory: 2,
  EarnVault: 19,
  PropAMMEngine: 2,
  RainProvider: 3,
  SingleZoneEarnRouter: 6,
  SpenderTempoSpend: 4,
  UpshiftEngine: 3,
  VedaEngine: 6,
  VedaForwardingSolver: 3,
  ZoneRouter: 4,
}

test('accepted mutation survivors change only with this table', () => {
  const { survivors } = JSON.parse(read('test/mutation-survivors.json')) as {
    survivors: { contract: string }[]
  }
  const counts: Record<string, number> = {}
  for (const { contract } of survivors) counts[contract] = (counts[contract] ?? 0) + 1
  expect(counts).toEqual(acceptedSurvivors)
})

test('the nightly mutation run covers every contract', () => {
  // The nightly run mutates only seeded contracts, so an unseeded one would go unreported.
  const { contracts } = JSON.parse(read('test/mutation-survivors.json')) as { contracts: string[] }
  expect([...contracts].sort()).toEqual(Object.keys(targets()).sort())
})
