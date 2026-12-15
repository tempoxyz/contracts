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
const order = parseAbiParameters(
  '(bytes32 id, bytes32 ref, uint64 expiry, uint128 minNet, uint128 feeCap, uint128 quote, uint256 keyIndex, (bytes32 ephemeralPubkeyX, uint8 ephemeralPubkeyYParity, bytes ciphertext, bytes12 nonce, bytes16 tag) encrypted)',
)

export const randomId = () => bytesToHex(crypto.getRandomValues(new Uint8Array(32)))

export type Recipient = Pick<
  Awaited<ReturnType<typeof Actions.zone.encryptedDeposit.prepareRecipient>>,
  'keyIndex' | 'encrypted'
>

export function encodeOrder(
  terms: { id: Hex; ref: Hex; quote: bigint; minNet: bigint; feeCap: bigint },
  recipient: Recipient,
) {
  return encodeAbiParameters(order, [
    {
      ...terms,
      expiry: BigInt(Math.floor(Date.now() / 1000) + 300),
      keyIndex: recipient.keyIndex,
      encrypted: recipient.encrypted,
    },
  ])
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
