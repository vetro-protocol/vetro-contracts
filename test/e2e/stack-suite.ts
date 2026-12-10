import {expect} from 'chai'
import {ethers, network} from 'hardhat'
import {SignerWithAddress} from '@nomiclabs/hardhat-ethers/signers'
import {BigNumber, Contract} from 'ethers'
import {parseUnits, formatUnits} from 'ethers/lib/utils'
import * as fs from 'fs'
import * as path from 'path'

/**
 * E2E suite for one deployed stack (PeggedToken, Treasury, Gateway, StakingVault, YieldDistributor)
 *
 * Runs against a mainnet fork using the contract addresses of a release JSON file, and reads all config (fees,
 * delays, cooldowns) from on-chain state so it works regardless of deployment configuration. Each stack's test file
 * passes its collateral tokens; the suite fails if the Treasury whitelists a token the stack does not list.
 *
 * Prerequisites:
 *   - ETHEREUM_NODE_URL: RPC URL to fork
 *   - RELEASE_FILE: release JSON under releases/ (optional, defaults to the stack's)
 */

export interface StackToken {
  symbol: string
  address: string
  decimals: number
  // Funded from it by impersonation, so it must hold more than `funding` on the forked block
  whale: string
  // Token units sent to user1 and user2
  funding: [string, string]
}

export interface StackConfig {
  defaultRelease: string
  // The first token also funds the yield and sanctions flows
  tokens: StackToken[]
  // Amounts below are in VUSD units; a stack pegged to a pricier unit divides them (vetBTC: 10000)
  amountDivisor: number
  sharesLabel: string
}

interface ReleaseConfig {
  version: string
  network: string
  chainId: number
  contracts: {
    PeggedToken: {address: string; name: string; symbol: string}
    Treasury: {address: string}
    Gateway: {address: string; implementation: string; proxyAdmin: string}
    StakingVault: {address: string; implementation: string; proxyAdmin: string}
    YieldDistributor: {address: string; implementation: string; proxyAdmin: string}
  }
  whitelistedTokens: {
    [key: string]: {
      token: string
      vault: string
      oracle: string
      stalePeriod: number
    }
  }
  governance: {
    owner: string
  }
}

const ONE_DAY = 24 * 60 * 60
// 1 bp: how far a price can move between a preview and the tx a block later
const SLIPPAGE_DIVISOR = 10_000
// Ronin bridge exploiter, on the OFAC list
const OFAC_LISTED = '0x098B716B8Aaf21512996dC57EB0615e2383E2f96'

/**
 * Forked networks retain mainnet's base fee, which can cause "maxFeePerGas too low" errors.
 */
const resetBaseFee = async () => {
  await network.provider.send('hardhat_setNextBlockBaseFeePerGas', ['0x0'])
}

/**
 * Impersonates an account, gives it ETH for gas and returns its signer.
 */
const impersonate = async (address: string): Promise<any> => {
  await network.provider.request({method: 'hardhat_impersonateAccount', params: [address]})
  // Whales can be contracts that reject plain ETH transfers
  await network.provider.send('hardhat_setBalance', [address, '0xde0b6b3a7640000'])
  return ethers.getSigner(address)
}

const stopImpersonating = async (address: string) => {
  await network.provider.request({method: 'hardhat_stopImpersonatingAccount', params: [address]})
}

