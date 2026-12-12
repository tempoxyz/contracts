import { engineFixtures } from '../../harness/context.js'
import { previewEarnRedeem } from '../../harness/support/slippage.js'
import type { E2eEngine } from '../index.js'

export const engine: E2eEngine = {
  redeemPayer: (context) => engineFixtures(context, ['upshiftVault'])?.upshiftVault,
  quoteRedeem: (context, earnShares) => previewEarnRedeem(context, earnShares),
  // Only the disposable loader's fixture vault is operated by the E2E operator.
  queueOperator: (context) => {
    const fixtures = engineFixtures(context, ['upshiftVault'])
    return fixtures ? { vault: fixtures.upshiftVault } : undefined
  },
}
