import {
  encodeAbiParameters,
  parseAbiParameters,
  parseEventLogs,
  isAddressEqual,
  zeroAddress,
  zeroHash,
  type Address,
  type Hex,
} from 'viem'
import { bridgeSpenderFactoryAbi, earnVaultAbi } from '@tempoxyz/contracts/abis'
import {
  prepareBridgeAction,
  prepareEarnAction,
  readZoneActionLimits,
} from '@tempoxyz/contracts/tempo/zone'
import { e2eEngines } from '../../engines/index.js'
import type { E2eCase } from '../../harness/case.js'
import { requireE2eZone, type E2eZoneContext } from '../../harness/context.js'
import { tokenBalance, tokenSupply } from '../../harness/support/funding.js'
import { assert } from '../../harness/support/utils.js'
import { minimumOutput, previewEarnDeposit } from '../../harness/support/slippage.js'
import { fundPrivateInput, zoneDeposit, zoneRedeem } from '../zone/actions.js'
import { deliver } from './delivery.js'
import { randomId, withFixtures } from './fixture.js'

const local = {
  environments: ['local'],
  default: false,
  launch: false,
  weight: 10,
  requiredCapabilities: ['privateRouting'],
} as const
const amount = 4_000_000n
const gasLimit = 8_000_000n
const payment = 500_000n

async function terms(context: E2eZoneContext) {
  const { timestamp } = await context.l1Public.getBlock()
  return { deadline: timestamp + 600n, ref: randomId(), gasLimit, maxReturnFee: 10_000n }
}

