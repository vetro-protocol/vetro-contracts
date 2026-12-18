import {parseEther} from 'ethers/lib/utils'

/**
 * Centralized deployment configuration
 * All deployment parameters should be defined here
 */

// =============================================================================
// NETWORK ADDRESSES
// =============================================================================

/**
 * Generic network addresses type - allows any string key for flexibility
 * Add new addresses as needed without modifying the interface
 */
type NetworkAddresses = Record<string, string>

export const NetworkAddresses: {[chainId: number]: NetworkAddresses} = {
  // Ethereum Mainnet
  1: {
    // Owner of new contracts: the OpenZeppelin AccessManager
    GOVERNOR: '0x3bDF9330C604A4Bfc5D8bB7A05CbA440cF47402d',
    ACCESS_MANAGER: '0x3bDF9330C604A4Bfc5D8bB7A05CbA440cF47402d',
    // Governance Safe: signs every owner call, through the AccessManager for the contracts it owns
    GNOSIS_SAFE_ADDRESS: '0x6649Ddb5c7e52348b73c8bBdD2A1cbA630b7AaEA',

    // Chainlink feeds
    CHAINLINK_BTC_USD_FEED: '0xF4030086522a5bEEa4988F8cA5B36dbC97BeE88c',
    CHAINLINK_CBBTC_USD_FEED: '0x2665701293fCbEB223D11A08D826563EDcCE423A',
    HEMIBTC_BTC_ORACLE: '0x7Ff41654D1551F01E622e2b1050EA027a3A6C9dc',
    CHAINLINK_WBTC_BTC_FEED: '0xfdFD9C85aD200c506Cf9e21F1FD8dd01932FBB23',
    CHAINLINK_USDT_USD_FEED: '0x3E7d1eAB13ad0104d2750B8863b489D65364e32D',
    CHAINLINK_USDC_USD_FEED: '0x8fFfFfd4AfB6115b954Bd326cbe7B4BA576818f6',
    CHAINLINK_PYUSD_USD_FEED: '0x8f1dF6D7F2db73eECE86a18b4381F4707b918FB1',
    CHAINLINK_FRXUSD_USD_FEED: '0x9B4a96210bc8D9D55b1908B465D8B0de68B7fF83',
    CHAINLINK_CRVUSD_USD_FEED: '0xEEf0C605546958c1f899b6fB336C20671f9cD49F',

    // Curve StableSwap-NG WBTC/cbBTC/hemiBTC pool (coin indices 0/1/2)
    CURVE_WBTC_CBBTC_HEMIBTC_POOL: '0x66039342C66760874047c36943B1e2d8300363BB',
    // Curve StableSwap-NG USDC/USDT pool (coin indices 0/1)
    CURVE_USDC_USDT_POOL: '0x4f493B7dE8aAC7d55F71853688b1F7C8F0243C85',
    // Curve StableSwap-NG PYUSD/USDC pool (coin indices 0/1)
    CURVE_PYUSD_USDC_POOL: '0x383E6b4437b59fff47B619CBA855CA29342A8559',
    // Curve StableSwap-NG frxUSD/crvUSD pool (coin indices 0/1)
    CURVE_FRXUSD_CRVUSD_POOL: '0x13e12BB0E6A2f1A3d6901a59a9d585e89A6243e1',

    // RedStone Sanctions Oracle (Chainalysis-compatible)
    REDSTONE_SANCTIONS_ORACLE: '0x574Ad490fE8087B580DB227a8Ca7EfB7C19Dc8C4',

    // Tokens
    WBTC: '0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599',
    CBBTC: '0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf',
    HEMIBTC: '0x06ea695B91700071B161A434fED42D1DcbAD9f00',
    USDT: '0xdAC17F958D2ee523a2206206994597C13D831ec7',
    USDC: '0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48',
    PYUSD: '0x6c3ea9036406852006290770BEdFcAbA0e23A0e8',
    FRXUSD: '0xCAcd6fd266aF91b8AeD52aCCc382b4e165586E29',
    CRVUSD: '0xf939E0A03FB07F59A73314E73794Be0E57ac1b4E',

    VETRO_VAULT_WBTC: '0x30c410D92e54B2b492D725D6CEBed98891817C91',
    VETRO_VAULT_CBBTC: '0xD954d72D885f8409bCBe3f15ad2fc3EcA4a5Ba33',
    VETRO_VAULT_HemiBTC: '0x54b8a87c9f85Dd2515CaAE1fad2dd85199900076',
  },

  // Hardhat local network - mirrors mainnet for fork testing
  31337: {
    GOVERNOR: '0x0000000000000000000000000000000000000000',
    ACCESS_MANAGER: '0x0000000000000000000000000000000000000000',
    GNOSIS_SAFE_ADDRESS: '0x0000000000000000000000000000000000000000',

    // Chainlink feeds
    CHAINLINK_BTC_USD_FEED: '0xF4030086522a5bEEa4988F8cA5B36dbC97BeE88c',
    CHAINLINK_CBBTC_USD_FEED: '0x0000000000000000000000000000000000000000',

    // RedStone Sanctions Oracle
    REDSTONE_SANCTIONS_ORACLE: '0x574Ad490fE8087B580DB227a8Ca7EfB7C19Dc8C4',

    // Tokens
    WBTC: '0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599',
    CBBTC: '0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf',

    // vetBTC yield vaults
    VETRO_VAULT_WBTC: '0x30c410D92e54B2b492D725D6CEBed98891817C91',
    VETRO_VAULT_CBBTC: '0xD954d72D885f8409bCBe3f15ad2fc3EcA4a5Ba33',
    VETRO_VAULT_HemiBTC: '0x54b8a87c9f85Dd2515CaAE1fad2dd85199900076',
  },
}

