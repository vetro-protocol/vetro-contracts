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
    // Governance Safe
    GOVERNOR: '0x6649Ddb5c7e52348b73c8bBdD2A1cbA630b7AaEA',
    GNOSIS_SAFE_ADDRESS: '0x6649Ddb5c7e52348b73c8bBdD2A1cbA630b7AaEA',

    // Chainlink feeds
    CHAINLINK_BTC_USD_FEED: '0xF4030086522a5bEEa4988F8cA5B36dbC97BeE88c',
    CHAINLINK_CBBTC_USD_FEED: '0x2665701293fCbEB223D11A08D826563EDcCE423A',
    HEMIBTC_BTC_ORACLE: '0x7Ff41654D1551F01E622e2b1050EA027a3A6C9dc',
    CHAINLINK_WBTC_BTC_FEED: '0xfdFD9C85aD200c506Cf9e21F1FD8dd01932FBB23',

    // Curve StableSwap-NG WBTC/cbBTC/hemiBTC pool (coin indices 0/1/2)
    CURVE_WBTC_CBBTC_HEMIBTC_POOL: '0x66039342C66760874047c36943B1e2d8300363BB',

    // RedStone Sanctions Oracle (Chainalysis-compatible)
    REDSTONE_SANCTIONS_ORACLE: '0x574Ad490fE8087B580DB227a8Ca7EfB7C19Dc8C4',

    // Tokens
    WBTC: '0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599',
    CBBTC: '0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf',
    HEMIBTC: '0x06ea695B91700071B161A434fED42D1DcbAD9f00',

    // Concrete ctDefiUSDT (ERC4626 on USDT)
    CTDEFIUSDT: '0x0E609b710da5e0AA476224b6c0e5445cCc21251E',

    VETRO_VAULT_WBTC: '0x30c410D92e54B2b492D725D6CEBed98891817C91',
    VETRO_VAULT_CBBTC: '0xD954d72D885f8409bCBe3f15ad2fc3EcA4a5Ba33',
    VETRO_VAULT_HemiBTC: '0x54b8a87c9f85Dd2515CaAE1fad2dd85199900076',
  },

  // Hardhat local network - mirrors mainnet for fork testing
  31337: {
    GOVERNOR: '0x0000000000000000000000000000000000000000',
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
  // sVUSD: target 10% APR (~138/week on ~72k staked); cap ~3x that, raise as TVL grows
  vusd: {maxAprBps: 1_500, absoluteCap: parseEther('415')},
  // svetBTC: target 5% APR (~0.00005/week on ~0.052 staked); cap ~3x that, raise as TVL grows
  vetBTC: {maxAprBps: 1_000, absoluteCap: parseEther('0.00015')},
}

// =============================================================================
// RESERVE SPOKE CONFIGURATION
// =============================================================================

// One isolated spoke per yield-bearing collateral, each its own entry point. Its restricted functions are permissioned
// by `accessManager` (whitelist behind a delay, shutdown and sweep for Concrete); the
// script skips until it is set. The Gateway admin sets `mintLimit`; 0 leaves the Gateway's as it is, and a new spoke
// takes no mints until one is set.
// `lpVault` is the Concrete LP vault over the spoke, permissioned by the spoke's AccessManager. `bufferBps` is the sVUSD
// the YieldManager keeps in it above what its shares need, in BPS of that need: about a week's gap (4% / 52 = 7.7 bps).
export const SpokeConfig = {
  ctDefiUSDT: {
    accessManager: '',
    mintLimit: parseEther('0'),
    lpVault: {name: 'Concrete sVUSD', symbol: 'CsVUSD', bufferBps: 10},
  },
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
  ConcreteSpoke: 'ConcreteSpoke',
  ConcreteLPVault: 'ConcreteLPVault',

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
  ConcreteSpoke: {
    alias: ContractAliases.ConcreteSpoke,
    contract: 'ConcreteSpoke',
  },
  ConcreteLPVault: {
    alias: ContractAliases.ConcreteLPVault,
    contract: 'ConcreteLPVault',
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
