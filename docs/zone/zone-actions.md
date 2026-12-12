# Zone actions (draft)

A Zone withdrawal names **one immutable L1 effect**. The app is the callback target, not a plugin inside a
privileged router. Reuse an address across Zones and organizations only when it should have exactly the same
powers. No customer deployment, registration service, custody account, arbitrary target or dispatch table.

This is an opt-in design, not a release. It does not change [existing routes](zone-router.md). Only one-way
callbacks work on the pinned runtime. The returning receivers **require a new Outbox and Portal profile**;
do not admit or fund them on a legacy Zone.

## Pick a boundary

- **Exact input, no return:** implement [`WithdrawalReceiver`](../../src/zone/actions/WithdrawalReceiver.sol)
  on an open, admitting Portal. [`ExactSupply`](../../test/zone/actions/ExactSupply.sol) deposits one asset into
  a fixed ERC-4626 market, checks the beneficiary's share increase, and consumes the whole amount. A wallet
  signs an ordinary callback withdrawal with itself as fallback and `abi.encode(beneficiary, minShares, deadline)`.
  The beneficiary is public and selectable. Do not grant this example as a self-only action.
- **Result or change:** extend [`ZoneAction`](../../src/zone/actions/ZoneAction.sol). Fix the input, output,
  optional admission contract, intermediate asset and additional inbound senders at construction. Implement
  `_execute(amount, ref, args)`. Validate the exact argument shape, constrain every external effect, measure
  the counterparty's result and leave no allowance. Return the expected gross result and minimum net credit.
  Different-token routes spend all the input. Same-token routes return unspent input, never a second payout.
  The base verifies balances against their starting values, not zero. A prior mint is not available to spend.

Both use [the existing callback](../../src/interfaces/external/tempo/IZone.sol). The base checks the Messenger
and Factory's Portal, locks the frame and sets a fixed TIP-403 receive policy: a plain transfer from a Portal
must not deliver. No rescue function. Check the actual payout source; an engine's venue share token is not
necessarily the contract sending the redemption asset.

| Receiver                                                            | Fixed effect                                                                          | Last two callback words                  |
| ------------------------------------------------------------------- | ------------------------------------------------------------------------------------- | ---------------------------------------- |
| [Earn](../../src/zone/actions/EarnAction.sol), deposit              | Private asset → optional par pool → synchronous vault → shares                        | Minimum vault assets, minimum net shares |
| Earn, redeem                                                        | Shares → vault → optional par pool → private asset                                    | Minimum vault assets, minimum net asset  |
| [Bridge](../../src/spend/providers/bridge/BridgeAction.sol), stable | One stablecoin → canonical program clone → literal destination                        | Exact payment, same amount               |
| Bridge, shares                                                      | Clone pulls shares up to the preview and pays **the vault asset** to that destination | Exact payment, maximum shares            |

Deploy each direction or funding source separately. The same contract code can be reused; never update the
meaning of a granted address. A pool must price the correct pair at par with fresh data. Changing the vault's
engine or the pool oracle needs a new route. The Bridge handler retains its own vault admission and approval;
the action gives it no standing allowance. Factory pause, TS handler permissions, vault and payee decisions
still apply. Verify the pinned dependencies and their upgrade authorities, not just receiver getters.
The action is the payer in the clone event. This is settlement, not proof of cardholder eligibility, purchase
authorization or a refund. Never split one payment across two independently settling withdrawals.

The redeem receiver accepts every canonical Portal that can deliver its shares. Enabling that receiver at
a pool gives every such holder the same conversion terms. A separate address alone does not restrict its
callers. Do not give an organization-only pool entitlement to the open exit. If those rights are narrower,
use a separately constrained conversion and retain an independent holder exit. A hidden org is not proof
of nonmembership. Drain before removing the wallet's ability to receive its result.

## Authorize a route

1. The Zone enables the assets and, where required, admits the callback gateway. The organization allows
   **withdrawal to** this receiver for the input and **deposit from** it for the output. This applies to current
   and future members. Ordinary deposit permission is broader than a single return: review all entry points.
2. For managed entry or payment, the issuer uses [`ZoneAdmission`](../../src/zone/actions/ZoneAdmission.sol)
   for that receiver, canonical Portal and nonzero request-time org. Read the resulting approval ID into the
   signed terms. The list is optional for independent apps. Exits do not use the entry list; normal Zone,
   vault and asset restrictions still apply. Configure token policies for the full path and both pool roles.
