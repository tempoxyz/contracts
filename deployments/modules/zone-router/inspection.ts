import {
  AbiDecodingDataSizeTooSmallError,
  AbiDecodingZeroDataError,
  BaseError,
  ContractFunctionRevertedError,
  ContractFunctionZeroDataError,
  getAddress,
  isAddress,
  parseAbi,
  zeroAddress,
  type Address,
  type Hex,
  type PublicClient,
} from 'viem'
import { Abis, Addresses } from 'viem/tempo'

import { zoneRouterAbi, zoneRouterFactoryAbi } from '../../abis/index.js'
import { InspectionMismatchError, equalAddress } from '../../chain/inspect.js'
import { isBytes32 } from '../../core/parse.js'
import { trailingMetadata } from '../../core/releases.js'
import { inspectRouterBinding } from '../earn/zone-router/inspection.js'
import type { ZoneRouterMode } from './profile.js'

/** A `ZoneRouter` the profile expects: its factory, its exact mode, and the stack it converts into. */
export type ExpectedZoneRouter = {
  router: Address
  factory: Address
  portal: Address
  mode: ZoneRouterMode
  /** The profile's EarnShare and vault asset, which an Earn mode binds; ignored otherwise. */
  earnShare: Address
  vaultAsset: Address
}

/**
 * Checks that `factory` deployed `router` for exactly `mode` (`isRouter` and `predict`) and that every
 * immutable the router reports matches the mode: Zone, ops, spenders in order, and the Earn binding
 * with its pool orientation, or no binding at all. Mismatches throw `InspectionMismatchError`.
 */
export async function inspectZoneRouterBinding(
  client: Pick<PublicClient, 'readContract'>,
  expected: ExpectedZoneRouter,
) {
  const { router, factory, mode } = expected
  const [deployed, predicted, enabledOps, spenders, portal] = await Promise.all([
    client.readContract({
      address: factory,
      abi: zoneRouterFactoryAbi,
      functionName: 'isRouter',
      args: [router],
    }),
    client.readContract({
      address: factory,
      abi: zoneRouterFactoryAbi,
      functionName: 'predict',
      args: [mode],
    }),
    client.readContract({ address: router, abi: zoneRouterAbi, functionName: 'enabledOps' }),
    readZoneRouterSpenders(client, router),
    client.readContract({ address: router, abi: zoneRouterAbi, functionName: 'portal' }),
  ])
  if (!deployed) {
    throw new InspectionMismatchError(
      `ZoneRouterFactory ${factory} did not deploy router ${router}`,
    )
  }
  equalAddress(predicted, router, 'router for the profile mode')
  equalAddress(portal, expected.portal, 'router Portal')
  if (enabledOps !== mode.enabledOps) {
    throw new InspectionMismatchError(`Router ops are ${enabledOps}, expected ${mode.enabledOps}`)
  }
  if (
    spenders.length !== mode.spenders.length ||
    spenders.some((spender, index) => getAddress(spender) !== getAddress(mode.spenders[index]!))
  ) {
    throw new InspectionMismatchError(
      `Router spenders are [${spenders.join(', ')}], expected [${mode.spenders.join(', ')}]`,
    )
  }
  // Zone, vault, private asset, and route; a mode without Earn ops binds zero for each.
  const earns = getAddress(mode.earnVault) !== zeroAddress
  await inspectRouterBinding(client, {
    router,
    zoneId: mode.zoneId,
    earnVault: mode.earnVault,
    earnShare: earns ? expected.earnShare : zeroAddress,
    vaultAsset: earns ? expected.vaultAsset : zeroAddress,
    privateAsset: mode.privateAsset,
    route: { pool: mode.pool, customerId: mode.customerId },
  })
}

/** Reads the current router ABI, refusing legacy getters rather than silently accepting an empty list. */
export async function readZoneRouterSpenders(
  client: Pick<PublicClient, 'readContract'>,
  router: Address,
) {
  return client
    .readContract({ address: router, abi: zoneRouterAbi, functionName: 'spenders' })
    .catch((cause: unknown) => {
      missingGetter(cause)
      // A compatibility failure must stop reconciliation, not request redeployment through the same factory.
      throw new Error(
        `ZoneRouter ${router} does not expose a readable spenders() list; this tooling cannot inspect or resume it. ` +
          'A legacy settlers()-only router requires its original tooling or an explicitly reviewed migration to a compatible factory and router. ' +
          'Keep the recorded addresses and source evidence unchanged; source re-verification cannot upgrade an immutable router.',
        { cause },
      )
    })
}

