import {
  decodeAbiParameters,
  decodeFunctionData,
  encodeAbiParameters,
  encodeEventTopics,
  toHex,
  type Log,
  parseAbiParameters,
  size,
  zeroAddress,
  zeroHash,
  type Hex,
} from 'viem'
import { describe, test, expect } from 'vitest'
import { zonePortalAbi } from '../abis/external.js'
import { withdrawalDeliveryLogs } from './zone.js'
import { actionOutboxAbi, zoneActionAbi } from '../abis/generated.js'
import { prepareBridgeAction, prepareEarnAction, prepareZoneAction } from './actions.js'

const address = (n: number) => `0x${String(n).padStart(40, '0')}` as const
const terms = {
  admission: `0x${'11'.repeat(32)}` as Hex,
  ref: `0x${'22'.repeat(32)}` as Hex,
  amount: 1_200_000n,
  gasLimit: 3_000_000n,
  maxReturnFee: 10_000n,
  deadline: 2_000_000_000n,
  input: address(1),
  receiver: address(2),
}
const deposit = {
  ...terms,
  direction: 'deposit',
  output: address(3),
  minVaultAssets: 1_100_000n,
  minNet: 900_000n,
} as const
const payment = {
  ...terms,
  funding: 'stable',
  payment: 1_000_000n,
  accessEnforced: false,
  bouncebackFee: 1_000n,
} as const

describe('proposed action encodings', () => {
  test('binds the complete request in a new selector, with exactly six callback words', () => {
    const { data, calldata } = prepareEarnAction(deposit)
    expect(calldata.slice(0, 10)).toBe('0xf92acff1')
    const decoded = decodeFunctionData({ abi: actionOutboxAbi, data: calldata })
    expect(decoded.args).toEqual([
      terms.input,
      terms.receiver,
      terms.amount,
      terms.gasLimit,
      deposit.output,
      true,
      data,
    ])
    expect(size(data)).toBe(192)
    expect(
      decodeAbiParameters(
        parseAbiParameters('bytes32, uint64, uint128, bytes32, uint128, uint128'),
        data,
      ),
    ).toEqual([
      terms.admission,
      terms.deadline,
      terms.maxReturnFee,
      terms.ref,
      deposit.minVaultAssets,
      deposit.minNet,
    ])
  })
  test('never requires issuer admission or disclosure for a redemption', () => {
    const exit = { ...deposit, direction: 'redeem' } as const
    expect(prepareEarnAction({ ...exit, admission: zeroHash }).revealOrg).toBe(false)
    expect(() => prepareEarnAction(exit)).toThrow()
    expect(() => prepareEarnAction({ ...deposit, admission: zeroHash })).toThrow()
    expect(() => prepareEarnAction({ ...deposit, output: terms.input })).toThrow()
    expect(() => prepareEarnAction({ ...deposit, minNet: 0n })).toThrow()
  })
  test('declares no output only on exact stable settlement', () => {
    expect(prepareBridgeAction(payment).returnToken).toBe(terms.input)
    expect(prepareBridgeAction({ ...payment, amount: payment.payment }).returnToken).toBe(
      zeroAddress,
    )
    expect(
      prepareBridgeAction({ ...payment, funding: 'shares', maxInput: 1_050_000n }).returnToken,
    ).toBe(terms.input)
    expect(() => prepareBridgeAction({ ...payment, admission: zeroHash })).toThrow()
    expect(() =>
      prepareBridgeAction({ ...payment, amount: payment.payment, accessEnforced: true }),
    ).toThrow()
    const minimum = payment.payment + terms.maxReturnFee + payment.bouncebackFee
    expect(() => prepareBridgeAction({ ...payment, amount: minimum - 1n })).toThrow()
    expect(
      prepareBridgeAction({ ...payment, amount: minimum, accessEnforced: true }).returnToken,
    ).toBe(terms.input)
    expect(() =>
      prepareBridgeAction({
        ...payment,
        bouncebackFee: 0n,
        amount: payment.payment + terms.maxReturnFee,
      }),
    ).toThrow()
    expect(() => prepareBridgeAction({ ...payment, payment: terms.amount + 1n })).toThrow()
    expect(() =>
      prepareBridgeAction({
        ...payment,
        funding: 'shares',
        maxInput: terms.amount - terms.maxReturnFee,
      }),
    ).toThrow()
  })
  test('rejects data, gas and integer overflow without truncation', () => {
    const request = {
      ...terms,
      returnToken: terms.input,
      revealOrg: false,
      data: `0x${'01'.repeat(1024)}` as Hex,
    }
    expect(prepareZoneAction(request).data).toBe(request.data)
    expect(() => prepareZoneAction({ ...request, data: `${request.data}ff` })).toThrow()
    expect(() => prepareZoneAction({ ...request, gasLimit: 10_000_001n })).toThrow()
    expect(() => prepareZoneAction({ ...request, amount: 1n << 128n })).toThrow()
    expect(() => prepareBridgeAction({ ...payment, deadline: 1n << 64n })).toThrow()
  })
})

