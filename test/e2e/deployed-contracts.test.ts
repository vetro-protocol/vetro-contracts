import {describeStack} from './stack-suite'

/**
 * E2E tests for the deployed VUSD stack, see stack-suite.ts
 *
 * Usage:
 *   RELEASE_FILE=vusd/ethereum-1.0.0.json npx hardhat test test/e2e/deployed-contracts.test.ts
 */
describeStack({
  defaultRelease: 'vusd/ethereum-1.0.0.json',
  sharesLabel: 'sVUSD',
  amountDivisor: 1,
  tokens: [
    {
      symbol: 'USDC',
      address: '0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48',
      decimals: 6,
      whale: '0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341', // Binance
      funding: ['100000', '50000'],
    },
    {
      symbol: 'USDT',
      address: '0xdAC17F958D2ee523a2206206994597C13D831ec7',
      decimals: 6,
      whale: '0xF977814e90dA44bFA03b6295A0616a897441aceC', // Binance
      funding: ['100000', '50000'],
    },
  ],
})
