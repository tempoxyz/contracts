# Contract reference

Use this index to find the declarations for an Earn deployment: its vault, native share token and fee module.
TypeScript consumers use the [generated ABIs](../../../deployments/abis/generated.ts). For call
ordering see [flows](../architecture/flows.md); for authority and trust assumptions see
[security and privacy](../architecture/security-and-privacy.md).

## EarnFactory

Wait for the factory’s `EarnStackDeployed` event, not just the vault’s initialization event: the factory finishes setting the share issuer and transfer policy after initialization. See [creation parameters and events](../../../src/earn/core/EarnFactory.sol).

## EarnVault

### User and accounting API

Users deposit assets in the vault and redeem shares to withdraw them. Its engine holds the assets in the yield venue. [Vault interface](../../../src/interfaces/earn/IEarnVault.sol),
[types](../../../src/interfaces/earn/EarnVaultTypes.sol) and
[implementation](../../../src/earn/core/EarnVault.sol).

## EarnFees

The fee module records accrual and recipient claims. [Fee interface](../../../src/interfaces/earn/IEarnFees.sol),
[policy types](../../../src/interfaces/earn/EarnFeeTypes.sol) and
[fee accounting](../architecture/fees.md).