describe('batched action tracking', () => {
  const portal = address(4)
  const tx = `0x${'ab'.repeat(32)}` as const
  const block = `0x${'cd'.repeat(32)}` as const
  const common = {
    blockHash: block,
    transactionHash: tx,
    transactionIndex: 0,
    blockNumber: 5n,
    removed: false,
  }
  function settlement(logIndex: number, hash: Hex): Log {
    return {
      ...common,
      address: terms.receiver,
      logIndex,
      topics: encodeEventTopics({
        abi: zoneActionAbi,
        eventName: 'ActionSettled',
        args: { portal, input: terms.input, ref: terms.ref },
      }) as Log['topics'],
      data: encodeAbiParameters(
        parseAbiParameters('uint128, uint128, address, uint128, uint128, bytes32'),
        [
          terms.amount,
          payment.payment,
          terms.input,
          terms.amount - payment.payment,
          terms.maxReturnFee,
          hash,
        ],
      ),
    }
  }
  function processed(logIndex: number, success: boolean): Log {
    return {
      ...common,
      address: portal,
      logIndex,
      topics: encodeEventTopics({
        abi: zonePortalAbi,
        eventName: 'WithdrawalProcessed',
        args: { to: terms.receiver, senderTag: toHex(logIndex, { size: 32 }) },
      }) as Log['topics'],
      data: encodeAbiParameters(parseAbiParameters('address, uint128, bool'), [
        terms.input,
        terms.amount,
        success,
      ]),
    }
  }
  test('isolates repeat references and a bounce in a single Portal receipt', () => {
    const first = settlement(12, block)
    const second = settlement(16, tx)
    const a = processed(14, true),
      b = processed(15, false),
      c = processed(17, true)
    const imitation = { ...a, address: address(5), logIndex: 13 }
    const receipt = [first, imitation, a, b, second, c]
    expect(withdrawalDeliveryLogs(receipt, a)).toEqual([first, imitation])
    expect(withdrawalDeliveryLogs(receipt, b)).toEqual([])
    expect(withdrawalDeliveryLogs(receipt, c)).toEqual([second])
    expect(() => withdrawalDeliveryLogs(receipt, { ...a, transactionHash: block })).toThrow()
    expect(() => withdrawalDeliveryLogs(receipt, { ...a, blockHash: tx })).toThrow()
    expect(() => withdrawalDeliveryLogs(receipt, { ...a, logIndex: null })).toThrow()
    expect(() => withdrawalDeliveryLogs(receipt, { ...a, logIndex: 13 })).toThrow()
    expect(() => withdrawalDeliveryLogs([first, a, c], c)).toThrow()
    expect(() => withdrawalDeliveryLogs([...receipt].reverse(), b)).toThrow()
  })
})
