import {describeStack} from './stack-suite'

/**
 * E2E tests for the deployed vetBTC stack, see stack-suite.ts
 *
 * Usage:
 *   RELEASE_FILE=vetbtc/ethereum-2.0.1.json npx hardhat test test/e2e/deployed-contracts-vetbtc.test.ts
 */
describeStack({
  defaultRelease: 'vetbtc/ethereum-latest.json',
  sharesLabel: 'svetBTC',
  amountDivisor: 10000,
  tokens: [
    {
      symbol: 'WBTC',
      address: '0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599',
      decimals: 8,
      whale: '0x5Ee5bf7ae06D1Be5997A1A72006FE6C607eC6DE8', // Aave v3 aEthWBTC
      funding: ['10', '5'],
    },
    {
      symbol: 'cbBTC',
      address: '0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf',
      decimals: 8,
      whale: '0x5c647cE0Ae10658ec44FA4E11A51c96e94efd1Dd', // Aave v3 aEthcbBTC
      funding: ['10', '5'],
    },
    {
      symbol: 'hemiBTC',
      address: '0x06ea695B91700071B161A434fED42D1DcbAD9f00',
      decimals: 8,
      // Curve WBTC/cbBTC/hemiBTC pool; hemiBTC's whole supply is small
      whale: '0x66039342C66760874047c36943B1e2d8300363BB',
      funding: ['2', '1'],
    },
  ],
})