export const cases: readonly E2eCase[] = [
  {
    ...local,
    id: 'actions-exact-supply',
    description:
      'Fund a public ERC-4626 position through an independent, one-way callback on the pinned Portal.',
    async run(context) {
      requireE2eZone(context)
      await withFixtures(context, async ({ deploy }) => {
        const input = context.assets.alternate
        const market = await deploy('Simple4626Vault', input, 'Local market', 'LOC', 6)
        const receiver = await deploy('ExactSupply', market)
        const beneficiary = context.operator.address
        const { deadline } = await terms(context)
        const data = encodeAbiParameters(parseAbiParameters('address, uint128, uint64'), [
          beneficiary,
          amount,
          deadline,
        ])
        const leg = { receiver, input, amount, data, gasLimit }
        await fundPrivateInput(context, amount)
        await deliver(context, { ...leg, gasLimit: 0n, data: '0x' }, { kind: 'bounce' })
        await deliver(context, leg, { kind: 'exact' })
        assert(
          (await tokenBalance(context, market, beneficiary)) === amount,
          'Market did not issue exact public shares',
        )
        assert(
          (await tokenBalance(context, input, market)) === amount,
          'Market did not receive the input',
        )
      })
    },
  },
  {
    ...local,
    id: 'actions-earn',
    description:
      'Reject unsupported delivery; exercise converted entry, revoked admission and independent exit with local returns.',
    async run(context) {
      requireE2eZone(context)
      await withFixtures(context, async ({ deploy, allowPool, allowShare, admit, stage }) => {
        const { earnVault, earnShare } = context.contracts
        const privateAsset = context.assets.alternate
        const conversion = context.funding?.conversionPool
        assert(!!conversion, 'Local conversion pool required')
        const route = {
          vault: earnVault,
          privateAsset,
          pool: conversion.pool,
          customerId: conversion.customerId,
        }
        const gate = await deploy('ZoneAdmission', context.operator.address)
        const native = await deploy('EarnAction', route, 0, earnVault, gate)
        const deposit = await deploy('LocalEarnAction', route, 0, earnVault, gate)
        const payout = e2eEngines[context.engineKind].redeemPayer(context)
        assert(!!payout, 'Missing immediate redemption payer')
        const redeem = await deploy('LocalEarnAction', route, 1, payout, zeroAddress)
        for (const target of [native, deposit, redeem]) {
          await allowPool(target)
          await allowShare(target)
        }
        const nativeGrant = await admit(gate, native)
        const approval = await admit(gate, deposit)
        await fundPrivateInput(context, amount * 2n)
        const entry = async (receiver: Address, admission: Hex) => {
          const common = await terms(context)
          return prepareEarnAction({
            ...common,
            receiver,
            direction: 'deposit',
            input: privateAsset,
            output: earnShare,
            amount,
            admission,
            minVaultAssets: amount,
            minNet: minimumOutput(await previewEarnDeposit(context, amount)) - common.maxReturnFee,
          })
        }
        const supply = await tokenSupply(context, earnShare)
        await deliver(context, await entry(native, nativeGrant.id), { kind: 'bounce' })
        assert(
          (await tokenSupply(context, earnShare)) === supply,
          'Unsupported request minted shares',
        )
        await stage(deposit)
        const buy = await entry(deposit, approval.id)
        const { credit: received } = await deliver(context, buy, {
          kind: 'return',
          token: earnShare,
          ref: buy.ref,
        })
        await approval.revoke()
        await stage(deposit)
        await deliver(context, await entry(deposit, approval.id), { kind: 'bounce' })
        await stage(redeem)
        const common = await terms(context)
        const minimum = minimumOutput(
          await e2eEngines[context.engineKind].quoteRedeem(context, received),
        )
        const sell = prepareEarnAction({
          ...common,
          direction: 'redeem',
          receiver: redeem,
          amount: received,
          admission: zeroHash,
          input: earnShare,
          output: privateAsset,
          minVaultAssets: minimum,
          minNet: minimum - common.maxReturnFee,
        })
        await deliver(context, sell, { kind: 'return', token: privateAsset, ref: common.ref })
      })
    },
  },
  ...(['stable', 'shares'] as const).map((funding): E2eCase => ({
    ...local,
    id: 'actions-bridge-' + funding,
    requiredCapabilities:
      funding === 'shares' ? ['privateRouting', 'exactWithdraw'] : ['privateRouting'],
    description:
      'Pay the program clone from ' +
      funding +
      ' and verify exact settlement and private change with local returns.',
    async run(context) {
      requireE2eZone(context)
      await withFixtures(context, async ({ deploy, allowShare, admit, stage, contracts }) => {
        const shares = funding === 'shares'
        const { earnShare, earnVault } = context.contracts
        const input = shares ? earnShare : context.assets.alternate
        const paid = shares ? context.assets.base : input
        const vault = shares ? earnVault : zeroAddress
        const destination = context.operator.address
        const id = randomId()
        const program = await deploy('LocalProgram', id, destination, vault)
        const factory = (await context.l1Public.readContract({
          address: program,
          abi: contracts.LocalProgram.abi,
          functionName: 'factory',
        })) as Address
        const clone = await context.l1Public.readContract({
          address: factory,
          abi: bridgeSpenderFactoryAbi,
          functionName: 'getSpenderAddress',
          args: [id],
        })
        const gate = await deploy('ZoneAdmission', context.operator.address)
        const receiver = await deploy(
          'LocalBridgeAction',
          { factory, id, destination },
          input,
          vault,
          gate,
        )
        const approval = await admit(gate, receiver)
        if (shares) {
          await allowShare(receiver)
          await allowShare(clone)
        } else await fundPrivateInput(context, amount)
        const gross = shares ? (await zoneDeposit(context, { amount })).earnShares : amount
        const maxInput = shares
          ? (await context.l1Public.readContract({
              address: earnVault,
              abi: earnVaultAbi,
              functionName: 'previewWithdraw',
              args: [payment],
            })) + 10n
          : payment
        const request = async (debit = gross) =>
          prepareBridgeAction({
            ...(await terms(context)),
            ...(await readZoneActionLimits(
              context.l1Public,
              context.deployment.network.zone.portal,
            )),
            receiver,
            ...(shares ? { funding: 'shares', maxInput } : { funding: 'stable' }),
            input,
            amount: debit,
            admission: approval.id,
            payment,
          })
        const before = await tokenBalance(context, paid, destination)
        // A missing return after the real clone pays must roll back the payment, not just bounce the input.
        await deliver(context, await request(), { kind: 'bounce' })
        assert(
          (await tokenBalance(context, paid, destination)) === before,
          'Payment survived failed return',
        )
        await stage(receiver)
        const approved = await request()
        const {
          credit: change,
          spent,
          logs,
        } = await deliver(context, approved, {
          kind: 'return',
          token: input,
          ref: approved.ref,
        })
        if (shares) {
          const withdrawals = parseEventLogs({
            abi: earnVaultAbi,
            eventName: 'WithdrewExact',
            logs,
            strict: true,
          }).filter(
            (event) =>
              isAddressEqual(event.address, earnVault) && isAddressEqual(event.args.caller, clone),
          )
          assert(
            withdrawals.length === 1 &&
              withdrawals[0].args.assets === payment &&
              withdrawals[0].args.earnSharesBurned === spent &&
              isAddressEqual(withdrawals[0].args.receiver, destination),
            'Program did not redeem the measured shares for this payment',
          )
        } else assert(spent === payment, 'Stable payment spent more or less than requested')
        assert(
          (await tokenBalance(context, paid, destination)) === before + payment,
          'Wrong settlement credit',
        )
        assert((await tokenBalance(context, input, clone)) === 0n, 'Clone retained input')
        if (shares) {
          await zoneRedeem(context, { earnShares: change })
        } else {
          // No staged deposit: an open Portal permits a stable payment with no change.
          const exact = await request(payment)
          await deliver(context, exact, { kind: 'paid', ref: exact.ref })
          assert(
            (await tokenBalance(context, paid, destination)) === before + 2n * payment,
            'Exact payment did not settle',
          )
        }
      })
    },
  })),
]