/**
 * The release addresses a spender's provenance is checked against: the release `CardFactory` for programs
 * bound to a `ZoneRouterFactory`, and the release `SendSpender` with given constructor arguments, built
 * with the deployed spender's compiler `metadata` so a comment-only source change keeps its address.
 */
export type SpenderReleases = {
  cardFactory(routerFactory: Address): Address
  sendSpender(args: {
    routerFactory: Address
    convertVault: Address
    pool: Address
    customerId: Hex
    metadata: Hex | undefined
  }): Address
}

const spenderAbi = parseAbi([
  'function ROUTER_FACTORY() view returns (address)',
  'function PROVIDER() view returns (address)',
  'function convertVault() view returns (address)',
  'function pool() view returns (address)',
  'function customerId() view returns (bytes32)',
])
const cardFactoryAbi = parseAbi(['function isDeployed(address program) view returns (bool)'])

/** The `ZoneRouterFactory` whose routers `spender` takes `spendFrom` from, or undefined when it reports none. */
export async function spenderRouterFactory(
  client: Pick<PublicClient, 'readContract'>,
  spender: Address,
) {
  const value: unknown = await client
    .readContract({ address: spender, abi: spenderAbi, functionName: 'ROUTER_FACTORY' })
    .catch(missingGetter)
  return typeof value === 'string' && isAddress(value) ? getAddress(value) : undefined
}

/**
 * Why each spender a router lists may be unsafe to rely on, empty when none: every spender must take
 * `spendFrom` only from routers of the router's own factory (`ROUTER_FACTORY`), and be a `CardSpender`
 * the release `CardFactory` for that factory deployed or the release `SendSpender` for its settings.
 */
export async function spenderProvenanceBlockers(
  client: Pick<PublicClient, 'getCode' | 'readContract'>,
  expected: { factory: Address; spenders: readonly Address[] },
  releases: SpenderReleases,
) {
  // A contract without one of these getters reads as undefined rather than failing inspection.
  const read = (
    address: Address,
    functionName: (typeof spenderAbi)[number]['name'],
  ): Promise<unknown> =>
    client.readContract({ address, abi: spenderAbi, functionName }).catch(missingGetter)
  const readAddress = async (
    address: Address,
    functionName: (typeof spenderAbi)[number]['name'],
  ) => {
    const value = await read(address, functionName)
    return typeof value === 'string' && isAddress(value) ? getAddress(value) : undefined
  }
  const factory = getAddress(expected.factory)
  const blockers = await Promise.all(
    expected.spenders.map(async (spender): Promise<string | undefined> => {
      const routerFactory = await spenderRouterFactory(client, spender)
      if (!routerFactory) {
        return `Spender ${spender} reports no ROUTER_FACTORY, so it may take spendFrom from any caller`
      }
      if (routerFactory !== factory) {
        return `Spender ${spender} takes spendFrom only from routers of ZoneRouterFactory ${routerFactory}, not the router's ${factory}`
      }
      if (await readAddress(spender, 'PROVIDER')) {
        const cardFactory = releaseAddress(() => releases.cardFactory(factory))
        if (typeof cardFactory !== 'string')
          return `Spender ${spender} provenance is unknown: ${cardFactory.error}`
        const deployed = await client
          .readContract({
            address: cardFactory,
            abi: cardFactoryAbi,
            functionName: 'isDeployed',
            args: [spender],
          })
          .catch((error: unknown) => {
            missingGetter(error)
            return false
          })
        return deployed
          ? undefined
          : `Spender ${spender} is not a CardSpender the release CardFactory ${cardFactory} deployed`
      }
      const send = await releaseSendSpender(client, { factory, spender }, releases)
      return 'blocker' in send ? send.blocker : undefined
    }),
  )
  return blockers.filter((blocker) => blocker !== undefined)
}