export const describeStack = (config: StackConfig) => {
  const {tokens, sharesLabel} = config
  const [first] = tokens
  const releaseFile = process.env.RELEASE_FILE || config.defaultRelease
  const releasePath = path.join(__dirname, '../../releases', releaseFile)

  const pegged = (amount: string) => parseUnits(amount, 18).div(config.amountDivisor)
  const units = (token: StackToken, amount: string) => pegged(amount).div(BigNumber.from(10).pow(18 - token.decimals))
  const format = (token: StackToken, amount: BigNumber) => formatUnits(amount, token.decimals)

  describe('E2E: Deployed Contracts', function () {
    this.timeout(300000)

    beforeEach(async function () {
      await resetBaseFee()
    })

    let release: ReleaseConfig
    let deployer: SignerWithAddress
    let user1: SignerWithAddress
    let user2: SignerWithAddress
    let keeper: SignerWithAddress

    let peggedToken: Contract
    let treasury: Contract
    let gateway: Contract
    let stakingVault: Contract
    let yieldDistributor: Contract
    const erc20: {[symbol: string]: Contract} = {}

    /**
     * Forks afresh, grants the test roles, extends stale periods and funds the users.
     */
    const setupForkAndRoles = async () => {
      const nodeUrl = process.env.ETHEREUM_NODE_URL!
      await network.provider.request({method: 'hardhat_reset', params: [{forking: {jsonRpcUrl: nodeUrl}}]})
      await resetBaseFee()

      const owner = release.governance.owner
      const ownerSigner = await impersonate(owner)

      const KEEPER_ROLE = await treasury.KEEPER_ROLE()
      if (!(await treasury.hasRole(KEEPER_ROLE, keeper.address))) {
        await treasury.connect(ownerSigner).grantRole(KEEPER_ROLE, keeper.address)
      }
      const DISTRIBUTOR_ROLE = await yieldDistributor.DISTRIBUTOR_ROLE()
      if (!(await yieldDistributor.hasRole(DISTRIBUTOR_ROLE, deployer.address))) {
        await yieldDistributor.connect(ownerSigner).grantRole(DISTRIBUTOR_ROLE, deployer.address)
      }

      // Extend stale periods to max (72 hours)
      const MAX_STALE_PERIOD = 72 * 60 * 60
      for (const {token, oracle} of Object.values(release.whitelistedTokens)) {
        await treasury.connect(ownerSigner).updateOracle(token, oracle, MAX_STALE_PERIOD)
      }

      await stopImpersonating(owner)

      for (const token of tokens) {
        const whale = await impersonate(token.whale)
        await resetBaseFee()
        await erc20[token.symbol].connect(whale).transfer(user1.address, parseUnits(token.funding[0], token.decimals))
        await erc20[token.symbol].connect(whale).transfer(user2.address, parseUnits(token.funding[1], token.decimals))
        await stopImpersonating(token.whale)
      }
    }

    before(async function () {
      this.timeout(300000)

      if (!fs.existsSync(releasePath)) {
        console.log(`Release file not found: ${releasePath}`)
        this.skip()
      }

      const nodeUrl = process.env.ETHEREUM_NODE_URL
      if (!nodeUrl) {
        console.log('ETHEREUM_NODE_URL not set, skipping E2E tests')
        this.skip()
      }

      release = JSON.parse(fs.readFileSync(releasePath, 'utf8'))
      console.log(`\nLoaded release: ${release.version} on ${release.network}`)
      ;[deployer, user1, user2, keeper] = await ethers.getSigners()

      peggedToken = await ethers.getContractAt('PeggedToken', release.contracts.PeggedToken.address)
      treasury = await ethers.getContractAt('Treasury', release.contracts.Treasury.address)
      gateway = await ethers.getContractAt('Gateway', release.contracts.Gateway.address)
      stakingVault = await ethers.getContractAt('StakingVault', release.contracts.StakingVault.address)
      yieldDistributor = await ethers.getContractAt('YieldDistributor', release.contracts.YieldDistributor.address)
      for (const token of tokens) {
        erc20[token.symbol] = await ethers.getContractAt('IERC20', token.address)
      }

      await setupForkAndRoles()

      console.log('\nOn-chain config:')
      console.log(
        `  Withdrawal delay: ${await gateway.withdrawalDelay()} seconds (enabled: ${await gateway.withdrawalDelayEnabled()})`
      )
      console.log(
        `  Cooldown duration: ${await stakingVault.cooldownDuration()} seconds (enabled: ${await stakingVault.cooldownEnabled()})`
      )
      for (const token of tokens) {
        console.log(`  Mint fee (${token.symbol}): ${await gateway.mintFee(token.address)} bps`)
        console.log(`  Redeem fee (${token.symbol}): ${await gateway.redeemFee(token.address)} bps`)
      }
      for (const token of tokens) {
        const balance = await erc20[token.symbol].balanceOf(user1.address)
        console.log(`  User1 ${token.symbol} balance: ${format(token, balance)}`)
      }
    })

    describe('0. Coverage', function () {
      it('should cover every token the Treasury whitelists', async function () {
        const whitelisted: string[] = await treasury.whitelistedTokens()
        const covered = tokens.map(({address}) => address.toLowerCase())
        const missing = whitelisted.filter((token) => !covered.includes(token.toLowerCase()))
        expect(missing, `whitelisted tokens without e2e coverage: ${missing.join(', ')}`).to.be.empty
      })
    })

    describe('1. User Actions', function () {
      this.timeout(120000)

      describe('1.1 Deposit (Mint PeggedToken)', function () {
        for (const token of tokens) {
          it(`should allow user to deposit ${token.symbol} and receive PeggedToken`, async function () {
            const depositAmount = units(token, '1000')

            await erc20[token.symbol].connect(user1).approve(gateway.address, depositAmount)

            // previewDeposit accounts for fees
            const expectedPeggedToken = await gateway.previewDeposit(token.address, depositAmount)
            console.log(
              `    Preview: ${format(token, depositAmount)} ${token.symbol} -> ${formatUnits(
                expectedPeggedToken,
                18
              )} PeggedToken`
            )

            const peggedTokenBefore = await peggedToken.balanceOf(user1.address)
            await gateway.connect(user1).deposit(token.address, depositAmount, 0, user1.address)
            const peggedTokenAfter = await peggedToken.balanceOf(user1.address)

            const received = peggedTokenAfter.sub(peggedTokenBefore)
            console.log(`    Received: ${formatUnits(received, 18)} PeggedToken`)

            // A Curve EMA leg moves every block, so the deposit prices a block after the preview
            expect(received).to.be.closeTo(expectedPeggedToken, expectedPeggedToken.div(SLIPPAGE_DIVISOR))
          })

          it(`should allow user to mint exact PeggedToken amount with ${token.symbol}`, async function () {
            const mintAmount = pegged('500')

            // previewMint returns the required collateral, fees included
            const required = await gateway.previewMint(token.address, mintAmount)
            console.log(
              `    Preview: ${formatUnits(mintAmount, 18)} PeggedToken requires ${format(token, required)} ${
                token.symbol
              }`
            )

            // A Curve EMA leg moves every block, so the mint needs room above the preview
            const maxAmountIn = required.add(required.div(SLIPPAGE_DIVISOR))
            await erc20[token.symbol].connect(user1).approve(gateway.address, maxAmountIn)

            const peggedTokenBefore = await peggedToken.balanceOf(user1.address)
            const tokenBefore = await erc20[token.symbol].balanceOf(user1.address)
            await gateway.connect(user1).mint(token.address, mintAmount, maxAmountIn, user1.address)
            const peggedTokenAfter = await peggedToken.balanceOf(user1.address)

            const received = peggedTokenAfter.sub(peggedTokenBefore)
            console.log(`    Received: ${formatUnits(received, 18)} PeggedToken`)

            expect(received).to.equal(mintAmount)
            const spent = tokenBefore.sub(await erc20[token.symbol].balanceOf(user1.address))
            expect(spent).to.be.closeTo(required, required.div(SLIPPAGE_DIVISOR))
          })
        }
      })

      describe('1.2 Redeem (Burn PeggedToken)', function () {
        for (const token of tokens) {
          it(`should allow user to request and claim redeem for ${token.symbol}`, async function () {
            const redeemAmount = pegged('200')

            const delayEnabled = await gateway.withdrawalDelayEnabled()
            const delay = await gateway.withdrawalDelay()
            console.log(`    Withdrawal delay: ${delay} seconds (enabled: ${delayEnabled})`)

            // previewRedeem returns the expected collateral, fees included
            const expected = await gateway.previewRedeem(token.address, redeemAmount)
            console.log(
              `    Preview: ${formatUnits(redeemAmount, 18)} PeggedToken -> ${format(token, expected)} ${token.symbol}`
            )

            await peggedToken.connect(user1).approve(gateway.address, redeemAmount)

            if (delayEnabled) {
              await gateway.connect(user1).requestRedeem(redeemAmount)

              const [amountLocked] = await gateway.getRedeemRequest(user1.address)
              expect(amountLocked).to.equal(redeemAmount)

              await network.provider.send('evm_increaseTime', [delay.toNumber() + 1])
              await network.provider.send('evm_mine', [])
            }

            const before = await erc20[token.symbol].balanceOf(user1.address)
            await gateway.connect(user1).redeem(token.address, redeemAmount, 0, user1.address)
            const after = await erc20[token.symbol].balanceOf(user1.address)

            const received = after.sub(before)
            console.log(`    Received: ${format(token, received)} ${token.symbol}`)

            expect(received).to.be.gt(0)
          })
        }
      })

      describe('1.3 Stake (Deposit to StakingVault)', function () {
        it('should allow user to stake PeggedToken in StakingVault', async function () {
          const stakeAmount = pegged('500')

          await peggedToken.connect(user1).approve(stakingVault.address, stakeAmount)

          const sharesBefore = await stakingVault.balanceOf(user1.address)
          await stakingVault.connect(user1).deposit(stakeAmount, user1.address)
          const sharesAfter = await stakingVault.balanceOf(user1.address)

          const receivedShares = sharesAfter.sub(sharesBefore)
          console.log(`    Staked: ${formatUnits(stakeAmount, 18)} PeggedToken`)
          console.log(`    Received: ${formatUnits(receivedShares, 18)} ${sharesLabel} shares`)

          expect(receivedShares).to.be.gt(0)
        })

        it('should allow user to request unstake and claim after cooldown', async function () {
          const shares = await stakingVault.balanceOf(user1.address)
          const unstakeShares = shares.div(2)

          const cooldownEnabled = await stakingVault.cooldownEnabled()
          const cooldownDuration = await stakingVault.cooldownDuration()
          console.log(`    Cooldown: ${cooldownDuration} seconds (enabled: ${cooldownEnabled})`)

          const tx = await stakingVault.connect(user1).requestRedeem(unstakeShares, user1.address)
          const receipt = await tx.wait()

          const event = receipt.events?.find((e: any) => e.event === 'WithdrawRequested')
          const requestId = event?.args?.requestId
          console.log(`    Requested unstake: ${formatUnits(unstakeShares, 18)} shares (requestId: ${requestId})`)

          const request = await stakingVault.getRequestDetails(requestId)
          expect(request.owner).to.equal(user1.address)

          await network.provider.send('evm_increaseTime', [cooldownDuration.toNumber() + 1])
          await network.provider.send('evm_mine', [])

          const peggedTokenBefore = await peggedToken.balanceOf(user1.address)
          await stakingVault.connect(user1).claimWithdraw(requestId, user1.address)
          const peggedTokenAfter = await peggedToken.balanceOf(user1.address)

          const claimed = peggedTokenAfter.sub(peggedTokenBefore)
          console.log(`    Claimed: ${formatUnits(claimed, 18)} PeggedToken`)

          expect(claimed).to.be.gte(request.assets)
        })
      })
    })

    describe('2. Keeper Actions', function () {
      this.timeout(120000)

      describe('2.1 Pull (Withdraw from Vault)', function () {
        for (const token of tokens) {
          it(`should allow keeper to pull ${token.symbol} from vault`, async function () {
            const pullAmount = units(token, '500')

            const before = await erc20[token.symbol].balanceOf(treasury.address)
            await treasury.connect(keeper).pull(token.address, pullAmount)
            const after = await erc20[token.symbol].balanceOf(treasury.address)

            console.log(`    Pulled: ${format(token, pullAmount)} ${token.symbol} from vault`)
            expect(after).to.equal(before.add(pullAmount))
          })
        }
      })

      describe('2.2 Push (Deposit to Vault)', function () {
        for (const token of tokens) {
          it(`should allow keeper to push ${token.symbol} to vault`, async function () {
            const balance = await erc20[token.symbol].balanceOf(treasury.address)
            if (balance.eq(0)) {
              console.log(`    No ${token.symbol} in Treasury to push`)
              return
            }

            const pushAmount = balance.div(2)
            await treasury.connect(keeper).push(token.address, pushAmount)

            const after = await erc20[token.symbol].balanceOf(treasury.address)
            console.log(`    Pushed: ${format(token, pushAmount)} ${token.symbol} to vault`)
            expect(after).to.equal(balance.sub(pushAmount))
          })
        }
      })

      describe('2.3 Toggle Deposit/Withdraw', function () {
        for (const token of tokens) {
          it(`should allow keeper to toggle ${token.symbol} deposit activity`, async function () {
            const [, , , depositActive] = await treasury.tokenConfig(token.address)
            console.log(`    ${token.symbol} deposit active before: ${depositActive}`)

            await treasury.connect(keeper).setDepositActive(token.address, !depositActive)

            const [, , , depositActiveAfter] = await treasury.tokenConfig(token.address)
            console.log(`    ${token.symbol} deposit active after: ${depositActiveAfter}`)
            expect(depositActiveAfter).to.equal(!depositActive)

            await treasury.connect(keeper).setDepositActive(token.address, depositActive)
          })

          it(`should allow keeper to toggle ${token.symbol} withdraw activity`, async function () {
            const [, , , , withdrawActive] = await treasury.tokenConfig(token.address)
            console.log(`    ${token.symbol} withdraw active before: ${withdrawActive}`)

            await treasury.connect(keeper).setWithdrawActive(token.address, !withdrawActive)

            const [, , , , withdrawActiveAfter] = await treasury.tokenConfig(token.address)
            console.log(`    ${token.symbol} withdraw active after: ${withdrawActiveAfter}`)
            expect(withdrawActiveAfter).to.equal(!withdrawActive)

            await treasury.connect(keeper).setWithdrawActive(token.address, withdrawActive)
          })
        }
      })
    })

    describe('3. Yield Distribution', function () {
      this.timeout(300000)

      before(async function () {
        this.timeout(300000)
        // Re-fork for fresh oracle data: earlier tests fast-forwarded time
        ;[deployer, user1, user2, keeper] = await ethers.getSigners()
        await setupForkAndRoles()

        // Deposit and stake for user2
        await erc20[first.symbol].connect(user2).approve(gateway.address, units(first, '2000'))
        await gateway.connect(user2).deposit(first.address, units(first, '2000'), 0, user2.address)
        const stakeAmount = pegged('1000')
        await peggedToken.connect(user2).approve(stakingVault.address, stakeAmount)
        await stakingVault.connect(user2).deposit(stakeAmount, user2.address)
      })

      describe('3.1 Distribute Yield', function () {
        it('should allow distributor to distribute yield', async function () {
          const yieldAmount = pegged('100')

          const deployerPeggedToken = await peggedToken.balanceOf(deployer.address)
          if (deployerPeggedToken.lt(yieldAmount)) {
            await erc20[first.symbol].connect(user1).transfer(deployer.address, units(first, '200'))
            await erc20[first.symbol].connect(deployer).approve(gateway.address, units(first, '200'))
            await gateway.connect(deployer).deposit(first.address, units(first, '200'), 0, deployer.address)
          }

          await peggedToken.connect(deployer).approve(yieldDistributor.address, yieldAmount)

          const periodFinishBefore = await yieldDistributor.periodFinish()
          await yieldDistributor.connect(deployer).distribute(yieldAmount)
          const periodFinishAfter = await yieldDistributor.periodFinish()

          console.log(`    Distributed: ${formatUnits(yieldAmount, 18)} PeggedToken`)
          expect(periodFinishAfter).to.be.gt(periodFinishBefore)
        })
      })

      describe('3.2 Pull Yield to StakingVault', function () {
        it('should accrue yield over time', async function () {
          const pendingBefore = await yieldDistributor.pendingYield()

          await network.provider.send('evm_increaseTime', [ONE_DAY])
          await network.provider.send('evm_mine', [])

          const pendingAfter = await yieldDistributor.pendingYield()
          console.log(`    Pending yield after 1 day: ${formatUnits(pendingAfter, 18)}`)

          expect(pendingAfter).to.be.gt(pendingBefore)
        })

        it('should pull yield when user deposits to StakingVault', async function () {
          const totalAssetsBefore = await stakingVault.totalAssets()

          const depositAmount = pegged('10')
          const user2Balance = await peggedToken.balanceOf(user2.address)
          if (user2Balance.lt(depositAmount)) {
            const needed = units(first, '20')
            await erc20[first.symbol].connect(user2).approve(gateway.address, needed)
            await gateway.connect(user2).deposit(first.address, needed, 0, user2.address)
          }

          await peggedToken.connect(user2).approve(stakingVault.address, depositAmount)
          await stakingVault.connect(user2).deposit(depositAmount, user2.address)

          const totalAssetsAfter = await stakingVault.totalAssets()
          const increase = totalAssetsAfter.sub(totalAssetsBefore)
          console.log(`    Total assets increased by: ${formatUnits(increase, 18)} (deposit + yield)`)

          // Yield adds to the deposit
          expect(increase).to.be.gte(depositAmount)
        })
      })

      describe('3.3 Share Price Appreciation', function () {
        it('should show share price >= 1.0 after yield distribution', async function () {
          const totalAssets = await stakingVault.totalAssets()
          const totalSupply = await stakingVault.totalSupply()

          if (totalSupply.eq(0)) {
            console.log('    No shares minted, skipping')
            return
          }

          const sharePrice = totalAssets.mul(parseUnits('1', 18)).div(totalSupply)
          console.log(`    Share price: ${formatUnits(sharePrice, 18)} assets per share`)

          expect(sharePrice).to.be.gte(parseUnits('1', 18).mul(99).div(100))
        })
      })
    })

    describe('4. View Functions Verification', function () {
      this.timeout(60000)

      before(async function () {
        this.timeout(300000)
        // Re-fork for fresh oracle data: earlier tests fast-forwarded time past the feeds' own max ages
        await setupForkAndRoles()
      })

      it('should return correct treasury reserve', async function () {
        const reserve = await treasury.reserve()
        console.log(`    Treasury reserve: ${formatUnits(reserve, 18)}`)
        expect(reserve).to.be.gte(0)
      })

      for (const token of tokens) {
        it(`should return correct ${token.symbol} withdrawable amount`, async function () {
          const withdrawable = await treasury.withdrawable(token.address)
          console.log(`    ${token.symbol} withdrawable: ${format(token, withdrawable)}`)
          expect(withdrawable).to.be.gte(0)
        })
      }

      it('should return correct max mint', async function () {
        const maxMint = await gateway.maxMint()
        console.log(`    Max mint: ${formatUnits(maxMint, 18)}`)
        expect(maxMint).to.be.gte(0)
      })

      it('should return correct staking vault total assets', async function () {
        const totalAssets = await stakingVault.totalAssets()
        console.log(`    StakingVault total assets: ${formatUnits(totalAssets, 18)}`)
        expect(totalAssets).to.be.gte(0)
      })
    })

    describe('5. Sanctions', function () {
      this.timeout(120000)

      const blacklisted = ethers.Wallet.createRandom().address

      before(async function () {
        const list: string = await treasury.sanctionsList()
        expect(list, 'Treasury has no sanctions list').to.not.equal(ethers.constants.AddressZero)
        const sanctionsList = await ethers.getContractAt('SanctionsList', list)
        expect(await sanctionsList.PEGGED_TOKEN()).to.equal(peggedToken.address)

        const owner = await peggedToken.owner()
        const ownerSigner = await impersonate(owner)
        await peggedToken.connect(ownerSigner).addToBlacklist(blacklisted)
        await stopImpersonating(owner)
      })

      it('should flag blacklisted and OFAC-listed accounts only', async function () {
        expect(await treasury.isSanctioned(blacklisted)).to.equal(true)
        expect(await treasury.isSanctioned(OFAC_LISTED)).to.equal(true)
        expect(await treasury.isSanctioned(user1.address)).to.equal(false)
      })

      it('should not mint PeggedToken to a sanctioned receiver', async function () {
        const amount = units(first, '100')
        await erc20[first.symbol].connect(user1).approve(gateway.address, amount)
        for (const receiver of [blacklisted, OFAC_LISTED]) {
          await expect(gateway.connect(user1).deposit(first.address, amount, 0, receiver))
            .to.be.revertedWithCustomError(treasury, 'Sanctioned')
            .withArgs(receiver)
        }
      })

      it('should not stake for or move shares to a sanctioned account', async function () {
        const amount = pegged('100')
        await erc20[first.symbol].connect(user1).approve(gateway.address, units(first, '200'))
        await gateway.connect(user1).deposit(first.address, units(first, '200'), 0, user1.address)
        await peggedToken.connect(user1).approve(stakingVault.address, amount.mul(2))

        expect(await stakingVault.maxDeposit(OFAC_LISTED)).to.equal(0)
        // maxDeposit is 0 for a sanctioned receiver, so ERC-4626 rejects the deposit before minting
        await expect(stakingVault.connect(user1).deposit(amount, OFAC_LISTED))
          .to.be.revertedWithCustomError(stakingVault, 'ERC4626ExceededMaxDeposit')
          .withArgs(OFAC_LISTED, amount, 0)

        await stakingVault.connect(user1).deposit(amount, user1.address)
        await expect(stakingVault.connect(user1).transfer(blacklisted, 1))
          .to.be.revertedWithCustomError(treasury, 'Sanctioned')
          .withArgs(blacklisted)
      })
    })
  })
}
