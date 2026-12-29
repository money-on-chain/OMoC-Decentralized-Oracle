import { expect } from 'chai';
import { network } from 'hardhat';
import {
    encodeCoinPair,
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

type OracleAccount = {
    owner: WalletClient;
    signer: WalletClient;
    def: OracleDefinition;
};

describe('CoinPairPrice - quorum toggle withdrawal protection', function () {
    const GOVERNOR_OWNER_INDEX = 0;
    const OWNER_START_INDEX = 2;
    const COINPAIR_NAME = 'RIFUSD';
    const COINPAIR = encodeCoinPair(COINPAIR_NAME);
    const MIN_SUBSCRIPTION_STAKE = 10_000_000_000n;
    const MAX_ORACLES_PER_ROUND = 10n;
    const MAX_SUBSCRIBED_ORACLES_PER_ROUND = 20n;
    const ROUND_LOCK_PERIOD_SECS = 30n * 24n * 60n * 60n; // 30 days
    const HONEST_ORACLES_COUNT = 9;
    const JOIN_LOCK_ERROR = 'Cannot leave current round before join lock expires';

    let deployer: Deployer;
    let networkHelpers: NetworkHelpers;
    let viem: Awaited<ReturnType<typeof network.create>>['viem'];
    let accounts: WalletClients;

    async function setupOracle(
        contracts: Awaited<ReturnType<typeof initContracts>>,
        ownerIndex: number,
        signerIndex: number,
        name: string,
        stake: bigint,
    ): Promise<OracleAccount> {
        const owner = accounts[ownerIndex];
        const signer = accounts[signerIndex];
        const ownerAddr = owner.account!.address;
        const signerAddr = signer.account!.address;

        await contracts.governor.mint(contracts.token.address, ownerAddr, stake);
        await contracts.token.write.approve([contracts.staking.address, stake], {
            account: owner.account!,
        });
        await contracts.staking.write.deposit([stake, ownerAddr], {
            account: owner.account!,
        });
        await contracts.staking.write.registerOracle([signerAddr, name], {
            account: owner.account!,
        });

        return {
            owner,
            signer,
            def: {
                owner,
                signer,
                address: signerAddr,
                name,
            },
        };
    }

    async function buildActiveRound(honestCount: number) {
        const contracts = await initContracts(
            deployer,
            accounts[GOVERNOR_OWNER_INDEX],
            10n,
            MIN_SUBSCRIPTION_STAKE,
        );
        const coinPairPrice = await initCoinpair(
            deployer,
            COINPAIR_NAME,
            contracts.governor,
            contracts.token,
            contracts.oracleMgr,
            contracts.registry,
            [accounts[GOVERNOR_OWNER_INDEX].account!.address],
            MAX_ORACLES_PER_ROUND,
            MAX_SUBSCRIBED_ORACLES_PER_ROUND,
            ROUND_LOCK_PERIOD_SECS,
        );

        const honestOracles: OracleAccount[] = [];
        for (let i = 0; i < honestCount; i += 1) {
            const oracle = await setupOracle(
                contracts,
                OWNER_START_INDEX + i,
                OWNER_START_INDEX + 20 + i,
                `HONEST-${i}`,
                MIN_SUBSCRIPTION_STAKE + 1_000n,
            );
            await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
                account: oracle.owner.account!,
            });
            honestOracles.push(oracle);
        }

        await coinPairPrice.write.switchRound();

        return { contracts, coinPairPrice, honestOracles };
    }

    beforeEach(async function () {
        ({ viem, networkHelpers } = await network.create());
        deployer = await Deployer.default(viem);
        accounts = await viem.getWalletClients();
    });

    it('blocks subscribe-and-withdraw quorum toggle until MIN_JOIN_LOCK_BLOCKS elapse', async function () {
        const { contracts, coinPairPrice, honestOracles } =
            await buildActiveRound(HONEST_ORACLES_COUNT);
        const minJoinLockBlocks = await coinPairPrice.read.MIN_JOIN_LOCK_BLOCKS();
        expect(minJoinLockBlocks).to.equal(2880n);

        // Baseline: 9 selected oracles publish with 5 signatures
        await publishPrice(
            coinPairPrice,
            COINPAIR_NAME,
            10n ** 18n,
            honestOracles.slice(0, 5).map((o) => o.def),
        );

        const attacker = await setupOracle(
            contracts,
            OWNER_START_INDEX + 12,
            OWNER_START_INDEX + 32,
            'ATTACKER',
            MIN_SUBSCRIPTION_STAKE + 100n,
        );

        // Attacker joins the running round: 9 -> 10
        await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
            account: attacker.owner.account!,
        });
        expect((await coinPairPrice.read.getRoundInfo())[4].length).to.equal(10);

        // A 5-signature publication now fails the quorum check (5 > 10/2 is false)
        await viem.assertions.revertWith(
            publishPrice(
                coinPairPrice,
                COINPAIR_NAME,
                10n ** 18n,
                honestOracles.slice(0, 5).map((o) => o.def),
            ),
            'Valid signatures count must exceed 50% of active oracles',
        );

        // Attacker cannot immediately withdraw below minimum stake to toggle back 10 -> 9
        await viem.assertions.revertWith(
            contracts.staking.write.withdraw([101n], {
                account: attacker.owner.account!,
            }),
            JOIN_LOCK_ERROR,
        );
        expect((await coinPairPrice.read.getRoundInfo())[4].length).to.equal(10);
        expect(
            await coinPairPrice.read.isOracleInCurrentRound([attacker.owner.account!.address]),
        ).to.equal(true);

        // Honest nodes see 10 selected oracles and publish with 6 signatures
        await publishPrice(
            coinPairPrice,
            COINPAIR_NAME,
            10n ** 18n,
            honestOracles.slice(0, 6).map((o) => o.def),
        );

        // Even after a publication, attacker remains locked until MIN_JOIN_LOCK_BLOCKS elapse
        await networkHelpers.mine(Number(minJoinLockBlocks) - 3, { interval: 1 });
        await viem.assertions.revertWith(
            contracts.staking.write.withdraw([101n], {
                account: attacker.owner.account!,
            }),
            JOIN_LOCK_ERROR,
        );

        // Once MIN_JOIN_LOCK_BLOCKS have elapsed (still well before round end), withdraw succeeds
        await networkHelpers.mine(2, { interval: 1 });
        await contracts.staking.write.withdraw([101n], {
            account: attacker.owner.account!,
        });
        expect((await coinPairPrice.read.getRoundInfo())[4].length).to.equal(9);
        expect(
            await coinPairPrice.read.isOracleInCurrentRound([attacker.owner.account!.address]),
        ).to.equal(false);
    });

    it('blocks two-account replacement bypass before MIN_JOIN_LOCK_BLOCKS elapse', async function () {
        const { contracts, coinPairPrice, honestOracles } =
            await buildActiveRound(HONEST_ORACLES_COUNT);

        await publishPrice(
            coinPairPrice,
            COINPAIR_NAME,
            10n ** 18n,
            honestOracles.slice(0, 5).map((o) => o.def),
        );

        const attacker1 = await setupOracle(
            contracts,
            OWNER_START_INDEX + 12,
            OWNER_START_INDEX + 32,
            'ATTACKER-1',
            MIN_SUBSCRIPTION_STAKE + 100n,
        );
        const attacker2 = await setupOracle(
            contracts,
            OWNER_START_INDEX + 13,
            OWNER_START_INDEX + 33,
            'ATTACKER-2',
            MIN_SUBSCRIPTION_STAKE + 100n,
        );

        // attacker1 takes slot 10 (9 -> 10); attacker2 queues in subscribedOracles
        await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
            account: attacker1.owner.account!,
        });
        await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
            account: attacker2.owner.account!,
        });
        expect((await coinPairPrice.read.getRoundInfo())[4].length).to.equal(10);

        // attacker1 cannot exit mid-round even with attacker2 queued as a replacement
        await viem.assertions.revertWith(
            contracts.staking.write.withdraw([101n], {
                account: attacker1.owner.account!,
            }),
            JOIN_LOCK_ERROR,
        );
        expect((await coinPairPrice.read.getRoundInfo())[4].length).to.equal(10);
        expect(
            await coinPairPrice.read.isOracleInCurrentRound([attacker1.owner.account!.address]),
        ).to.equal(true);
    });

    it('blocks dust-withdrawal ping-pong swaps between two accounts in a full round', async function () {
        const { contracts, coinPairPrice } = await buildActiveRound(HONEST_ORACLES_COUNT);

        // Attacker A joins and is selected via switchRound (full 10/10 round)
        const attackerA = await setupOracle(
            contracts,
            OWNER_START_INDEX + 12,
            OWNER_START_INDEX + 32,
            'ATTACKER-A',
            MIN_SUBSCRIPTION_STAKE + 1000n,
        );
        await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
            account: attackerA.owner.account!,
        });
        await mineUntilNextRound(networkHelpers, viem, coinPairPrice);
        await coinPairPrice.write.switchRound();
        expect((await coinPairPrice.read.getRoundInfo())[4].length).to.equal(10);

        // Attacker B subscribes as unselected oracle with slightly lower stake than A
        const attackerB = await setupOracle(
            contracts,
            OWNER_START_INDEX + 13,
            OWNER_START_INDEX + 33,
            'ATTACKER-B',
            MIN_SUBSCRIPTION_STAKE + 999n,
        );
        await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
            account: attackerB.owner.account!,
        });
        expect(
            await coinPairPrice.read.isOracleInCurrentRound([attackerB.owner.account!.address]),
        ).to.equal(false);

        // First swap: A (selected at switchRound, joinedBlock == 0) withdraws 2 wei -> B replaces A
        await contracts.staking.write.withdraw([2n], {
            account: attackerA.owner.account!,
        });
        expect(
            await coinPairPrice.read.isOracleInCurrentRound([attackerA.owner.account!.address]),
        ).to.equal(false);
        expect(
            await coinPairPrice.read.isOracleInCurrentRound([attackerB.owner.account!.address]),
        ).to.equal(true);

        // Second swap (ping-pong back to A): B entered mid-round and is locked for MIN_JOIN_LOCK_BLOCKS
        await viem.assertions.revertWith(
            contracts.staking.write.withdraw([2n], {
                account: attackerB.owner.account!,
            }),
            JOIN_LOCK_ERROR,
        );
        expect(
            await coinPairPrice.read.isOracleInCurrentRound([attackerB.owner.account!.address]),
        ).to.equal(true);
    });

    it('allows withdrawing excess stake above minimum before join lock expires', async function () {
        const { contracts, coinPairPrice } = await buildActiveRound(HONEST_ORACLES_COUNT);

        const newOracle = await setupOracle(
            contracts,
            OWNER_START_INDEX + 12,
            OWNER_START_INDEX + 32,
            'HONEST-NEW',
            MIN_SUBSCRIPTION_STAKE + 500n,
        );
        await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
            account: newOracle.owner.account!,
        });

        await contracts.staking.write.withdraw([200n], {
            account: newOracle.owner.account!,
        });
        expect(
            await coinPairPrice.read.isOracleInCurrentRound([newOracle.owner.account!.address]),
        ).to.equal(true);
    });

    it('allows withdrawing below minimum once the round is ready to switch', async function () {
        const { contracts, coinPairPrice } = await buildActiveRound(HONEST_ORACLES_COUNT);

        const newOracle = await setupOracle(
            contracts,
            OWNER_START_INDEX + 12,
            OWNER_START_INDEX + 32,
            'HONEST-NEW',
            MIN_SUBSCRIPTION_STAKE + 100n,
        );
        await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
            account: newOracle.owner.account!,
        });

        await mineUntilNextRound(networkHelpers, viem, coinPairPrice);

        await contracts.staking.write.withdraw([101n], {
            account: newOracle.owner.account!,
        });
        expect(
            await coinPairPrice.read.isOracleInCurrentRound([newOracle.owner.account!.address]),
        ).to.equal(false);
    });

    it('allows withdrawing below minimum during bootstrap when selected count is below minOraclesPerRound', async function () {
        // minOraclesPerRound defaults to 3 in initContracts; start active round with 1 oracle
        const { contracts, coinPairPrice } = await buildActiveRound(1);

        // Second oracle subscribes mid-round during bootstrap (length becomes 2 < 3)
        const bootstrapOracle = await setupOracle(
            contracts,
            OWNER_START_INDEX + 12,
            OWNER_START_INDEX + 32,
            'BOOTSTRAP-2',
            MIN_SUBSCRIPTION_STAKE + 100n,
        );
        await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
            account: bootstrapOracle.owner.account!,
        });
        expect((await coinPairPrice.read.getRoundInfo())[4].length).to.equal(2);

        // Even before join lock expires and while round is locked, bootstrap allows exit
        await contracts.staking.write.withdraw([101n], {
            account: bootstrapOracle.owner.account!,
        });
        expect(
            await coinPairPrice.read.isOracleInCurrentRound([
                bootstrapOracle.owner.account!.address,
            ]),
        ).to.equal(false);
    });

    it('clears join lock across switchRound so selected oracles are not blocked in the new round', async function () {
        const { contracts, coinPairPrice } = await buildActiveRound(HONEST_ORACLES_COUNT);

        const newOracle = await setupOracle(
            contracts,
            OWNER_START_INDEX + 12,
            OWNER_START_INDEX + 32,
            'HONEST-NEW',
            MIN_SUBSCRIPTION_STAKE + 100n,
        );
        await contracts.staking.write.subscribeToCoinPair([COINPAIR], {
            account: newOracle.owner.account!,
        });

        // Round switches before MIN_JOIN_LOCK_BLOCKS elapse
        await mineUntilNextRound(networkHelpers, viem, coinPairPrice);
        await coinPairPrice.write.switchRound();

        // In the new round, the oracle entered via switchRound and is not locked by the previous round's subscribe
        await contracts.staking.write.withdraw([101n], {
            account: newOracle.owner.account!,
        });
        expect(
            await coinPairPrice.read.isOracleInCurrentRound([newOracle.owner.account!.address]),
        ).to.equal(false);
    });
});