// =============================================================================
// PEGGED TOKEN (VUSD) CONFIGURATION
// =============================================================================

export const PeggedTokenConfig = {
  name: 'Vetro USD',
  symbol: 'VUSD',
}

// =============================================================================
// vetBTC TOKEN CONFIGURATION
// =============================================================================

export const VetBTCConfig = {
  name: 'Vetro BTC',
  symbol: 'vetBTC',
}

// =============================================================================
// TREASURY CONFIGURATION
// =============================================================================

export const TreasuryConfig = {
  // Admin transfer delay is hardcoded in contract as 3 days
  // No role is granted to the deployer: the admin grants KEEPER_ROLE, MAINTAINER_ROLE and UMM_ROLE
}

// =============================================================================
// GATEWAY CONFIGURATION
// =============================================================================

export const GatewayConfig = {
  // Maximum total mint limit for PeggedToken
  mintLimit: parseEther('100000000'), // 100M VUSD

  // Withdrawal delay period in seconds
  withdrawalDelay: 2 * 60,
}

export const VetBTCGatewayConfig = {
  // Maximum total mint limit for vetBTC
  mintLimit: parseEther('1320'), // 1320 vetBTC, approx 100M USD

  // Withdrawal delay period in seconds
  withdrawalDelay: 2 * 60,
}

// =============================================================================
// STAKING VAULT (sVUSD) CONFIGURATION
// =============================================================================

export const StakingVaultConfig = {
  name: 'Staked Vetro USD',
  symbol: 'sVUSD',

  // Default cooldown duration is set in contract: 7 days
  // Min: 1 day, Max: 30 days
  // Cooldown is enabled by default
}

// =============================================================================
// STAKING VAULT (svetBTC) CONFIGURATION
// =============================================================================

export const SVetBTCConfig = {
  name: 'Staked Vetro BTC',
  symbol: 'svetBTC',
}

// =============================================================================
// YIELD DISTRIBUTOR CONFIGURATION
// =============================================================================

export const YieldDistributorConfig = {
  // Default yield duration is set in contract: 7 days
  // Min: 1 day
  // Admin transfer delay: 3 days (hardcoded in contract)
}

// =============================================================================
// YIELD MANAGER CONFIGURATION
// =============================================================================