3. The wallet signs a request. Organization policy and issuer admission are not debit authority. Do not reuse
   a legacy key. Delegated use needs a separate expiring grant checked in the Zone against the whole tuple
   (method, input, receiver, output, disclosure, gas and gross bounds), metering the full debit including
   self-paid withdrawal fees. The callback cannot identify the key. The [scope model](../../test/zone/actions/ActionScope.t.sol) tests the predicate only. No delegated policy ships here.

## Encode and reconcile

The [helpers](../../deployments/chain/actions.ts) return callback `data` and proposed Outbox `calldata`.
They do not submit transactions. Verify the intended chain, address, code, roles and current quotes first.

```ts
const { calldata } = prepareEarnAction({
  direction: 'deposit',
  receiver: depositReceiver,
  input: privateAsset,
  output: earnShare,
  amount: 1_000_000n,
  gasLimit: 8_000_000n,
  admission: approvalId,
  deadline,
  maxReturnFee: 10_000n,
  ref: freshReference,
  minVaultAssets: 1_000_000n,
  minNet: quotedMinimumAfterFees,
})
```

The built-ins use six static ABI words (192 bytes): `bytes32 admission, uint64 deadline, uint128 maxReturnFee,
bytes32 ref`, then the two `uint128` arguments above. Deadline is L1 time in seconds. Use zero admission and
no org disclosure for redemption. Spread `await readZoneActionLimits(client, portal)` into
`prepareBridgeAction` for the current fee cap, bounce reserve and access mode. The stablecoin bound is
the payment itself. Supply `maxInput` in share units for share funding. Reserve change at maximum cost:
cover both fees and leave positive net value. Only exact stable payment on an open Portal declares zero output.

```ts
const request = prepareBridgeAction({
  ...(await readZoneActionLimits(client, portal)),
  receiver: sharePaymentReceiver,
  funding: 'shares',
  input: earnShare,
  amount: grossShares,
  payment: exactAssetAmount,
  maxInput: maxShares,
  gasLimit: 8_000_000n,
  admission: approvalId,
  deadline,
  ref: freshReference,
})
```

A result needs **both** contract execution and private delivery. Match the signed request to the Portal's
processed withdrawal using `waitForWithdrawalProcessed`. Pass the whole receipt's logs and that event to
`withdrawalDeliveryLogs`. Check the receiver's `ActionSettled` and the Portal queue hash in that window, not
across the transaction. The same receiver and reference can occur twice in one batch. Reconcile the authenticated Inbox result and wallet balance separately. References are public and can repeat; never
use one as authorization, a uniqueness key or a place for identifying information. Timing, amounts, revealed
orgs, destinations and callback data are visible. Do not publish a wallet mapping.

## Required protocol behavior

The [proposed interfaces](../../src/interfaces/zone/IZoneAction.sol) are not a feature probe. The Zone must
check both asset directions **before burning**, commit the action kind and declared output separately from
caller-controlled bytes, and store only the signer as fallback. Only that proved frame may report
`actionActive()`. The Portal must atomically enforce exactly one matching self-return (none for declared zero),
reject other deposits in the frame, and bounce the input on failure. The Inbox must consume the nonce once
for either result or bounce, or park an owner-only claim if credit is blocked. Never substitute an encrypted
recipient or automatically retry an unresolved debit.

For replacement, stop new requests, keep old decoders and exits, drain through private credit or claim,
then remove privileges. Emergency revocation can bounce pending entries. Never restore an old approval;
use fresh entropy and a verified queue boundary or a new address. Reverse routing only for **new** actions.

## Run it

```sh
forge test --match-path 'test/zone/actions/*.t.sol'
FOUNDRY_PROFILE=spend forge test --match-path 'test/spend/bridge/actions/*.t.sol'
pnpm e2e:local -- --variant erc4626 --group actions
```

The [local cases](../../e2e/modules/actions/module.ts) run with `--all` and the existing
[locked L1 and Zone](../development/localnet.md). They exercise signed withdrawals, a plain-transfer bounce,
independent supply, rejection by a native-only receiver, real pool/vault and program execution, rollback,
Inbox delivery and private balances. Share payment requires exact withdrawal capability.

The locked Portal cannot attest an org or return by nonce. Only the
[local test subclasses](../../test/spend/bridge/actions/LocalActions.sol) supply a fixture org and stage
a real encrypted deposit to the test wallet for positive returns. The
[Foundry frame model](../../test/spend/bridge/actions/ActionPortal.sol) separately exercises the proposed
Portal calls. Neither proves a native activation, a sequencer upgrade, a key grant or production readiness.
