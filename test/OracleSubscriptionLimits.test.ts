import { expect } from 'chai';
import { network } from 'hardhat';
import { encodeFunctionData, getAddress, type Address } from 'viem';
import {
    encodeCoinPair,
    increaseTime,
    initCoinpair,
    initContracts,
    mineUntilNextRound,
    OracleDefinition,
    publishPrice,
} from '../src/helpers.js';
import {
    Deployer,
    type NetworkHelpers,
    type WalletClient,
    type WalletClients,
} from 'ts-test-helpers';

describe('OracleManager & RoundManager - subscription limits and setters', function () {
    const GOVERNOR_OWNER_INDEX = 0;
    const COINPAIR_NAME = 'BTCUSD';
    const COINPAIR = encodeCoinPair(COINPAIR_NAME);
    const INITIAL_MIN_STAKE = 10_000_000_000n;
    const ROUND_LOCK_PERIOD_SECS = 60n * 60n; // 1 hour

    let deployer: Deployer;
    let networkHelpers: NetworkHelpers;
    let viem: Awaited<ReturnType<typeof network.create>>['viem'];
    let accounts: WalletClients;

    beforeEach(async () => {
        const connection = await network.create();
        viem = connection.viem;
        networkHelpers = connection.networkHelpers;
        deployer = await Deployer.default(viem);
        accounts = await viem.getWalletClients();
    });

    async function execGovernedCall(
        contracts: Awaited<ReturnType<typeof initContracts>>,
        target: Address,
        callData: `0x${string}`,
    ) {
        const changer = await deployer.deploy('MockCallChange', [target, callData]);
        await contracts.governor.execute(changer);
    }

    async function fundAndDeposit(
        contracts: Awaited<ReturnType<typeof initContracts>>,
        owner: WalletClient,
        stake: bigint,
    ) {
        const ownerAddr = owner.account!.address;
        await contracts.governor.mint(contracts.token.address, ownerAddr, stake);
        await contracts.token.write.approve([contracts.staking.address, stake], {
            account: owner.account!,
        });
        await contracts.staking.write.deposit([stake, ownerAddr], {
            account: owner.account!,
        });
    }

    async function setupBase(maxOraclesPerRound = 3n, maxSubscribed = 4n) {
        const contracts = await initContracts(
            deployer,
            accounts[GOVERNOR_OWNER_INDEX],
            10n,
            INITIAL_MIN_STAKE,
        );
        const coinPair = await initCoinpair(
            deployer,
            COINPAIR_NAME,
            contracts.governor,
            contracts.token,
            contracts.oracleMgr,
            contracts.registry,
            [accounts[GOVERNOR_OWNER_INDEX].account!.address],
            maxOraclesPerRound,
            maxSubscribed,
            ROUND_LOCK_PERIOD_SECS,
        );
        return { contracts, coinPair };
    }

    it('updates minCPSubscriptionStake and maxEligibleOracles via governance only', async () => {
        const { contracts } = await setupBase();
        const newMinStake = 50_000_000_000n;

        await viem.assertions.revertWith(
            contracts.oracleMgr.write.setMinCPSubscriptionStake([newMinStake], {
                account: accounts[1].account!,
            }),
            'not_authorized_changer',
        );
        await viem.assertions.revertWith(
            contracts.oracleMgr.write.setMaxEligibleOracles([20n], {
                account: accounts[1].account!,
            }),
            'not_authorized_changer',
        );

        await viem.assertions.revertWith(
            execGovernedCall(
                contracts,
                contracts.oracleMgr.address,
                encodeFunctionData({
                    abi: contracts.oracleMgr.abi,
                    functionName: 'setMinCPSubscriptionStake',
                    args: [0n],
                }),
            ),
            'The minimum coin pair subscription stake amount cannot be zero',
        );

        await viem.assertions.revertWith(
            execGovernedCall(
                contracts,
                contracts.oracleMgr.address,
                encodeFunctionData({
                    abi: contracts.oracleMgr.abi,
                    functionName: 'setMaxEligibleOracles',
                    args: [0n],
                }),
            ),
            'The maximum eligible oracles must be >0',
        );

        await execGovernedCall(
            contracts,
            contracts.oracleMgr.address,
            encodeFunctionData({
                abi: contracts.oracleMgr.abi,
                functionName: 'setMinCPSubscriptionStake',
                args: [newMinStake],
            }),
        );
        await execGovernedCall(
            contracts,
            contracts.oracleMgr.address,
            encodeFunctionData({
                abi: contracts.oracleMgr.abi,
                functionName: 'setMaxEligibleOracles',
                args: [20n],
            }),
        );

        expect(await contracts.oracleMgr.read.getMinCPSubscriptionStake()).to.eq(newMinStake);
        expect(await contracts.oracleMgr.read.getMaxEligibleOracles()).to.eq(20n);
    });

    it('updates maxSubscribedOraclesPerRound and maxOraclesPerRound on RoundManager via governance only', async () => {
        const { contracts, coinPair } = await setupBase(5n, 10n);

        await viem.assertions.revertWith(
            coinPair.write.setMaxSubscribedOraclesPerRound([4n], {
                account: accounts[1].account!,
            }),
            'not_authorized_changer',
        );
        await viem.assertions.revertWith(
            coinPair.write.setMaxOraclesPerRound([3n], {
                account: accounts[1].account!,
            }),
            'not_authorized_changer',
        );

        await viem.assertions.revertWith(
            execGovernedCall(
                contracts,
                coinPair.address,
                encodeFunctionData({
                    abi: coinPair.abi,
                    functionName: 'setMaxSubscribedOraclesPerRound',
                    args: [0n],
                }),
            ),
            'The maximum subscribed oracles per round must be >0',
        );
        await viem.assertions.revertWith(
            execGovernedCall(
                contracts,
                coinPair.address,
                encodeFunctionData({
                    abi: coinPair.abi,
                    functionName: 'setMaxOraclesPerRound',
                    args: [0n],
                }),
            ),
            'The maximum oracles per round must be >0',
        );

        await execGovernedCall(
            contracts,
            coinPair.address,
            encodeFunctionData({
                abi: coinPair.abi,
                functionName: 'setMaxSubscribedOraclesPerRound',
                args: [4n],
            }),
        );
        await execGovernedCall(
            contracts,
            coinPair.address,
            encodeFunctionData({
                abi: coinPair.abi,
                functionName: 'setMaxOraclesPerRound',
                args: [3n],
            }),
        );

        expect(await coinPair.read.getMaxSubscribedOraclesPerRound()).to.eq(4n);
        expect(await coinPair.read.maxOraclesPerRound()).to.eq(3n);

        // CoinPairPrice local minOraclesPerRound override (0 restores Registry fallback)
        const registryMin = await coinPair.read.getMinOraclesPerRound();
        await viem.assertions.revertWith(
            coinPair.write.setMinOraclesPerRound([5n], { account: accounts[1].account! }),
            'not_authorized_changer',
        );
        await execGovernedCall(
            contracts,
            coinPair.address,
            encodeFunctionData({
                abi: coinPair.abi,
                functionName: 'setMinOraclesPerRound',
                args: [5n],
            }),
        );
        expect(await coinPair.read.getMinOraclesPerRound()).to.eq(5n);
        await execGovernedCall(
            contracts,
            coinPair.address,
            encodeFunctionData({
                abi: coinPair.abi,
                functionName: 'setMinOraclesPerRound',
                args: [0n],
            }),
        );
        expect(await coinPair.read.getMinOraclesPerRound()).to.eq(registryMin);
    });

    it('enforces min stake and global top-N eviction even when all top-N oracles are in an active round', async () => {
        const { contracts, coinPair } = await setupBase(3n, 3n);

        await execGovernedCall(
            contracts,
            contracts.oracleMgr.address,
            encodeFunctionData({
                abi: contracts.oracleMgr.abi,
                functionName: 'setMaxEligibleOracles',
                args: [3n],
            }),
        );

        // Register and subscribe 3 oracles (fills both global top-3 and active round of 3)
        const stakes = [10_000_000_000n, 20_000_000_000n, 30_000_000_000n];
        const oracles: OracleDefinition[] = [];
        for (let i = 0; i < 3; i++) {
            const owner = accounts[3 + i];
            const signer = accounts[13 + i];
            await fundAndDeposit(contracts, owner, stakes[i]);
            await contracts.staking.write.registerOracle(
                [signer.account!.address, `oracle-${i}.io`],
                { account: owner.account! },
            );
            await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
                account: owner.account!,
            });
            oracles.push({
                owner,
                signer,
                address: signer.account!.address,
                name: `oracle-${i}.io`,
            });
        }

        // Start active round with all 3 selected
        await coinPair.write.switchRound({ account: accounts[1].account! });
        expect(await coinPair.read.isOracleInCurrentRound([oracles[0].owner.account!.address])).to
            .be.true;
        expect(await contracts.oracleMgr.read.getMinEligibleOracleStake()).to.eq(stakes[0]);

        // 4th oracle with stake == lowest active (10B) cannot displace
        const challengerLow = accounts[6];
        const challengerLowSigner = accounts[16];
        await fundAndDeposit(contracts, challengerLow, stakes[0]);
        await viem.assertions.revertWith(
            contracts.staking.write.registerOracle(
                [challengerLowSigner.account!.address, 'challenger-low.io'],
                { account: challengerLow.account! },
            ),
            'Not enough stake to register',
        );

        // 4th oracle with higher stake (25B) CAN register even though all 3 are in an active round
        const challengerHigh = accounts[7];
        const challengerHighSigner = accounts[17];
        await fundAndDeposit(contracts, challengerHigh, 25_000_000_000n);
        await contracts.staking.write.registerOracle(
            [challengerHighSigner.account!.address, 'challenger-high.io'],
            { account: challengerHigh.account! },
        );

        const evictedOwner = oracles[0].owner.account!.address;
        expect(await contracts.oracleMgr.read.isEligibleOracle([evictedOwner])).to.be.false;
        expect(await contracts.oracleMgr.read.isEligibleOracle([challengerHigh.account!.address]))
            .to.be.true;
        expect(await contracts.oracleMgr.read.getEligibleOraclesLen()).to.eq(3n);
        expect(await contracts.oracleMgr.read.getMinEligibleOracleStake()).to.eq(stakes[1]);
        expect(await coinPair.read.isSubscribed([evictedOwner])).to.be.false;

        // Evicted oracle's identity remains valid during the active round so it can still sign/publish
        expect(
            getAddress(await contracts.oracleMgr.read.getOracleOwner([oracles[0].address])),
        ).to.eq(getAddress(evictedOwner));
        expect(getAddress(await contracts.oracleMgr.read.getOracleAddress([evictedOwner]))).to.eq(
            getAddress(oracles[0].address),
        );

        // Active round continues publishing cleanly using all 3 selected oracles (including evicted)
        await publishPrice(coinPair, COINPAIR_NAME, 50_000n * 10n ** 18n, oracles, oracles[0]);

        // Evicted oracle cannot re-subscribe while not eligible
        await viem.assertions.revertWith(
            contracts.staking.write.subscribeToCoinPair([COINPAIR], {
                account: oracles[0].owner.account!,
            }),
            'Oracle not eligible',
        );

        // New oracle can subscribe to the coinpair (takes the freed slot)
        await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
            account: challengerHigh.account!,
        });
        expect(await coinPair.read.isSubscribed([challengerHigh.account!.address])).to.be.true;

        // Cannot removeOracle before round switches
        await viem.assertions.revertWith(
            contracts.staking.write.removeOracle({
                account: oracles[0].owner.account!,
            }),
            'Not ready to remove',
        );

        // Advance to next round: evicted oracle leaves active round, challenger enters
        await mineUntilNextRound(networkHelpers, viem, coinPair);
        await coinPair.write.switchRound({ account: accounts[1].account! });

        expect(await coinPair.read.isOracleInCurrentRound([evictedOwner])).to.be.false;
        expect(await coinPair.read.isOracleInCurrentRound([challengerHigh.account!.address])).to.be
            .true;

        // Owner can now cleanly remove its identity from registeredOracles
        await contracts.staking.write.removeOracle({
            account: oracles[0].owner.account!,
        });
        expect(await contracts.oracleMgr.read.isOracleRegistered([evictedOwner])).to.be.false;
        expect(await contracts.oracleMgr.read.getRegisteredOraclesLen()).to.eq(3n);
        expect(await contracts.oracleMgr.read.getEligibleOraclesLen()).to.eq(3n);
    });

    it('protects newly registered unsubscribed oracle during 1-day grace period, then evicts it once expired', async () => {
        const { contracts } = await setupBase(3n, 3n);

        expect(await contracts.oracleMgr.read.getMinEligibleOracleStake()).to.eq(0n);

        await execGovernedCall(
            contracts,
            contracts.oracleMgr.address,
            encodeFunctionData({
                abi: contracts.oracleMgr.abi,
                functionName: 'setMaxEligibleOracles',
                args: [3n],
            }),
        );

        // Two subscribed oracles with moderate stake
        const sub1 = accounts[3];
        const sub2 = accounts[4];
        await fundAndDeposit(contracts, sub1, 20_000_000_000n);
        await fundAndDeposit(contracts, sub2, 30_000_000_000n);
        await contracts.staking.write.registerOracle([accounts[13].account!.address, 'sub1.io'], {
            account: sub1.account!,
        });
        await contracts.staking.write.registerOracle([accounts[14].account!.address, 'sub2.io'], {
            account: sub2.account!,
        });
        await contracts.staking.write.subscribeToCoinPair([COINPAIR], { account: sub1.account! });
        await contracts.staking.write.subscribeToCoinPair([COINPAIR], { account: sub2.account! });

        // Third oracle has much higher stake (100B) and just registered (not yet subscribed)
        const idleWhale = accounts[5];
        await fundAndDeposit(contracts, idleWhale, 100_000_000_000n);
        await contracts.staking.write.registerOracle(
            [accounts[15].account!.address, 'idle-whale.io'],
            { account: idleWhale.account! },
        );

        // During the 1-day grace period, a lower-stake newcomer (10B) cannot displace the idle whale
        const newcomer = accounts[6];
        await fundAndDeposit(contracts, newcomer, INITIAL_MIN_STAKE);
        await viem.assertions.revertWith(
            contracts.staking.write.registerOracle([accounts[16].account!.address, 'newcomer.io'], {
                account: newcomer.account!,
            }),
            'Not enough stake to register',
        );

        // After the 1-day grace period elapses without subscribing, the lower-stake newcomer displaces it
        const gracePeriod = await contracts.oracleMgr.read.REGISTRATION_GRACE_PERIOD();
        expect(gracePeriod).to.eq(24n * 60n * 60n);
        await increaseTime(networkHelpers, gracePeriod);

        await contracts.staking.write.registerOracle(
            [accounts[16].account!.address, 'newcomer.io'],
            { account: newcomer.account! },
        );

        expect(await contracts.oracleMgr.read.isEligibleOracle([idleWhale.account!.address])).to.be
            .false;
        expect(await contracts.oracleMgr.read.isEligibleOracle([newcomer.account!.address])).to.be
            .true;
        expect(await contracts.oracleMgr.read.isEligibleOracle([sub1.account!.address])).to.be.true;
        expect(await contracts.oracleMgr.read.isEligibleOracle([sub2.account!.address])).to.be.true;
        expect(await contracts.oracleMgr.read.getEligibleOraclesLen()).to.eq(3n);
    });

    it('allows an evicted oracle to re-enter eligibleOracles mid-round after topping up stake', async () => {
        const { contracts, coinPair } = await setupBase(3n, 3n);

        await execGovernedCall(
            contracts,
            contracts.oracleMgr.address,
            encodeFunctionData({
                abi: contracts.oracleMgr.abi,
                functionName: 'setMaxEligibleOracles',
                args: [3n],
            }),
        );

        const stakes = [10_000_000_000n, 20_000_000_000n, 30_000_000_000n];
        const owners: WalletClient[] = [];
        const signers: WalletClient[] = [];
        for (let i = 0; i < 3; i++) {
            const owner = accounts[3 + i];
            const signer = accounts[13 + i];
            await fundAndDeposit(contracts, owner, stakes[i]);
            await contracts.staking.write.registerOracle(
                [signer.account!.address, `oracle-${i}.io`],
                { account: owner.account! },
            );
            await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
                account: owner.account!,
            });
            owners.push(owner);
            signers.push(signer);
        }

        await coinPair.write.switchRound({ account: accounts[1].account! });

        // Challenger (25B) evicts oracle 0 (10B) from eligibleOracles
        const challenger = accounts[6];
        await fundAndDeposit(contracts, challenger, 25_000_000_000n);
        await contracts.staking.write.registerOracle(
            [accounts[16].account!.address, 'challenger.io'],
            { account: challenger.account! },
        );
        await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
            account: challenger.account!,
        });

        const evictedOwner = owners[0].account!.address;
        expect(await contracts.oracleMgr.read.isEligibleOracle([evictedOwner])).to.be.false;

        // Oracle 0 tops up stake to 50B while still in the active round and re-registers via Staking.registerOracle
        await fundAndDeposit(contracts, owners[0], 40_000_000_000n);
        await contracts.staking.write.registerOracle(
            [signers[0].account!.address, 'oracle-0-back.io'],
            { account: owners[0].account! },
        );

        // Oracle 0 is eligible again, oracle 1 (20B) was evicted from eligibleOracles
        expect(await contracts.oracleMgr.read.isEligibleOracle([evictedOwner])).to.be.true;
        expect(await contracts.oracleMgr.read.isEligibleOracle([owners[1].account!.address])).to.be
            .false;
        expect(await contracts.oracleMgr.read.getEligibleOraclesLen()).to.eq(3n);

        // Oracle 0 can subscribe again
        await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
            account: owners[0].account!,
        });
        expect(await coinPair.read.isSubscribed([evictedOwner])).to.be.true;
    });

    it('initializes eligibleOracles explicitly via setEligibleOracles through governance', async () => {
        const { contracts } = await setupBase(3n, 3n);

        await fundAndDeposit(contracts, accounts[3], 20_000_000_000n);
        await fundAndDeposit(contracts, accounts[4], 30_000_000_000n);
        await contracts.staking.write.registerOracle(
            [accounts[13].account!.address, 'oracle-a.io'],
            { account: accounts[3].account! },
        );
        await contracts.staking.write.registerOracle(
            [accounts[14].account!.address, 'oracle-b.io'],
            { account: accounts[4].account! },
        );

        await execGovernedCall(
            contracts,
            contracts.oracleMgr.address,
            encodeFunctionData({
                abi: contracts.oracleMgr.abi,
                functionName: 'setMaxEligibleOracles',
                args: [2n],
            }),
        );
        await execGovernedCall(
            contracts,
            contracts.oracleMgr.address,
            encodeFunctionData({
                abi: contracts.oracleMgr.abi,
                functionName: 'setEligibleOracles',
                args: [[accounts[3].account!.address]],
            }),
        );

        expect(await contracts.oracleMgr.read.getEligibleOraclesLen()).to.eq(1n);
        expect(await contracts.oracleMgr.read.isEligibleOracle([accounts[3].account!.address])).to
            .be.true;
        expect(await contracts.oracleMgr.read.isEligibleOracle([accounts[4].account!.address])).to
            .be.false;
    });
});