// The keeper picks each distribution amount (see YieldManager.amountForApr). The resulting drip is capped by
// maxAprBps on staked assets and by absoluteCap in tokens per 7 days, which bounds a keeper-timed deposit
// inflating staked assets. Both are adjustable by DEFAULT_ADMIN_ROLE via setMaxApr / setAbsoluteCap.
export const YieldManagerConfig = {
  // sVUSD: target 10% APR (~325/week on ~169k staked); the cap allows ~15%, raise it as TVL grows
  vusd: {maxAprBps: 1_500, absoluteCap: parseEther('500')},
  // svetBTC: target 5% APR (~0.00025/week on ~0.26 staked); the cap allows ~10%, raise it as TVL grows
  vetBTC: {maxAprBps: 1_000, absoluteCap: parseEther('0.0005')},
}

// =============================================================================
// CONTRACT ALIASES (for hardhat-deploy)
// =============================================================================

export const ContractAliases = {
  // VUSD ecosystem
  PeggedToken: 'PeggedToken',
  Treasury: 'Treasury',
  Gateway: 'Gateway',
  StakingVault: 'StakingVault',
  YieldDistributor: 'YieldDistributor',
  YieldManager: 'YieldManager',
  ChainlinkFeedAdapter: 'ChainlinkFeedAdapter',
  DerivedPriceFeedAdapter: 'DerivedPriceFeedAdapter',
  SanctionsList: 'SanctionsList',
  UsdtCurveEmaFeed: 'UsdtCurveEmaFeed',
  UsdtPriceFeed: 'UsdtPriceFeed',
  UsdcCurveEmaFeed: 'UsdcCurveEmaFeed',
  UsdcPriceFeed: 'UsdcPriceFeed',
  FrxUsdCurveEmaFeed: 'FrxUsdCurveEmaFeed',
  FrxUsdPriceFeed: 'FrxUsdPriceFeed',

  // vetBTC ecosystem
  VetBTC: 'VetBTC',
  VetBTCTreasury: 'VetBTCTreasury',
  VetBTCGateway: 'VetBTCGateway',
  SVetBTC: 'SVetBTC',
  VetBTCYieldDistributor: 'VetBTCYieldDistributor',
  VetBTCYieldManager: 'VetBTCYieldManager',
  FixedPriceFeedAdapter: 'FixedPriceFeedAdapter',
  CbBtcWbtcChainlinkFeed: 'CbBtcWbtcChainlinkFeed',
  CbBtcWbtcCurveEmaFeed: 'CbBtcWbtcCurveEmaFeed',
  CbBtcWbtcPriceFeed: 'CbBtcWbtcPriceFeed',
  HemiBtcWbtcChainlinkFeed: 'HemiBtcWbtcChainlinkFeed',
  HemiBtcWbtcCurveEmaFeed: 'HemiBtcWbtcCurveEmaFeed',
  HemiBtcWbtcPriceFeed: 'HemiBtcWbtcPriceFeed',
  VetBTCSanctionsList: 'VetBTCSanctionsList',
} as const

// =============================================================================
// UPGRADEABLE CONTRACTS CONFIGURATION
// =============================================================================

interface ContractConfig {
  alias: string
  contract: string
}

export const UpgradableContracts: {[key: string]: ContractConfig} = {
  // VUSD ecosystem
  Treasury: {
    alias: 'Treasury',
    contract: 'Treasury',
  },
  Gateway: {
    alias: 'Gateway',
    contract: 'Gateway',
  },
  StakingVault: {
    alias: 'StakingVault',
    contract: 'StakingVault',
  },
  YieldDistributor: {
    alias: 'YieldDistributor',
    contract: 'YieldDistributor',
  },

  // vetBTC ecosystem
  VetBTCTreasury: {
    alias: ContractAliases.VetBTCTreasury,
    contract: 'Treasury',
  },
  VetBTCGateway: {
    alias: ContractAliases.VetBTCGateway,
    contract: 'Gateway',
  },
  SVetBTC: {
    alias: ContractAliases.SVetBTC,
    contract: 'StakingVault',
  },
  VetBTCYieldDistributor: {
    alias: ContractAliases.VetBTCYieldDistributor,
    contract: 'YieldDistributor',
  },
}

// =============================================================================
// HELPER FUNCTION TO GET ADDRESSES BY CHAIN ID
// =============================================================================

export const getNetworkAddresses = (chainId: number): NetworkAddresses => {
  const addresses = NetworkAddresses[chainId]
  if (!addresses) {
    // Default to mainnet addresses if chain not found
    return NetworkAddresses[1]
  }
  return addresses
}
