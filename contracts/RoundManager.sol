// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.6.12;

import {IERC20} from "@openzeppelin/contracts-ethereum-package/contracts/token/ERC20/IERC20.sol";
import {SafeMath} from "@openzeppelin/contracts-ethereum-package/contracts/math/SafeMath.sol";
import {IGovernor} from "@moc/periphery/contracts/moc-governance/Governance/IGovernor.sol";
import {Governed} from "@moc/periphery/contracts/moc-governance/Governance/Governed.sol";
import {IOracleManager} from "@moc/periphery/contracts/ICoinPairPrice.sol";
import {IRegistry} from "@moc/periphery/contracts/IRegistry.sol";
import {RoundInfoLib} from "./libs/RoundInfoLib.sol";
import {SubscribedOraclesLib} from "./libs/SubscribedOraclesLib.sol";
import {OracleManager} from "./OracleManager.sol";
import {CoinPairPriceStorage} from "./CoinPairPriceStorage.sol";
import {RegistryConstantsLib} from "@moc/periphery/contracts/RegistryConstants.sol";

/// @title This contract provides an interface for feeding prices from oracles, and
///        get the current price. One contract must be instanced per supported coin pair,
///        and registered through OracleManager global contract.
abstract contract RoundManager is CoinPairPriceStorage {
    using SubscribedOraclesLib for SubscribedOraclesLib.SubscribedOracles;
    using SafeMath for uint256;

    // Minimum number of blocks an oracle added mid-round must wait before withdrawing below
    // minCPSubscriptionStake without a queued replacement (~1 day at ~30s/block on Rootstock).
    uint256 public constant MIN_JOIN_LOCK_BLOCKS = 2880;

    struct RoundConfig {
        uint256 maxOraclesPerRound;
        uint256 maxSubscribedOraclesPerRound;
        uint256 roundLockPeriod;
        uint256 maxMissedSigRounds;
    }

    event OracleRewardTransfer(
        uint256 roundNumber,
        address oracleOwnerAddress,
        address toOwnerAddress,
        uint256 amount
    );
    event NewRound(
        address caller,
        uint256 number,
        uint256 totalPoints,
        uint256 startBlock,
        uint256 lockPeriodTimestamp,
        address[] selectedOracles
    );
    event OracleAutoUnsubscribed(
        address oracleOwnerAddr,
        bytes32 coinPair,
        uint256 roundNumber,
        uint256 missedSignatureRounds
    );
    /// @notice Initializer
    /// @param _governor The governor address.
    /// @param _coinPair The coinpair, ex: USDBTC.
    /// @param _tokenAddress The address of the MOC token to use.
    /// @param _roundConfig Round-level config values:
    ///        maxOraclesPerRound, maxSubscribedOraclesPerRound, roundLockPeriod, maxMissedSigRounds.
    /// @dev _roundConfig.maxMissedSigRounds defines maximum consecutive rounds without valid signatures
    ///        before automatic unsubscribe. Set to 0 to disable.
    /// @param _oracleManager The contract of the oracle manager.
    /// @param _registry The registry contract
    function __RoundManager_init(
        IGovernor _governor,
        bytes32 _coinPair,
        address _tokenAddress,
        RoundConfig memory _roundConfig,
        OracleManager _oracleManager,
        IRegistry _registry
    ) internal {
        require(_coinPair != bytes32(0), "Coin pair must be valid");
        require(
            _tokenAddress != address(0),
            "The MOC token address must be provided in constructor"
        );

        Governed._initialize(_governor);
        coinPair = _coinPair;
        token = IERC20(_tokenAddress);
        oracleManager = _oracleManager;
        registry = _registry;
        roundInfo = RoundInfoLib.initRoundInfo(
            _roundConfig.maxOraclesPerRound,
            _roundConfig.roundLockPeriod
        );
        maxSubscribedOraclesPerRound = _roundConfig.maxSubscribedOraclesPerRound;
        maxMissedSigRounds = _roundConfig.maxMissedSigRounds;
        subscribedOracles = SubscribedOraclesLib.init();
    }

    /// @notice subscribe an oracle to this coin pair , allowing it to be selected in rounds.
    /// @param oracleOwnerAddr the oracle address to subscribe to this coin pair.
    /// @dev This is designed to be called from OracleManager.
    function subscribe(address oracleOwnerAddr) external onlyOracleManager {
        require(
            !subscribedOracles.contains(oracleOwnerAddr),
            "Oracle is already subscribed to this coin pair"
        );
        uint256 ownerStake = oracleManager.getStake(oracleOwnerAddr);
        require(ownerStake >= oracleManager.getMinCPSubscriptionStake(), "Not enough stake");

        bool added = _addOrReplaceSubscribedOracle(oracleOwnerAddr);
        require(added, "Not enough stake to add");
        _resetAutoUnsubscribeTracking(oracleOwnerAddr);

        // If the round is not full, then add
        if (!roundInfo.isFull() && !roundInfo.isSelected(oracleOwnerAddr)) {
            roundInfo.addOracleToRound(oracleOwnerAddr);
            joinedAtBlock[oracleOwnerAddr] = block.number;
        }
    }

    /// @notice Unsubscribe an oracle from this coin pair , disallowing it to be selected in rounds.
    /// @param oracleOwnerAddr the oracle address to subscribe to this coin pair.
    /// @dev This is designed to be called from OracleManager.
    function unsubscribe(address oracleOwnerAddr) external onlyOracleManager {
        require(
            subscribedOracles.contains(oracleOwnerAddr),
            "Oracle is not subscribed to this coin pair"
        );

        _removeSubscribedOracle(oracleOwnerAddr);
    }

    /// @notice The oracle owner has withdrawn some stake.
    /// Must check if the oracle is part of current round and if he lost his place with the
    /// new stake value (the stake is global and is saved in the supporters contract).
    /// Also handles oracles that are subscribed but not selected: if their new stake is below
    /// the minimum they are unsubscribed immediately so they cannot sign future publications.
    /// @param oracleOwnerAddr the oracle owner that is trying to withdraw
    function onWithdraw(address oracleOwnerAddr) external onlyOracleManager returns (uint256) {
        bool isSubscribed = subscribedOracles.contains(oracleOwnerAddr);
        bool isSelected = roundInfo.isSelected(oracleOwnerAddr);

        if (!isSubscribed && !isSelected) {
            // Not involved in this coin pair at all — nothing to do here.
            return 0;
        }

        uint256 minCPSubscriptionStake = oracleManager.getMinCPSubscriptionStake();
        uint256 ownerStake = oracleManager.getStake(oracleOwnerAddr);

        if (isSubscribed && !isSelected) {
            // Subscribed but not currently selected in this round.
            // Still need to unsubscribe if stake dropped below minimum: without this the oracle
            // would remain in the subscribed pool with zero stake and could get selected in a
            // future round if the number of subscribed oracles drops to maxOraclesPerRound or below.
            if (ownerStake < minCPSubscriptionStake) {
                _removeSubscribedOracle(oracleOwnerAddr);
            }
            return 0;
        }

        // Oracle IS selected in the current round.
        // Check if it has lost its place: either below min stake or outbid by an unselected oracle.
        (address addr, uint256 otherStake) = subscribedOracles.getMaxUnselectedStake(
            oracleManager.getMaxStake,
            roundInfo.selectedOracles
        );
        if (ownerStake < minCPSubscriptionStake || otherStake > ownerStake) {
            if (ownerStake < minCPSubscriptionStake && addr == address(0)) {
                uint256 joinedBlock = joinedAtBlock[oracleOwnerAddr];
                require(
                    joinedBlock == 0 ||
                        block.number >= joinedBlock.add(MIN_JOIN_LOCK_BLOCKS) ||
                        roundInfo.isReadyToSwitch() ||
                        roundInfo.length() < getMinOraclesPerRound(),
                    "Cannot withdraw below minimum stake before join lock expires"
                );
            }
            // The oracleOwnerAddr has lost his place in current round.
            // Any points accumulated so far are forfeited: removeOracleFromRound deletes them
            // and does not adjust totalPoints, so the corresponding token share stays in the
            // contract and is distributed in the next round among the remaining oracles.
            roundInfo.removeOracleFromRound(oracleOwnerAddr);
            delete joinedAtBlock[oracleOwnerAddr];
            if (addr != address(0)) {
                roundInfo.addOracleToRound(addr);
                joinedAtBlock[addr] = block.number;
            }
        }
        // If not enough stake, unsubscribe directly (loses accumulated points for this round)
        if (ownerStake < minCPSubscriptionStake) {
            _removeSubscribedOracle(oracleOwnerAddr);
        }

        if (roundInfo.lockPeriodTimestamp > block.timestamp) {
            return (roundInfo.lockPeriodTimestamp).sub(block.timestamp);
        } else {
            return 0;
        }
    }

    /// @notice Force close the current round, distributing accumulated rewards to selected oracles.
    /// @dev Only callable by OracleManager. Does NOT require the lock period to have expired.
    ///      Intended for use during coinpair unregistration to ensure rewards are distributed
    ///      and round state is cleaned up before oracles are unsubscribed.
    function forceCloseRound() external onlyOracleManager {
        if (roundInfo.number > 0) {
            // Distribute accumulated rewards to selected oracles before closing.
            // All oracles will be unsubscribed by the caller (OracleManager.unregisterCoinPair) immediately after.
            uint256 closingRoundNumber = roundInfo.number;
            uint256 closingRoundTotalPoints = roundInfo.totalPoints;
            address[] memory closingSelectedOwners = roundInfo.asArray();
            _distributeRewards(closingSelectedOwners, closingRoundNumber, closingRoundTotalPoints);
        }
        roundInfo.switchRound();
        // Note: no new oracles are selected — this is intentional since the pair is being unregistered.
        emit NewRound(
            msg.sender,
            roundInfo.number,
            roundInfo.totalPoints,
            roundInfo.startBlock,
            roundInfo.lockPeriodTimestamp,
            new address[](0)
        );
    }

    //
    /// @notice Switch contract context to a new round. With the objective of
    /// being a decentralized solution, this can be called by *anyone* if current
    /// round lock period is expired.
    function switchRound() external {
        if (roundInfo.number > 0) {
            // Not before the first round
            require(roundInfo.isReadyToSwitch(), "The current round lock period is active");
            uint256 closingRoundNumber = roundInfo.number;
            uint256 closingRoundTotalPoints = roundInfo.totalPoints;
            address[] memory closingSelectedOwners = roundInfo.asArray();
            _distributeRewards(
                closingSelectedOwners,
                closingRoundNumber,
                closingRoundTotalPoints
            );
            _processAutoUnsubscribeBySignatures(closingSelectedOwners, closingRoundNumber);
        }

        // Setup new round parameters
        roundInfo.switchRound();

        // Select top stake oracles to participate on this round
        address[] memory selected = subscribedOracles.sort(
            oracleManager.getStake,
            roundInfo.maxOraclesPerRound
        );
        for (uint256 i = 0; i < selected.length && !roundInfo.isFull(); i++) {
            roundInfo.addOracleToRound(selected[i]);
            delete joinedAtBlock[selected[i]];
        }
        emit NewRound(
            msg.sender,
            roundInfo.number,
            roundInfo.totalPoints,
            roundInfo.startBlock,
            roundInfo.lockPeriodTimestamp,
            roundInfo.asArray()
        );
    }

    // The maximum count of oracles selected to participate each round
    function maxOraclesPerRound() external view returns (uint256) {
        return roundInfo.maxOraclesPerRound;
    }

    // The maximum count of oracles selected to participate each round
    function roundLockPeriodSecs() external view returns (uint256) {
        return roundInfo.roundLockPeriodSecs;
    }

    /**
     * @notice Sets the duration of a round's lock period.
     * @dev Available to CoinPairPrice and TasksRunner through RoundManager and
     *      restricted to the Governor's active changer.
     * @param _roundLockPeriodSecs Lock period in seconds.
     */
    function setRoundLockPeriodSecs(
        uint256 _roundLockPeriodSecs
    ) external onlyAuthorizedChanger {
        roundInfo.roundLockPeriodSecs = _roundLockPeriodSecs;
    }

    function isRoundFull() external view returns (bool) {
        return roundInfo.isFull();
    }

    function isOracleInCurrentRound(address oracleOwnerAddr) external view returns (bool) {
        return roundInfo.isSelected(oracleOwnerAddr);
    }

    /// @notice Returns true if an oracle is subscribed to this contract' coin pair
    /// @param oracleOwnerAddr the oracle address to lookup.
    /// @dev This is designed to be called from OracleManager.
    function isSubscribed(address oracleOwnerAddr) external view returns (bool) {
        return subscribedOracles.contains(oracleOwnerAddr);
    }

    /// @notice Return the available reward fees
    ///
    function getAvailableRewardFees() external view returns (uint256) {
        return token.balanceOf(address(this));
    }

    /// @notice Return current round information
    function getRoundInfo()
        external
        view
        returns (
            uint256 round,
            uint256 startBlock,
            uint256 lockPeriodTimestamp,
            uint256 totalPoints,
            address[] memory selectedOwners,
            address[] memory selectedOracles
        )
    {
        (round, startBlock, lockPeriodTimestamp, totalPoints, selectedOwners) = roundInfo
            .getRoundInfo();
        selectedOracles = new address[](selectedOwners.length);
        for (uint256 i = 0; i < selectedOwners.length; i++) {
            selectedOracles[i] = oracleManager.getOracleAddress(selectedOwners[i]);
        }
    }

    /// @notice Return round information for specific oracle
    function getOracleRoundInfo(
        address oracleOwner
    ) external view returns (uint256 points, bool selectedInCurrentRound) {
        return roundInfo.getOracleRoundInfo(oracleOwner);
    }

    /// @notice Returns the amount of oracles subscribed to this coin pair.
    function getSubscribedOraclesLen() external view returns (uint256) {
        return subscribedOracles.length();
    }

    /// @notice Returns the oracle owner address that is subscribed to this coin pair
    /// @param idx index to query.
    function getSubscribedOracleAtIndex(uint256 idx) external view returns (address ownerAddr) {
        return subscribedOracles.at(idx);
    }

    // Public variable
    function getMaxSubscribedOraclesPerRound() external view returns (uint256) {
        return maxSubscribedOraclesPerRound;
    }

    /// @notice Returns the threshold of consecutive missed-signature rounds before auto-unsubscribe.
    /// @dev A value of 0 disables the auto-unsubscribe mechanism.
    function getMaxMissedSigRounds() external view returns (uint256) {
        return maxMissedSigRounds;
    }

    /// @notice Returns the current count of consecutive rounds without valid signatures for an oracle owner.
    /// @param oracleOwnerAddr Oracle owner address to query.
    function getMissedSignatureRounds(address oracleOwnerAddr) external view returns (uint256) {
        return missedSignatureRoundsByOracle[oracleOwnerAddr];
    }

    /// @notice Returns the last round number where an oracle owner signed a valid execution.
    /// @param oracleOwnerAddr Oracle owner address to query.
    function getLastSignedRound(address oracleOwnerAddr) external view returns (uint256) {
        return lastSignedRoundByOracle[oracleOwnerAddr];
    }

    // Public variable
    function getOracleManager() external view returns (IOracleManager) {
        return IOracleManager(oracleManager);
    }

    // Public variable
    function getToken() external view returns (IERC20) {
        return token;
    }

    // Public variable
    function getRegistry() external view returns (IRegistry) {
        return registry;
    }

    // Public value from Registry:
    //   The minimum count of oracles selected to participate each round
    function getMinOraclesPerRound() public view virtual returns (uint256) {
        return registry.getUint(RegistryConstantsLib.ORACLE_MIN_ORACLES_PER_ROUND());
    }

    /// @notice Updates the missed-signature rounds threshold used for automatic unsubscription.
    /// @dev Only governance authorized changers can update this value. A value of 0 disables auto-unsubscribe.
    /// @param _maxMissedSigRounds New maximum of consecutive rounds without signature contribution.
    function setMaxMissedSigRounds(
        uint256 _maxMissedSigRounds
    ) external onlyAuthorizedChanger {
        maxMissedSigRounds = _maxMissedSigRounds;
    }

    /// @notice Updates the maximum number of oracles that can be subscribed to this coin pair.
    /// @dev Only governance authorized changers can update this value.
    /// @param _maxSubscribedOraclesPerRound New maximum number of subscribed oracles (must be > 0).
    function setMaxSubscribedOraclesPerRound(
        uint256 _maxSubscribedOraclesPerRound
    ) external onlyAuthorizedChanger {
        require(
            _maxSubscribedOraclesPerRound > 0,
            "The maximum subscribed oracles per round must be >0"
        );
        maxSubscribedOraclesPerRound = _maxSubscribedOraclesPerRound;
    }

    /// @notice Updates the maximum number of oracles selected to participate in each round.
    /// @dev Only governance authorized changers can update this value.
    /// @param _maxOraclesPerRound New maximum number of selected oracles per round (must be > 0).
    function setMaxOraclesPerRound(
        uint256 _maxOraclesPerRound
    ) external onlyAuthorizedChanger {
        require(_maxOraclesPerRound > 0, "The maximum oracles per round must be >0");
        roundInfo.maxOraclesPerRound = _maxOraclesPerRound;
    }

    // ----------------------------------------------------------------------------------------------------------------
    // Internal functions
    // ----------------------------------------------------------------------------------------------------------------

    /// @notice add or replace and oracle from the subscribed list of oracles.
    function _addOrReplaceSubscribedOracle(address oracleOwnerAddr) internal returns (bool) {
        if (subscribedOracles.length() < maxSubscribedOraclesPerRound) {
            return subscribedOracles.add(oracleOwnerAddr);
        }
        (uint256 minStake, address minVal) = subscribedOracles.getMin(oracleManager.getStake);
        uint256 vStake = oracleManager.getStake(oracleOwnerAddr);
        if (vStake > minStake) {
            if (_removeSubscribedOracle(minVal)) {
                return subscribedOracles.add(oracleOwnerAddr);
            }
        }
        return false;
    }

    /// @notice Distribute rewards to oracles, taking fees from this smart contract.
    /// @param _selectedOwners Oracle owners selected in the round being closed.
    /// @param _roundNumber Round number being closed.
    /// @param _roundTotalPoints Total points accumulated in the round being closed.
    function _distributeRewards(
        address[] memory _selectedOwners,
        uint256 _roundNumber,
        uint256 _roundTotalPoints
    ) internal virtual {
        if (_roundTotalPoints == 0) return;
        uint256 availableRewardFees = token.balanceOf(address(this));
        if (availableRewardFees == 0) return;

        // Distribute according to points/TotalPoints ratio
        for (uint256 i = 0; i < _selectedOwners.length; i++) {
            address oracleOwnerAddr = _selectedOwners[i];
            uint256 points = roundInfo.getPoints(oracleOwnerAddr);
            if (points == 0) {
                continue;
            }
            uint256 distAmount = ((points).mul(availableRewardFees)).div(_roundTotalPoints);
            require(token.transfer(oracleOwnerAddr, distAmount), "Token transfer failed");
            emit OracleRewardTransfer(
                _roundNumber,
                oracleOwnerAddr,
                oracleOwnerAddr,
                distAmount
            );
        }
    }

    /// @notice Transfer coinbase
    function _transfer(address _to, uint256 _amount) internal {
        if (_amount > 0) {
            require(_to != address(0), "Invalid address");
            (bool success, ) = _to.call{value: _amount}("");
            require(success, "Coinbase transfer failed");
        }
    }

    /// @notice Recover signer address from v,r,s signature components and hash
    ///
    function _recoverSigner(
        uint8 v,
        bytes32 r,
        bytes32 s,
        bytes32 hash
    ) internal pure returns (address) {
        uint8 v0 = v;

        // Version of signature should be 27 or 28, but 0 and 1 are also possible versions
        if (v0 < 27) {
            v0 += 27;
        }

        // If the version is correct return the signer address
        require(v0 == 27 || v0 == 28, "Cannot recover signature");
        return ecrecover(hash, v0, r, s);
    }

    /// @notice Validates a consensus execution payload and tracks selected signers for inactivity accounting.
    /// @param _ownerAddr Oracle owner executing the transaction.
    /// @param _version Signed payload version.
    /// @param _votedOracle Oracle address selected by the network as executor.
    /// @param _blockNumber Nonce block number tied to the last publication block.
    /// @param _sigV Signature V values.
    /// @param _sigR Signature R values.
    /// @param _sigS Signature S values.
    /// @param _messageHash EIP-191 signed message hash.
    function _validateExecution(
        address _ownerAddr,
        uint256 _version,
        address _votedOracle,
        uint256 _blockNumber,
        uint8[] calldata _sigV,
        bytes32[] calldata _sigR,
        bytes32[] calldata _sigS,
        bytes32 _messageHash
    ) internal {
        uint256 roundNumber = roundInfo.number;
        require(roundNumber > 0, "Round not open");
        require(roundInfo.isSelected(_ownerAddr), "Voter oracle is not part of this round");
        uint256 selectedCount = roundInfo.length();
        require(
            selectedCount >= getMinOraclesPerRound(),
            "Minimum selected oracles required not reached"
        );
        require(msg.sender == _votedOracle, "Your address does not match the voted oracle");
        require(_version == PUBLISH_MESSAGE_VERSION, "This contract accepts only V3 format");
        require(
            _blockNumber == lastPublicationBlock,
            "Blocknumber does not match the last publication block"
        );

        // Verify signatures
        require(
            _sigS.length == _sigR.length && _sigR.length == _sigV.length,
            "Inconsistent signature count"
        );

        OracleManager localOracleManager = oracleManager;
        uint256 validSigs = 0;
        address lastAddr = address(0);
        for (uint256 i = 0; i < _sigS.length; i++) {
            address rec = _recoverSigner(_sigV[i], _sigR[i], _sigS[i], _messageHash);
            address ownerRec = localOracleManager.getOracleOwner(rec);
            if (roundInfo.isSelected(ownerRec)) {
                validSigs += 1;
                _recordSignerActivity(ownerRec, roundNumber);
            }
            require(lastAddr < rec, "Signatures are not unique or not ordered by address");
            lastAddr = rec;
        }

        require(
            validSigs > selectedCount / 2,
            "Valid signatures count must exceed 50% of active oracles"
        );
    }

    /// @notice Validates a V4 execution accepting both V4 and legacy V3 signatures.
    /// @dev Each signature is checked against V4 first, then against V3 if needed.
    /// @param _messageHashes [0] = V4 message hash with expiration, [1] = legacy V3 message hash.
    function _validateExecutionWithExpiration(
        address _ownerAddr,
        uint256 _version,
        address _votedOracle,
        uint256 _blockNumber,
        uint8[] calldata _sigV,
        bytes32[] calldata _sigR,
        bytes32[] calldata _sigS,
        bytes32[2] memory _messageHashes
    ) internal {
        uint256 roundNumber = roundInfo.number;
        require(roundNumber > 0, "Round not open");
        require(roundInfo.isSelected(_ownerAddr), "Voter oracle is not part of this round");
        uint256 selectedCount = roundInfo.length();
        require(
            selectedCount >= getMinOraclesPerRound(),
            "Minimum selected oracles required not reached"
        );
        require(msg.sender == _votedOracle, "Your address does not match the voted oracle");
        require(
            _version == PUBLISH_MESSAGE_VERSION_WITH_EXPIRATION,
            "This contract accepts only V4 format"
        );
        require(
            _blockNumber == lastPublicationBlock,
            "Blocknumber does not match the last publication block"
        );

        require(
            _sigS.length == _sigR.length && _sigR.length == _sigV.length,
            "Inconsistent signature count"
        );

        OracleManager localOracleManager = oracleManager;
        uint256 validSigs = 0;
        address lastAddr = address(0);
        for (uint256 i = 0; i < _sigS.length; i++) {
            address rec = _recoverSigner(_sigV[i], _sigR[i], _sigS[i], _messageHashes[0]);
            address ownerRec = localOracleManager.getOracleOwner(rec);
            if (!roundInfo.isSelected(ownerRec)) {
                rec = _recoverSigner(_sigV[i], _sigR[i], _sigS[i], _messageHashes[1]);
                ownerRec = localOracleManager.getOracleOwner(rec);
                if (!roundInfo.isSelected(ownerRec)) {
                    continue;
                }
            }
            validSigs += 1;
            _recordSignerActivity(ownerRec, roundNumber);
            require(lastAddr < rec, "Signatures are not unique or not ordered by address");
            lastAddr = rec;
        }

        require(
            validSigs > selectedCount / 2,
            "Valid signatures count must exceed 50% of active oracles"
        );
    }

    /// @dev Records signer activity once per round to avoid redundant SSTOREs on subsequent publications.
    function _recordSignerActivity(address ownerRec, uint256 roundNumber) private {
        if (lastSignedRoundByOracle[ownerRec] != roundNumber) {
            lastSignedRoundByOracle[ownerRec] = roundNumber;
            if (missedSignatureRoundsByOracle[ownerRec] != 0) {
                missedSignatureRoundsByOracle[ownerRec] = 0;
            }
        }
    }

    /// @notice Updates missed-signature counters for the closing round and auto-unsubscribes inactive oracles.
    /// @dev Evaluates only selected oracles of the current round. Emits OracleAutoUnsubscribed on removals.
    ///      Auto-unsubscribe stops when subscribed oracles would fall below min oracles per round + 1.
    /// @param _selectedOwners Oracle owners selected in the round being closed.
    /// @param _roundNumber Round number being closed.
    function _processAutoUnsubscribeBySignatures(
        address[] memory _selectedOwners,
        uint256 _roundNumber
    ) internal {
        uint256 maxMissed = maxMissedSigRounds;
        if (maxMissed == 0) {
            return;
        }

        uint256 minSubscribedAfterAutoUnsubscribe = getMinOraclesPerRound().add(1);
        uint256 subscribedCount = subscribedOracles.length();
        if (subscribedCount <= minSubscribedAfterAutoUnsubscribe) {
            return;
        }

        for (uint256 i = 0; i < _selectedOwners.length; i++) {
            address ownerAddr = _selectedOwners[i];
            if (lastSignedRoundByOracle[ownerAddr] != _roundNumber) {
                uint256 missed = missedSignatureRoundsByOracle[ownerAddr].add(1);
                missedSignatureRoundsByOracle[ownerAddr] = missed;

                if (
                    missed >= maxMissed && subscribedCount > minSubscribedAfterAutoUnsubscribe
                ) {
                    _removeSubscribedOracle(ownerAddr);
                    subscribedCount = subscribedCount.sub(1);
                    emit OracleAutoUnsubscribed(ownerAddr, coinPair, _roundNumber, missed);
                }
            }
        }
    }

    /// @notice Removes an oracle owner from subscribed set and clears inactivity-tracking state.
    /// @param oracleOwnerAddr Oracle owner to remove.
    /// @return removed True when the oracle was present and removed.
    function _removeSubscribedOracle(address oracleOwnerAddr) internal returns (bool) {
        bool removed = subscribedOracles.remove(oracleOwnerAddr);
        if (removed) {
            _resetAutoUnsubscribeTracking(oracleOwnerAddr);
        }
        return removed;
    }

    /// @notice Clears per-oracle inactivity tracking state.
    /// @param oracleOwnerAddr Oracle owner whose tracking state is reset.
    function _resetAutoUnsubscribeTracking(address oracleOwnerAddr) internal {
        delete missedSignatureRoundsByOracle[oracleOwnerAddr];
        delete lastSignedRoundByOracle[oracleOwnerAddr];
    }

    // Reserved storage space to allow for layout changes in the future.
    uint256[50] private ______gap;
}
