import {
  encodeAbiParameters,
  encodeFunctionData,
  isAddressEqual,
  parseAbiParameters,
  size,
  zeroAddress,
  zeroHash,
  type Address,
  type Hex,
  type PublicClient,
} from 'viem'
import { zonePortalAbi } from '../abis/external.js'
import { actionOutboxAbi } from '../abis/generated.js'

type Request = {
  receiver: Address
  input: Address
  amount: bigint
  gasLimit: bigint
}

type Terms = Request & {
  /** Current issuer approval for this receiver/Portal/org, zero for a public exit. */
  admission: Hex
  deadline: bigint
  maxReturnFee: bigint
  /** A fresh, public 32-byte correlation value. Never encode an identity. */
  ref: Hex
}

const words = parseAbiParameters(
  'bytes32 admission, uint64 deadline, uint128 maxReturnFee, bytes32 ref, uint128 first, uint128 second',
)

/** Encode a proposed Outbox request. Does not submit, grant a key or fall back to requestWithdrawal. */
export function prepareZoneAction(
  request: Request & { returnToken: Address; revealOrg: boolean; data: Hex },
) {
  const { receiver, input, amount, gasLimit, returnToken, revealOrg, data } = request
  if (isAddressEqual(input, zeroAddress) || isAddressEqual(receiver, zeroAddress) || amount <= 0n)
    throw new Error('Expected a receiver and positive token input')
  if (gasLimit <= 0n || gasLimit > 10_000_000n || size(data) > 1024)
    throw new Error('Action exceeds Outbox bounds')
  const calldata = encodeFunctionData({
    abi: actionOutboxAbi,
    functionName: 'requestAction',
    args: [input, receiver, amount, gasLimit, returnToken, revealOrg, data],
  })
  return { input, receiver, amount, gasLimit, returnToken, revealOrg, data, calldata }
}

function prepare(terms: Terms, returnToken: Address, first: bigint, second: bigint) {
  const { admission, deadline, maxReturnFee, ref } = terms
  if (deadline <= 0n || ref === zeroHash || first <= 0n || second <= 0n)
    throw new Error('Expected a deadline, reference and positive action bounds')
  const data = encodeAbiParameters(words, [admission, deadline, maxReturnFee, ref, first, second])
  return {
    ...prepareZoneAction({ ...terms, returnToken, revealOrg: admission !== zeroHash, data }),
    ref,
  }
}

/** Supply a deposit approval only on entry. The exit need not disclose an org. */
export function prepareEarnAction(
  terms: Terms & {
    direction: 'deposit' | 'redeem'
    output: Address
    minVaultAssets: bigint
    minNet: bigint
  },
) {
  if ((terms.direction === 'deposit') !== (terms.admission !== zeroHash))
    throw new Error('Only Earn deposits require admission')
  if (isAddressEqual(terms.output, zeroAddress) || isAddressEqual(terms.input, terms.output))
    throw new Error('Expected a distinct Earn output asset')
  return prepare(terms, terms.output, terms.minVaultAssets, terms.minNet)
}

/** Quote the current return fee as a hard cap. Does not establish protocol or gateway readiness. */
export async function readZoneActionLimits(
  client: Pick<PublicClient, 'readContract' | 'getBlockNumber'>,
  portal: Address,
) {
  const blockNumber = await client.getBlockNumber()
  const config = { address: portal, abi: zonePortalAbi, blockNumber }
  const [accessEnforced, maxReturnFee, bouncebackFee] = await Promise.all([
    client.readContract({ ...config, functionName: 'isAccessEnforced' }),
    client.readContract({ ...config, functionName: 'calculateDepositFee' }),
    client.readContract({ ...config, functionName: 'calculateBouncebackFee' }),
  ])
  return { accessEnforced, maxReturnFee, bouncebackFee }
}

/** Only exact stable payments on open Portals may omit change. Reserve change at maximum cost. */
export function prepareBridgeAction(
  terms: Terms & {
    accessEnforced: boolean
    bouncebackFee: bigint
    payment: bigint
  } & ({ funding: 'stable' } | { funding: 'shares'; maxInput: bigint }),
) {
  const { admission, payment, amount, input, accessEnforced, bouncebackFee } = terms
  const maxInput = terms.funding === 'stable' ? payment : terms.maxInput
  const exact = terms.funding === 'stable' && amount === payment
  if (admission === zeroHash || maxInput > amount || bouncebackFee < 0n)
    throw new Error('Invalid program admission or payment bound')
  if (exact && accessEnforced !== false) throw new Error('This Portal requires change')
  const reserve = terms.maxReturnFee + (bouncebackFee > 0n ? bouncebackFee : 1n)
  if (!exact && amount - maxInput < reserve) throw new Error('Reserve change for both Portal fees')
  return prepare(terms, exact ? zeroAddress : input, payment, maxInput)
}
