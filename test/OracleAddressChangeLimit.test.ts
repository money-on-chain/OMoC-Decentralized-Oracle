import { expect } from 'chai';
import { network } from 'hardhat';
import { encodeFunctionData } from 'viem';
import {
    ADDRESS_ZERO,
    addressFromNumber,
    encodeCoinPair,
    initCoinpair,
    initContracts,
} from '../src/helpers.js';
import {
    assertSameAddress,
    Deployer,
    type NetworkHelpers,
    type WalletClient,
    type WalletClients,
} from 'ts-test-helpers';

describe('OracleManager - setOracleAddress rate limit', function () {
    const GOVERNOR_OWNER_INDEX = 0;
    const ORACLE_A_OWNER_INDEX = 2;
    const ORACLE_B_OWNER_INDEX = 3;
    const MIN_SUBSCRIPTION_STAKE = 10_000_000_000n;
    const MAX_CHANGES = 3n;
    const WINDOW_SECS = 30n * 24n * 60n * 60n; // 30 days
    const LIMIT_ERROR = 'Oracle address change limit reached';

    let deployer: Deployer;
    let networkHelpers: NetworkHelpers;
    let viem: Awaited<ReturnType<typeof network.create>>['viem'];
    let accounts: WalletClients;

    async function setupOracle(
        contracts: Awaited<ReturnType<typeof initContracts>>,
        owner: WalletClient,
        signerAddr: `0x${string}`,
        name: string,
        stake: bigint = MIN_SUBSCRIPTION_STAKE,
    ) {
        const ownerAddr = owner.account!.address;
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
    }

    beforeEach(async function () {
        ({ viem, networkHelpers } = await network.create());
        deployer = await Deployer.default(viem);
        accounts = await viem.getWalletClients();
    });

    it('exposes the expected rate-limit constants', async function () {
        const contracts = await initContracts(
            deployer,
            accounts[GOVERNOR_OWNER_INDEX],
            10n,
            MIN_SUBSCRIPTION_STAKE,
        );

        expect(await contracts.oracleMgr.read.MAX_ORACLE_ADDRESS_CHANGES()).to.equal(MAX_CHANGES);
        expect(await contracts.oracleMgr.read.ORACLE_ADDRESS_CHANGE_WINDOW()).to.equal(WINDOW_SECS);
    });

    it('allows up to 3 oracle address changes in 30 days and reverts on the 4th', async function () {
        const contracts = await initContracts(
            deployer,
            accounts[GOVERNOR_OWNER_INDEX],
            10n,
            MIN_SUBSCRIPTION_STAKE,
        );
        const owner = accounts[ORACLE_A_OWNER_INDEX];
        const ownerAddr = owner.account!.address;

        await setupOracle(contracts, owner, addressFromNumber(100), 'ORACLE-A');

        const [initialStart, initialCount] =
            await contracts.oracleMgr.read.getOracleAddressChangeInfo([ownerAddr]);
        expect(initialStart).to.equal(0n);
        expect(initialCount).to.equal(0n);

        // Changes 1, 2, 3 succeed
        for (let i = 1; i <= 3; i += 1) {
            const nextAddr = addressFromNumber(100 + i);
            await contracts.staking.write.setOracleAddress([nextAddr], {
                account: owner.account!,
            });
            assertSameAddress(
                await contracts.oracleMgr.read.getOracleAddress([ownerAddr]),
                nextAddr,
            );

            const [windowStart, count] = await contracts.oracleMgr.read.getOracleAddressChangeInfo([
                ownerAddr,
            ]);
            expect(windowStart > 0n).to.equal(true);
            expect(count).to.equal(BigInt(i));
        }

        // 4th change within the 30-day window reverts
        await viem.assertions.revertWith(
            contracts.staking.write.setOracleAddress([addressFromNumber(104)], {
                account: owner.account!,
            }),
            LIMIT_ERROR,
        );

        // Still reverted just before the 30-day window expires
        await networkHelpers.time.increase(Number(WINDOW_SECS) - 60);
        await viem.assertions.revertWith(
            contracts.staking.write.setOracleAddress([addressFromNumber(104)], {
                account: owner.account!,
            }),
            LIMIT_ERROR,
        );
    });

    it('resets the allowance after 30 days have elapsed', async function () {
        const contracts = await initContracts(
            deployer,
            accounts[GOVERNOR_OWNER_INDEX],
            10n,
            MIN_SUBSCRIPTION_STAKE,
        );
        const owner = accounts[ORACLE_A_OWNER_INDEX];
        const ownerAddr = owner.account!.address;

        await setupOracle(contracts, owner, addressFromNumber(200), 'ORACLE-A');

        // Exhaust the 3 changes in the first window
        for (let i = 1; i <= 3; i += 1) {
            await contracts.staking.write.setOracleAddress([addressFromNumber(200 + i)], {
                account: owner.account!,
            });
        }
        const [firstWindowStart] = await contracts.oracleMgr.read.getOracleAddressChangeInfo([
            ownerAddr,
        ]);

        // Advance past the 30-day window
        await networkHelpers.time.increase(Number(WINDOW_SECS) + 1);

        // 3 new changes succeed in the new window
        for (let i = 1; i <= 3; i += 1) {
            const nextAddr = addressFromNumber(300 + i);
            await contracts.staking.write.setOracleAddress([nextAddr], {
                account: owner.account!,
            });
            assertSameAddress(
                await contracts.oracleMgr.read.getOracleAddress([ownerAddr]),
                nextAddr,
            );
            const [windowStart, count] = await contracts.oracleMgr.read.getOracleAddressChangeInfo([
                ownerAddr,
            ]);
            expect(windowStart >= firstWindowStart + WINDOW_SECS).to.equal(true);
            expect(count).to.equal(BigInt(i));
        }

        // 4th change in the new window reverts
        await viem.assertions.revertWith(
            contracts.staking.write.setOracleAddress([addressFromNumber(304)], {
                account: owner.account!,
            }),
            LIMIT_ERROR,
        );
    });

    it('rejects setting address(0) and does not consume quota on reverted calls', async function () {
        const contracts = await initContracts(
            deployer,
            accounts[GOVERNOR_OWNER_INDEX],
            10n,
            MIN_SUBSCRIPTION_STAKE,
        );
        const ownerA = accounts[ORACLE_A_OWNER_INDEX];
        const ownerB = accounts[ORACLE_B_OWNER_INDEX];
        const signerB = addressFromNumber(401);

        await setupOracle(contracts, ownerA, addressFromNumber(400), 'ORACLE-A');
        await setupOracle(contracts, ownerB, signerB, 'ORACLE-B');

        await viem.assertions.revertWith(
            contracts.staking.write.setOracleAddress([ADDRESS_ZERO], {
                account: ownerA.account!,
            }),
            'Oracle address cannot be 0x0',
        );

        await viem.assertions.revertWith(
            contracts.staking.write.setOracleAddress([signerB], {
                account: ownerA.account!,
            }),
            'Oracle already registered',
        );

        const [windowStart, count] = await contracts.oracleMgr.read.getOracleAddressChangeInfo([
            ownerA.account!.address,
        ]);
        expect(windowStart).to.equal(0n);
        expect(count).to.equal(0n);
    });

    it('tracks address change limits independently per oracle owner', async function () {
        const contracts = await initContracts(
            deployer,
            accounts[GOVERNOR_OWNER_INDEX],
            10n,
            MIN_SUBSCRIPTION_STAKE,
        );
        const ownerA = accounts[ORACLE_A_OWNER_INDEX];
        const ownerB = accounts[ORACLE_B_OWNER_INDEX];

        await setupOracle(contracts, ownerA, addressFromNumber(500), 'ORACLE-A');
        await setupOracle(contracts, ownerB, addressFromNumber(600), 'ORACLE-B');

        for (let i = 1; i <= 3; i += 1) {
            await contracts.staking.write.setOracleAddress([addressFromNumber(500 + i)], {
                account: ownerA.account!,
            });
        }

        await viem.assertions.revertWith(
            contracts.staking.write.setOracleAddress([addressFromNumber(504)], {
                account: ownerA.account!,
            }),
            LIMIT_ERROR,
        );

        // Oracle B can still change its address
        const nextB = addressFromNumber(601);
        await contracts.staking.write.setOracleAddress([nextB], {
            account: ownerB.account!,
        });
        assertSameAddress(
            await contracts.oracleMgr.read.getOracleAddress([ownerB.account!.address]),
            nextB,
        );
    });

    it('does not reset the 30-day window on removeOracle + registerOracle', async function () {
        const contracts = await initContracts(
            deployer,
            accounts[GOVERNOR_OWNER_INDEX],
            10n,
            MIN_SUBSCRIPTION_STAKE,
        );
        const owner = accounts[ORACLE_A_OWNER_INDEX];

        await setupOracle(contracts, owner, addressFromNumber(700), 'ORACLE-A');

        for (let i = 1; i <= 3; i += 1) {
            await contracts.staking.write.setOracleAddress([addressFromNumber(700 + i)], {
                account: owner.account!,
            });
        }

        // Remove and re-register outside any active round
        await contracts.staking.write.removeOracle({ account: owner.account! });
        await contracts.staking.write.registerOracle([addressFromNumber(710), 'ORACLE-A'], {
            account: owner.account!,
        });

        // setOracleAddress is still blocked within the same 30-day window
        await viem.assertions.revertWith(
            contracts.staking.write.setOracleAddress([addressFromNumber(711)], {
                account: owner.account!,
            }),
            LIMIT_ERROR,
        );
    });

    it('blocks evicted active-round oracle from rotating signer via registerOracle', async function () {
        const coinPairName = 'RIFUSD';
        const coinPair = encodeCoinPair(coinPairName);
        const contracts = await initContracts(
            deployer,
            accounts[GOVERNOR_OWNER_INDEX],
            10n,
            MIN_SUBSCRIPTION_STAKE,
        );
        const coinPairPrice = await initCoinpair(
            deployer,
            coinPairName,
            contracts.governor,
            contracts.token,
            contracts.oracleMgr,
            contracts.registry,
            [accounts[GOVERNOR_OWNER_INDEX].account!.address],
            10n,
            20n,
            WINDOW_SECS,
        );

        // Set maxEligibleOracles = 2 so a 3rd oracle with higher stake evicts the lowest-staked oracle
        const setMaxCallData = encodeFunctionData({
            abi: contracts.oracleMgr.abi,
            functionName: 'setMaxEligibleOracles',
            args: [2n],
        });
        const setMaxChanger = await deployer.deploy('MockCallChange', [
            contracts.oracleMgr.address,
            setMaxCallData,
        ]);
        await contracts.governor.execute(setMaxChanger);

        const ownerA = accounts[ORACLE_A_OWNER_INDEX];
        const ownerB = accounts[ORACLE_B_OWNER_INDEX];
        const ownerC = accounts[4];

        await setupOracle(
            contracts,
            ownerA,
            addressFromNumber(950),
            'ORACLE-A',
            MIN_SUBSCRIPTION_STAKE,
        );
        await setupOracle(
            contracts,
            ownerB,
            addressFromNumber(960),
            'ORACLE-B',
            MIN_SUBSCRIPTION_STAKE * 2n,
        );

        // Subscribe Oracle A so it enters the active round
        await contracts.staking.write.subscribeToCoinPair([coinPair], {
            account: ownerA.account!,
        });
        expect(await coinPairPrice.read.isOracleInCurrentRound([ownerA.account!.address])).to.equal(
            true,
        );

        // Exhaust Oracle A's 3 address changes
        for (let i = 1; i <= 3; i += 1) {
            await contracts.staking.write.setOracleAddress([addressFromNumber(950 + i)], {
                account: ownerA.account!,
            });
        }
        const currentSignerA = addressFromNumber(953);

        // Oracle C registers with higher stake, evicting Oracle A from eligibleOracles
        // while Oracle A remains selected in the active round
        await setupOracle(
            contracts,
            ownerC,
            addressFromNumber(970),
            'ORACLE-C',
            MIN_SUBSCRIPTION_STAKE * 3n,
        );
        expect(await contracts.oracleMgr.read.isEligibleOracle([ownerA.account!.address])).to.equal(
            false,
        );
        expect(await coinPairPrice.read.isOracleInCurrentRound([ownerA.account!.address])).to.equal(
            true,
        );

        // Oracle A tops up stake to outbid Oracle B and attempts to re-register with a NEW signer
        const topUp = MIN_SUBSCRIPTION_STAKE * 4n;
        await contracts.governor.mint(contracts.token.address, ownerA.account!.address, topUp);
        await contracts.token.write.approve([contracts.staking.address, topUp], {
            account: ownerA.account!,
        });
        await contracts.staking.write.deposit([topUp, ownerA.account!.address], {
            account: ownerA.account!,
        });

        await viem.assertions.revertWith(
            contracts.staking.write.registerOracle([addressFromNumber(954), 'ORACLE-A'], {
                account: ownerA.account!,
            }),
            LIMIT_ERROR,
        );

        // Re-registering with its existing signer is still allowed
        await contracts.staking.write.registerOracle([currentSignerA, 'ORACLE-A'], {
            account: ownerA.account!,
        });
        expect(await contracts.oracleMgr.read.isEligibleOracle([ownerA.account!.address])).to.equal(
            true,
        );
        assertSameAddress(
            await contracts.oracleMgr.read.getOracleAddress([ownerA.account!.address]),
            currentSignerA,
        );
    });

    it('allows governance (authorized changer) to bypass the rate limit without consuming quota', async function () {
        const contracts = await initContracts(
            deployer,
            accounts[GOVERNOR_OWNER_INDEX],
            10n,
            MIN_SUBSCRIPTION_STAKE,
        );
        const owner = accounts[ORACLE_A_OWNER_INDEX];
        const ownerAddr = owner.account!.address;

        await setupOracle(contracts, owner, addressFromNumber(800), 'ORACLE-A');

        // Exhaust the owner's 3 changes
        for (let i = 1; i <= 3; i += 1) {
            await contracts.staking.write.setOracleAddress([addressFromNumber(800 + i)], {
                account: owner.account!,
            });
        }

        // Owner is blocked
        await viem.assertions.revertWith(
            contracts.staking.write.setOracleAddress([addressFromNumber(804)], {
                account: owner.account!,
            }),
            LIMIT_ERROR,
        );

        // Authorized changer (governor) can still rotate the address in an emergency
        const govAddr = addressFromNumber(850);
        const callData = encodeFunctionData({
            abi: contracts.oracleMgr.abi,
            functionName: 'setOracleAddress',
            args: [ownerAddr, govAddr],
        });
        const changer = await deployer.deploy('MockCallChange', [
            contracts.oracleMgr.address,
            callData,
        ]);
        await contracts.governor.execute(changer);
        assertSameAddress(await contracts.oracleMgr.read.getOracleAddress([ownerAddr]), govAddr);
    });

    it('blocks repeated sandwich rotations by a selected oracle in an active round', async function () {
        const coinPairName = 'RIFUSD';
        const coinPair = encodeCoinPair(coinPairName);
        const contracts = await initContracts(
            deployer,
            accounts[GOVERNOR_OWNER_INDEX],
            10n,
            MIN_SUBSCRIPTION_STAKE,
        );
        await initCoinpair(
            deployer,
            coinPairName,
            contracts.governor,
            contracts.token,
            contracts.oracleMgr,
            contracts.registry,
            [accounts[GOVERNOR_OWNER_INDEX].account!.address],
            10n,
            20n,
            WINDOW_SECS,
        );

        const attacker = accounts[ORACLE_A_OWNER_INDEX];
        const k1 = addressFromNumber(901);
        const k2 = addressFromNumber(902);

        await setupOracle(contracts, attacker, k1, 'ATTACKER');
        await contracts.staking.write.subscribeToCoinPair([coinPair], {
            account: attacker.account!,
        });

        // First sandwich: K1 -> K2 -> K1 (uses 2 of 3 changes)
        await contracts.staking.write.setOracleAddress([k2], { account: attacker.account! });
        await contracts.staking.write.setOracleAddress([k1], { account: attacker.account! });

        // Second attack attempt: K1 -> K2 (uses 3rd and final change)
        await contracts.staking.write.setOracleAddress([k2], { account: attacker.account! });

        // Returning to K1 (4th change) is blocked for the rest of the 30-day window
        await viem.assertions.revertWith(
            contracts.staking.write.setOracleAddress([k1], { account: attacker.account! }),
            LIMIT_ERROR,
        );
    });
});
