import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'

import {
  concatHex,
  encodeAbiParameters,
  getAddress,
  getContractAddress,
  isHex,
  keccak256,
  parseAbiParameters,
  stringToBytes,
  type Hex,
} from 'viem'

import { foundryVerificationEnvironment } from '../../chain/foundry.js'
import { trailingMetadata } from '../../core/releases.js'
import type { SpenderReleases } from './inspection.js'

const repository = fileURLToPath(new URL('../../../', import.meta.url))
const creationCodes = new Map<string, Hex>()
// DeterministicRelease's CREATE2 deployer and `RELEASE_SALT`, as the release scripts use them.
const create2Deployer = getAddress('0x4e59b44847b379578588920cA78FbF26c0B4956C')
const releaseSalt = keccak256(stringToBytes('tempoxyz/earn shared factory release'))

/**
 * A contract's creation code as its release builds it. Every profile compiles with the same
 * settings, so the Zone router's `deploy` build and the spend release script's default one agree.
 */
export function releaseCreationCode(contract: string) {
  const cached = creationCodes.get(contract)
  if (cached) return cached
  const bytecode = execFileSync('forge', ['inspect', contract, 'bytecode'], {
    cwd: repository,
    encoding: 'utf8',
    env: foundryVerificationEnvironment(process.env) as NodeJS.ProcessEnv,
  }).trim()
  if (!isHex(bytecode) || bytecode === '0x') {
    throw new Error(`Forge returned invalid creation bytecode for ${contract}`)
  }
  creationCodes.set(contract, bytecode)
  return bytecode
}

/**
 * `bytecode` ending in `metadata` in place of its own, when both are the same length. Metadata only
 * hashes the source text, so a released contract's own metadata turns this build into its exact build
 * when the two differ only in comments.
 */
function withMetadata(bytecode: Hex, metadata: Hex | undefined) {
  const own = trailingMetadata(bytecode)
  if (!own || !metadata || own.length !== metadata.length) return bytecode
  return concatHex([`0x${bytecode.slice(2, -(own.length - 2))}`, metadata])
}

/** A release contract's address: created through the CREATE2 deployer with the release salt. */
const releaseAddress = (initCode: Hex) =>
  getContractAddress({
    opcode: 'CREATE2',
    from: create2Deployer,
    salt: releaseSalt,
    bytecode: initCode,
  })

/** This build's release `ZoneRouterFactory`, which a factory read from the registry must be. */
export const routerFactoryRelease = {
  address: () =>
    releaseAddress(releaseCreationCode('src/zone/ZoneRouterFactory.sol:ZoneRouterFactory')),
}

/** The release addresses of this checkout's builds, which inspection compares each listed spender with. */
export const spenderReleases: SpenderReleases = {
  cardFactory: (routerFactory) =>
    releaseAddress(
      concatHex([
        releaseCreationCode('src/spend/CardFactory.sol:CardFactory'),
        encodeAbiParameters(parseAbiParameters('address'), [routerFactory]),
      ]),
    ),
  sendSpender: ({ routerFactory, convertVault, pool, customerId, metadata }) =>
    releaseAddress(
      concatHex([
        withMetadata(
          releaseCreationCode('src/zone/spenders/SendSpender.sol:SendSpender'),
          metadata,
        ),
        encodeAbiParameters(parseAbiParameters('address, address, address, bytes32'), [
          routerFactory,
          convertVault,
          pool,
          customerId,
        ]),
      ]),
    ),
}
