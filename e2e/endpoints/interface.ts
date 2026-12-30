import {
  bytesToHex,
  encodeAbiParameters,
  encodeFunctionData,
  erc20Abi,
  parseAbi,
  parseAbiParameters,
  zeroHash,
  type Address,
  type Hex,
} from 'viem'
import { Abis, Addresses, type Actions } from 'viem/tempo'

// The viem version in the workspace only has the pre-disclosure withdrawal overload.
export const orgWithdrawal =
  'requestWithdrawal(address,address,uint128,bytes32,uint64,address,bytes,bytes,bool)'
const outbox = parseAbi([`function ${orgWithdrawal}`])
const callback = parseAbiParameters(
  '(bytes32 route, bytes32 ref, uint64 expiry, uint128 minNet, uint128 feeCap, uint128 payment, uint256 keyIndex, (bytes32 ephemeralPubkeyX, uint8 ephemeralPubkeyYParity, bytes ciphertext, bytes12 nonce, bytes16 tag) encrypted)',
)

const earnTermsAbi = parseAbiParameters('(address vault, address pool)')
const cardTermsAbi = parseAbiParameters(
  '(bytes32 program, address destination, address vault, address pool)',
)

/** EarnEndpoint's register terms. A zero pool means the cash side is already the vault asset. */
export const earnTerms = (terms: { vault: Address; pool: Address }) =>
  encodeAbiParameters(earnTermsAbi, [terms])

/** BridgeCardEndpoint's register terms. No vault pays with the input; a vault and a pool convert at par. */
export const cardTerms = (terms: {
  program: Hex
  destination: Address
  vault: Address
  pool: Address
}) => encodeAbiParameters(cardTermsAbi, [terms])

export const randomId = () => bytesToHex(crypto.getRandomValues(new Uint8Array(32)))

const portal = parseAbi(['function bouncebackGas() view returns (uint64)'])

/**
 * What a private return must leave after its deposit fee: the Portal's cost of sending it back to L1.
 * The Portal prices that at the delivery block's base fee, which a plain eth_call sees as zero, so
 * quote it from the latest block, with room for the base fee to rise tenfold before delivery.
 */
export async function bounceReserve(
  client: {
    readContract(args: never): Promise<unknown>
    getBlock(): Promise<{ baseFeePerGas: bigint | null }>
  },
  address: Address,
) {
  const [gas, block] = await Promise.all([
    client.readContract({ address, abi: portal, functionName: 'bouncebackGas' } as never),
    client.getBlock(),
  ])
  const scale = 1_000_000_000_000n
  return ((gas as bigint) * (block.baseFeePerGas ?? 0n) * 10n + scale - 1n) / scale
}

export type Recipient = Pick<
  Awaited<ReturnType<typeof Actions.zone.encryptedDeposit.prepareRecipient>>,
  'keyIndex' | 'encrypted'
>

/**
 * Callback data for an endpoint: the instruction alone. The withdrawal fixes the input amount.
 * payment is the exact card payment and zero for Earn; minNet must be positive. The endpoint does
 * not authenticate the encrypted recipient, so encrypt for the holder's own account. expiry is the
 * last L1 timestamp at which the callback may run, five minutes from now unless given.
 */
export function encodeInstruction(
  terms: {
    route: Hex
    ref: Hex
    payment: bigint
    minNet: bigint
    feeCap: bigint
    expiry?: bigint | undefined
  },
  recipient: Recipient,
) {
  const instruction = {
    ...terms,
    expiry: terms.expiry ?? BigInt(Math.floor(Date.now() / 1000) + 300),
    keyIndex: recipient.keyIndex,
    encrypted: recipient.encrypted,
  }
  return encodeAbiParameters(callback, [instruction])
}

export function withdrawalCalls(
  input: {
    token: Address
    to: Address
    amount: bigint
    callbackGas: bigint
    fallbackRecipient: Address
    data: Hex
  },
  fee: bigint,
  reveal: boolean | 'legacy' = true,
) {
  const { token, to, amount, callbackGas, fallbackRecipient, data } = input
  const args = [token, to, amount, zeroHash, callbackGas, fallbackRecipient, data, '0x'] as const
  return [
    {
      to: token,
      data: encodeFunctionData({
        abi: erc20Abi,
        functionName: 'approve',
        args: [Addresses.zoneOutbox, amount + fee],
      }),
    },
    {
      to: Addresses.zoneOutbox,
      data:
        reveal === 'legacy'
          ? encodeFunctionData({ abi: Abis.zoneOutbox, functionName: 'requestWithdrawal', args })
          : encodeFunctionData({
              abi: outbox,
              functionName: 'requestWithdrawal',
              args: [...args, reveal],
            }),
    },
  ] as const
}