/**
 * `spender`'s settings when it is the release `SendSpender` for them, bound to the router's `factory`:
 * its address is the one this checkout's build would have with those constructor arguments and its own
 * compiler metadata, so its code is that build apart from comments. Otherwise why it is not, in the
 * words of `spenderProvenanceBlockers`.
 */
export async function releaseSendSpender(
  client: Pick<PublicClient, 'getCode' | 'readContract'>,
  expected: { factory: Address; spender: Address },
  releases: SpenderReleases,
): Promise<{ convertVault: Address; pool: Address; customerId: Hex } | { blocker: string }> {
  const spender = getAddress(expected.spender)
  const factory = getAddress(expected.factory)
  const read = (functionName: (typeof spenderAbi)[number]['name']): Promise<unknown> =>
    client.readContract({ address: spender, abi: spenderAbi, functionName }).catch(missingGetter)
  const readAddress = async (functionName: (typeof spenderAbi)[number]['name']) => {
    const value = await read(functionName)
    return typeof value === 'string' && isAddress(value) ? getAddress(value) : undefined
  }
  const [routerFactory, convertVault, pool, customerId] = await Promise.all([
    readAddress('ROUTER_FACTORY'),
    readAddress('convertVault'),
    readAddress('pool'),
    read('customerId'),
  ])
  if (!routerFactory) {
    return {
      blocker: `Spender ${spender} reports no ROUTER_FACTORY, so it may take spendFrom from any caller`,
    }
  }
  if (routerFactory !== factory) {
    return {
      blocker: `Spender ${spender} takes spendFrom only from routers of ZoneRouterFactory ${routerFactory}, not the router's ${factory}`,
    }
  }
  if (!convertVault || !pool || !isBytes32(customerId)) {
    return { blocker: `Spender ${spender} is neither a CardSpender nor a SendSpender` }
  }
  const code = await client.getCode({ address: spender })
  const metadata = code ? trailingMetadata(code) : undefined
  const release = releaseAddress(() =>
    releases.sendSpender({ routerFactory: factory, convertVault, pool, customerId, metadata }),
  )
  if (typeof release !== 'string')
    return { blocker: `Spender ${spender} provenance is unknown: ${release.error}` }
  return getAddress(release) === spender
    ? { convertVault, pool, customerId }
    : {
        blocker: `Spender ${spender} is not the release SendSpender for its settings, which is at ${release}`,
      }
}

/** Whether `spender` reports a card `PROVIDER`, as every `CardSpender` does and no `SendSpender` does. */
export async function isCardProgram(client: Pick<PublicClient, 'readContract'>, spender: Address) {
  const value: unknown = await client
    .readContract({ address: spender, abi: spenderAbi, functionName: 'PROVIDER' })
    .catch(missingGetter)
  return typeof value === 'string' && isAddress(value)
}

/**
 * The spenders a protected EarnShare's TIP-403 policy does not authorize. A spend of EarnShare moves it
 * from the router to the spender and on, so each spender of a router whose Portal enables EarnShare
 * must be a member, or those spends bounce.
 */
export async function nonMemberSpenders(
  client: Pick<PublicClient, 'readContract'>,
  options: { policyId: bigint; spenders: readonly Address[] },
) {
  const authorized = await Promise.all(
    options.spenders.map((spender) =>
      client.readContract({
        address: Addresses.tip403Registry,
        abi: Abis.tip403Registry,
        functionName: 'isAuthorized',
        args: [options.policyId, spender],
      }),
    ),
  )
  return options.spenders.filter((_, index) => !authorized[index])
}

/** Missing getters are contract evidence; transport errors must not become authentication claims. */
/** Undefined when a getter reverts or returns no data (the contract lacks it); rethrows anything else. */
export function missingGetter(error: unknown): undefined {
  if (
    error instanceof BaseError &&
    error.walk(
      (cause) =>
        cause instanceof ContractFunctionRevertedError ||
        cause instanceof ContractFunctionZeroDataError ||
        cause instanceof AbiDecodingZeroDataError ||
        cause instanceof AbiDecodingDataSizeTooSmallError,
    ) !== null
  )
    return undefined
  throw error
}

function releaseAddress(read: () => Address): Address | { error: string } {
  try {
    return read()
  } catch (error) {
    return { error: error instanceof Error ? error.message : String(error) }
  }
}
