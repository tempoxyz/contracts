import {
  bytesToHex,
  encodeAbiParameters,
  encodeFunctionData,
  erc20Abi,
  keccak256,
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
  '(bytes32 route, bytes32 ref, uint64 expiry, uint128 minNet, uint128 feeCap, uint128 payment, uint256 keyIndex, (bytes32 ephemeralPubkeyX, uint8 ephemeralPubkeyYParity, bytes ciphertext, bytes12 nonce, bytes16 tag) encrypted), bytes signature',
)
const digest = parseAbiParameters(
  'uint256 chainId, address endpoint, uint128 amount, (bytes32 route, bytes32 ref, uint64 expiry, uint128 minNet, uint128 feeCap, uint128 payment, uint256 keyIndex, (bytes32 ephemeralPubkeyX, uint8 ephemeralPubkeyYParity, bytes ciphertext, bytes12 nonce, bytes16 tag) encrypted)',
)

export const randomId = () => bytesToHex(crypto.getRandomValues(new Uint8Array(32)))

export type Recipient = Pick<
  Awaited<ReturnType<typeof Actions.zone.encryptedDeposit.prepareRecipient>>,
  'keyIndex' | 'encrypted'
>

/** The return path's signer: a local key here, a service that verified the holder and org in production. */
export type Checker = { sign: (parameters: { hash: Hex }) => Promise<Hex> }

/**
 * Callback data for an endpoint: the instruction and the checker's signature over it and the exact
 * withdrawal amount, as ZoneEndpoint.instructionDigest computes. Signed before the withdrawal.
 * payment is the exact card payment and zero for Earn; minNet must be positive.
 */
export async function encodeInstruction(
  terms: { route: Hex; ref: Hex; payment: bigint; minNet: bigint; feeCap: bigint },
  recipient: Recipient,
  signed: { checker: Checker; chainId: number; endpoint: Address; amount: bigint },
) {
  const instruction = {
    ...terms,
    expiry: BigInt(Math.floor(Date.now() / 1000) + 300),
    keyIndex: recipient.keyIndex,
    encrypted: recipient.encrypted,
  }
  const hash = keccak256(
    encodeAbiParameters(digest, [
      BigInt(signed.chainId),
      signed.endpoint,
      signed.amount,
      instruction,
    ]),
  )
  return encodeAbiParameters(callback, [instruction, await signed.checker.sign({ hash })])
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
