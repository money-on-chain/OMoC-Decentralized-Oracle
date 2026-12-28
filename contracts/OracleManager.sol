// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.6.12;

import {SafeMath} from "@openzeppelin/contracts-ethereum-package/contracts/math/SafeMath.sol";
import {IERC20} from "@openzeppelin/contracts-ethereum-package/contracts/token/ERC20/IERC20.sol";
import {IGovernor} from "@moc/periphery/contracts/moc-governance/Governance/IGovernor.sol";
import {IOracleManager} from "@moc/periphery/contracts/IOracleManager.sol";
import {IStakingMachine} from "@moc/periphery/contracts/IStakingMachine.sol";
import {Governed} from "@moc/periphery/contracts/moc-governance/Governance/Governed.sol";
import {IterableOraclesLib} from "./libs/IterableOraclesLib.sol";
import {Staking} from "./Staking.sol";
import {CoinPairPrice} from "./CoinPairPrice.sol";
import {OracleManagerStorage} from "./OracleManagerStorage.sol";

contract OracleManager is OracleManagerStorage, IOracleManager {
    using SafeMath for uint256;

    uint256 public constant REGISTRATION_GRACE_PERIOD = 1 days;
    uint256 public constant DEFAULT_MAX_ELIGIBLE_ORACLES = 20;
    uint256 public constant MAX_ORACLE_ADDRESS_CHANGES = 3;
    uint256 public constant ORACLE_ADDRESS_CHANGE_WINDOW = 30 days;

    event OracleRegistered(address caller, address addr, string internetName);
    event OracleStakeAdded(address caller, address addr, uint256 stake);
    event OracleSubscribed(address caller, bytes32 coinpair);
    event OracleUnsubscribed(address caller, bytes32 coinpair);
    event OracleRemoved(address caller);
    event OracleEligibleAdded(address indexed ownerAddr);
    event OracleEvicted(address indexed ownerAddr);

    // -------------------------------------------------------------------------------------------------------------
    //
    //   Public interface
    //
    // -------------------------------------------------------------------------------------------------------------

    constructor() public initializer {
        // Avoid leaving the implementation contract uninitialized.
    }

    /// @notice Construct this contract.
    /// @param _governor The address of the contract which governs this one
    /// @param _minCPSubscriptionStake The minimum amount of tokens required as stake for a coin pair subscription.
    /// @param _stakingContract the Staking contract address.
    /// @param _wlist whitelisted contract that can call this one (usually only staking).
    function initialize(
        IGovernor _governor,
        uint256 _minCPSubscriptionStake,
        Staking _stakingContract,
        address[] calldata _wlist
    ) external initializer {
        require(address(_stakingContract) != address(0), "Staking contract address must be != 0");
        require(
            _minCPSubscriptionStake > 0,
            "The minimum coin pair subscription stake amount cannot be zero"
        );

        Governed._initialize(_governor);
        stakingContract = _stakingContract;

        minCPSubscriptionStake = _minCPSubscriptionStake;
        maxEligibleOracles = DEFAULT_MAX_ELIGIBLE_ORACLES;
        for (uint256 i = 0; i < _wlist.length; i++) {
            iterableWhitelistData._addToWhitelist(_wlist[i]);
        }
    }

    /// @notice Register a new coin pair contract.
    /// @param coinPair The bytes32-encoded coinpair string (e.g. BTCUSD)
    /// @param addr The contract address associated to the coinpair.
    function registerCoinPair(
        bytes32 coinPair,
        address addr
    ) external override onlyAuthorizedChanger {
        coinPairRegisterData._registerCoinPair(coinPair, addr);
    }

    /// @notice Unregister an existing coin pair contract.
    /// @dev This function handles the full cleanup flow:
    ///      1. Force-closes the current round, distributing any accumulated rewards.
    ///      2. Unsubscribes all oracles from the coin pair.
    ///      3. Removes the coin pair from the registry.
    /// @param coinPair The bytes32-encoded coinpair string (e.g. BTCUSD)
    /// @param hint Optional hint to start traversing the coinPairList array, zero is to search all the array.
    function unregisterCoinPair(bytes32 coinPair, uint256 hint) external onlyAuthorizedChanger {
        CoinPairPrice cp = _getCoinPairAddress(coinPair);

        // 1. Distribute accumulated rewards and close the current round.
        //    forceCloseRound bypasses the lock period check so this can always be called.
        cp.forceCloseRound();

        // 2. Unsubscribe all oracles from this coin pair.
        //    Always read index 0 because each unsubscribe removes one element from the array.
        uint256 len = cp.getSubscribedOraclesLen();
        for (uint256 i = 0; i < len; i++) {
            address ownerAddr = cp.getSubscribedOracleAtIndex(0);
            cp.unsubscribe(ownerAddr);
        }

        // 3. Remove from the registry.
        coinPairRegisterData._unRegisterCoinPair(coinPair, hint);
    }

    /**
     @notice Add to the list of contracts that can stake in this contract

     @param  _whitelisted - the override coinPair
    */
    function addToWhitelist(address _whitelisted) external onlyAuthorizedChanger {
        iterableWhitelistData._addToWhitelist(_whitelisted);
    }

    /**
     @notice Remove from the list of contracts that can stake in this contract

     @param _whitelisted - the override coinPair
    */
    function removeFromWhitelist(address _whitelisted) external onlyAuthorizedChanger {
        iterableWhitelistData._removeFromWhitelist(_whitelisted);
    }

    /// @notice Clears the registered owner of an oracle address.
    /// @dev In Legacy version, when an oracle called setOracleAddress, the registered owner of the old oracle address was not cleared,
    /// allowing the same owner to have multiple registered oracles. This function allows to clear the registered owner to be called in a changer
    /// and remove the old oracle address from the system, allowing to have only one registered oracle per owner.
    /// @param oracleAddr Address of the Oracle to delete the registered owner for.
    function clearRegisteredOwner(address oracleAddr) external onlyAuthorizedChanger {
        registeredOracles._clearRegisteredOwner(oracleAddr);
    }

    /// @notice Sets the minimum stake required to subscribe to a coin pair (and to register when maxRegisteredOracles > 0).
    /// @param _minCPSubscriptionStake New minimum stake amount (must be > 0).
    function setMinCPSubscriptionStake(
        uint256 _minCPSubscriptionStake
    ) external onlyAuthorizedChanger {
        require(
            _minCPSubscriptionStake > 0,
            "The minimum coin pair subscription stake amount cannot be zero"
        );
        minCPSubscriptionStake = _minCPSubscriptionStake;
    }

    /// @notice Sets the maximum number of eligible oracles allowed globally.
    /// @param _maxEligibleOracles Maximum number of eligible oracles (must be > 0).
    function setMaxEligibleOracles(
        uint256 _maxEligibleOracles
    ) external onlyAuthorizedChanger {
        require(_maxEligibleOracles > 0, "The maximum eligible oracles must be >0");
        maxEligibleOracles = _maxEligibleOracles;
    }

    /// @notice Sets the initial or updated list of eligible oracles (must already be registered).
    /// @param _oracles List of registered oracle owner addresses to set as eligible.
    function setEligibleOracles(
        address[] calldata _oracles
    ) external onlyAuthorizedChanger {
        require(
            _oracles.length <= maxEligibleOracles,
            "Eligible oracles exceed maxEligibleOracles"
        );
        eligibleOracles.clear();
        for (uint256 i = 0; i < _oracles.length; i++) {
            address owner = _oracles[i];
            require(_isOwnerRegistered(owner), "Oracle not registered");
            eligibleOracles.add(owner);
        }
    }

    /// @notice Registers an oracle in the system (or re-enters an evicted oracle into eligibleOracles).
    /// @param ownerAddr Address of the Oracle's owner.
    /// @param oracleAddr Address of the Oracle to register.
    /// @param internetName Public Internet name of this Oracle.
    function registerOracle(
        address ownerAddr,
        address oracleAddr,
        string calldata internetName
    ) external override onlyWhitelisted(iterableWhitelistData) {
        require(ownerAddr != address(0), "Owner address cannot be 0x0");
        require(oracleAddr != address(0), "Oracle address cannot be 0x0");
        require(!eligibleOracles.contains(ownerAddr), "Owner already registered");

        address currentOwnerOfOracle = registeredOracles._getOwner(oracleAddr);
        require(
            currentOwnerOfOracle == address(0) || currentOwnerOfOracle == ownerAddr,
            "Oracle already registered"
        );

        if (
            _isOwnerRegistered(ownerAddr) &&
            registeredOracles._getOracleAddress(ownerAddr) != oracleAddr
        ) {
            _recordOracleAddressChange(ownerAddr);
        }

        _enterEligibleOracles(ownerAddr);
        registeredOracles._upsertOracle(ownerAddr, oracleAddr, internetName);
        emit OracleRegistered(ownerAddr, oracleAddr, internetName);
    }

    /// @notice The oracle owner did a partial withdrawal of funds
    /// 1. The oracle address is searched by the owner address.
    /// 2. Each coin pair to which the oracle is subscribed is consulted to:
    ///   - Check if the new amount is enough to stay in the current round.
    ///       If not the oracle is replaced and lost his points.
    ///   - Get the timestamp for the round end.
    /// The return value is the maximum timestamp from all the coin pairs.
    /// @param oracleOwnerAddr Address of oracle owner
    /// @return the timestamp until which the funds must be locked.
    function onWithdraw(
        address oracleOwnerAddr
    ) external override onlyWhitelisted(iterableWhitelistData) returns (uint256) {
        uint256 coinPairCount = coinPairRegisterData._getCoinPairCount();
        uint256 timestamp = 0;
        uint256 maxTimestamp = 0;
        for (uint256 i = 0; i < coinPairCount; i++) {
            CoinPairPrice cp = _getCoinPairAddress(coinPairRegisterData._getCoinPairAtIndex(i));
            timestamp = cp.onWithdraw(oracleOwnerAddr);
            if (timestamp > maxTimestamp) {
                maxTimestamp = timestamp;
            }
        }
        return maxTimestamp;
    }

    /// @notice Used by the coin pair to get the oracle address from the oracleOwnerAddress.
    /// @param  oracleOwnerAddr the address of the owner of the oracle.
    /// @return oracleAddr Address of oracle
    function getOracleAddress(
        address oracleOwnerAddr
    ) public view override returns (address oracleAddr) {
        return registeredOracles._getOracleAddress(oracleOwnerAddr);
    }

    /// @notice Subscribe a registered oracle to participate in rounds of a registered coin-pair
    /// @param ownerAddr Address of message sender
    /// @param coinPair Name of coin pair
    function subscribeToCoinPair(
        address ownerAddr,
        bytes32 coinPair
    ) external override authorizedChangerOrWhitelisted {
        require(_isOwnerRegistered(ownerAddr), "Oracle not registered");
        require(eligibleOracles.contains(ownerAddr), "Oracle not eligible");

        CoinPairPrice ctAddr = _getCoinPairAddress(coinPair);
        ctAddr.subscribe(ownerAddr);

        emit OracleSubscribed(ownerAddr, coinPair);
    }

    /// @notice Unsubscribe a registered oracle from participating in rounds of a registered coin-pair
    /// @param ownerAddr Address of message sender
    /// @param coinPair Name of coin pair
    function unSubscribeFromCoinPair(
        address ownerAddr,
        bytes32 coinPair
    ) external override authorizedChangerOrWhitelisted {
        require(_isOwnerRegistered(ownerAddr), "Oracle not registered");

        CoinPairPrice ctAddr = _getCoinPairAddress(coinPair);
        ctAddr.unsubscribe(ownerAddr);

        emit OracleUnsubscribed(ownerAddr, coinPair);
    }

    /// @notice Returns true if an oracle is subscribed to a coin pair
    function isSubscribed(
        address ownerAddr,
        bytes32 coinPair
    ) external view override returns (bool) {
        CoinPairPrice ctAddr = _getCoinPairAddress(coinPair);
        return ctAddr.isSubscribed(ownerAddr);
    }

    /// @notice Change the oracle "internet" name (URI)
    /// @param ownerAddr Address of message sender
    /// @param name The new name to set.
    function setOracleName(
        address ownerAddr,
        string calldata name
    ) external override authorizedChangerOrWhitelisted {
        require(_isOwnerRegistered(ownerAddr), "Oracle not registered");
        registeredOracles._setName(ownerAddr, name);
    }

    /// @notice Change the oracle address
    /// @param ownerAddr Address of message sender
    /// @param oracleAddr The new oracle address
    function setOracleAddress(
        address ownerAddr,
        address oracleAddr
    ) external override authorizedChangerOrWhitelisted {
        require(_isOwnerRegistered(ownerAddr), "Oracle not registered");
        if (!governor.isAuthorizedChanger(msg.sender)) {
            _recordOracleAddressChange(ownerAddr);
        }
        registeredOracles._setOracleAddress(ownerAddr, oracleAddr);
    }

    /// @notice Return true if the oracle is registered in the contract
    /// @param ownerAddr The address of the owner of the Oracle to check for.
    function isOracleRegistered(address ownerAddr) external view override returns (bool) {
        return _isOwnerRegistered(ownerAddr);
    }

    /// @notice Returns round information for a registered oracle in a specific coin-pair.
    /// @param ownerAddr address of the oracle owner to query for.
    /// @param coinpair The coin pair to lookup.
    function getOracleRoundInfo(
        address ownerAddr,
        bytes32 coinpair
    ) external view override returns (uint256 points, bool selectedInCurrentRound) {
        CoinPairPrice ctAddr = _getCoinPairAddress(coinpair);
        (points, selectedInCurrentRound) = ctAddr.getOracleRoundInfo(ownerAddr);
    }

    /// @notice Removes an oracle from the system if conditions in
    ///         contract he is participating apply, returning it's stake.
    /// @param ownerAddr Address of message sender
    function removeOracle(address ownerAddr) external override authorizedChangerOrWhitelisted {
        require(_isOwnerRegistered(ownerAddr), "Oracle not registered");

        _unsubscribeAll(ownerAddr);
        require(_canRemoveOracle(ownerAddr), "Not ready to remove");
        registeredOracles._removeOracle(ownerAddr);
        eligibleOracles.remove(ownerAddr);
        delete registeredAt[ownerAddr];
        emit OracleRemoved(ownerAddr);
    }

    /// @notice Returns true if an oracle satisfies conditions to be removed from system.
    /// @param ownerAddr the address of the owner of the oracle to lookup.
    function canRemoveOracle(address ownerAddr) external view override returns (bool) {
        return _isOwnerRegistered(ownerAddr) && _canRemoveOracle(ownerAddr);
    }

    /// @notice Get the stake in MOCs that an oracle has.
    /// @param ownerAddr The address of the oracle's owner.
    function getStake(address ownerAddr) public view override returns (uint256 balance) {
        return stakingContract.getBalance(ownerAddr);
    }

    /// @notice Returns registration information for a registered Oracle.
    /// @param ownerAddr The address of the oracle's owner.
    function getOracleRegistrationInfo(
        address ownerAddr
    )
        external
        view
        override
        returns (string memory internetName, uint256 stake, address oracleAddr)
    {
        (oracleAddr, internetName) = registeredOracles._getOracleInfo(ownerAddr);
        stake = getStake(ownerAddr);
    }

    /// @notice Returns true if oracle is registered.
    /// @param ownerAddr The address of the oracle's owner.
    function isRegistered(address ownerAddr) external view override returns (bool) {
        return _isOwnerRegistered(ownerAddr);
    }

    /// @notice Used by CoinPair
    /// @param oracleAddr The oracle address not the owner address.
    function getOracleOwner(address oracleAddr) external view override returns (address) {
        return registeredOracles._getOwner(oracleAddr);
    }

    /// @notice Returns the amount of owners registered.
    function getRegisteredOraclesLen() external view override returns (uint256) {
        return registeredOracles._getLen();
    }

    /// @notice Returns the oracle name and address at index.
    /// @param idx index to query.
    function getRegisteredOracleAtIndex(
        uint256 idx
    ) external view override returns (address ownerAddr, address oracleAddr, string memory url) {
        return registeredOracles._getOracleAtIndex(idx);
    }

    /// @notice Returns the count of registered coin pairs.
    /// Keep in mind that Deleted coin-pairs will contain zeroed addresses.
    function getCoinPairCount() external view override returns (uint256) {
        return coinPairRegisterData._getCoinPairCount();
    }

    /// @notice Returns the coin pair at index.
    /// @param i index to query.
    function getCoinPairAtIndex(uint256 i) external view override returns (bytes32) {
        return coinPairRegisterData._getCoinPairAtIndex(i);
    }

    /// @notice Return the contract address for a specified registered coin pair.
    /// @param coinpair Coin-pair string to lookup (e.g: BTCUSD)
    /// @return address Address of contract or zero if does not exist or was deleted.
    function getContractAddress(bytes32 coinpair) external view override returns (address) {
        return coinPairRegisterData._getContractAddress(coinpair);
    }

    function getMaxStake(
        address[] calldata addresses
    ) external view override returns (address, uint256) {
        return stakingContract.getMaxBalance(addresses);
    }

    /// @notice Searches a coinpair in coinPairList
    /// @param coinPair The bytes32-encoded coinpair string (e.g. BTCUSD)
    /// @param hint Optional hint to start traversing the coinPairList array, zero is to search all the array.
    function getCoinPairIndex(
        bytes32 coinPair,
        uint256 hint
    ) external view override returns (uint256) {
        return coinPairRegisterData._getCoinPairIndex(coinPair, hint);
    }

    // Public variable
    function getStakingContract() external view override returns (IStakingMachine) {
        return stakingContract;
    }

    // Public variable
    function getMinCPSubscriptionStake() external view override returns (uint256) {
        return minCPSubscriptionStake;
    }

    /// @notice Returns the maximum number of eligible oracles allowed globally.
    function getMaxEligibleOracles() external view returns (uint256) {
        return maxEligibleOracles;
    }

    /// @notice Returns true if an oracle owner is in the eligibleOracles set.
    function isEligibleOracle(address ownerAddr) external view returns (bool) {
        return eligibleOracles.contains(ownerAddr);
    }

    /// @notice Returns the number of oracles currently in eligibleOracles.
    function getEligibleOraclesLen() external view returns (uint256) {
        return eligibleOracles.length();
    }

    /// @notice Returns the eligible oracle owner address at a given index.
    function getEligibleOracleAtIndex(uint256 idx) external view returns (address) {
        return eligibleOracles.at(idx);
    }

    /// @notice Returns all oracle owner addresses currently in eligibleOracles.
    function getEligibleOracles() external view returns (address[] memory) {
        return eligibleOracles.asArray();
    }

    /// @notice Returns the minimum stake among currently eligible oracles (0 if eligibleOracles is empty).
    function getMinEligibleOracleStake() external view returns (uint256) {
        uint256 len = eligibleOracles.length();
        if (len == 0) {
            return 0;
        }
        uint256 minStake = uint256(-1);
        for (uint256 i = 0; i < len; i++) {
            uint256 ownerStake = getStake(eligibleOracles.at(i));
            if (ownerStake < minStake) {
                minStake = ownerStake;
            }
        }
        return minStake;
    }

    /// @notice Returns the timestamp when an oracle owner entered eligibleOracles (0 for legacy registrations).
    function getRegisteredAt(address ownerAddr) external view returns (uint256) {
        return registeredAt[ownerAddr];
    }

    /// @notice Returns the current oracle address change window start timestamp and change count for an owner.
    function getOracleAddressChangeInfo(
        address ownerAddr
    ) external view returns (uint256 windowStart, uint256 count) {
        AddressChangeWindow storage window = oracleAddressChanges[ownerAddr];
        return (uint256(window.windowStart), uint256(window.count));
    }

    /// @dev Enforces the maximum number of oracle address changes per window for a given owner.
    function _recordOracleAddressChange(address ownerAddr) private {
        AddressChangeWindow storage window = oracleAddressChanges[ownerAddr];
        // solhint-disable-next-line not-rely-on-time
        uint256 currentTime = block.timestamp;
        if (
            window.windowStart == 0 ||
            currentTime >= uint256(window.windowStart).add(ORACLE_ADDRESS_CHANGE_WINDOW)
        ) {
            window.windowStart = uint128(currentTime);
            window.count = 1;
        } else {
            require(
                uint256(window.count) < MAX_ORACLE_ADDRESS_CHANGES,
                "Oracle address change limit reached"
            );
            window.count = uint128(uint256(window.count).add(1));
        }
    }

    /// @dev Returns true if an oracle owner is currently subscribed to at least one registered coin pair.
    function _isSubscribedToAny(address ownerAddr) private view returns (bool) {
        uint256 coinPairCount = coinPairRegisterData._getCoinPairCount();
        for (uint256 i = 0; i < coinPairCount; i++) {
            CoinPairPrice cp = _getCoinPairAddress(coinPairRegisterData._getCoinPairAtIndex(i));
            if (cp.isSubscribed(ownerAddr)) {
                return true;
            }
        }
        return false;
    }

    /// @dev Selects the best eviction candidate among eligibleOracles (always bounded by maxEligibleOracles).
    ///      Priority 1: lowest-staked eligible oracle not subscribed to any coin pair whose registration grace period has elapsed
    ///                  (can be evicted regardless of stake).
    ///      Priority 2: lowest-staked eligible oracle that is subscribed or still within its registration grace period
    ///                  (requires new registrant to have strictly higher stake).
    function _findEvictionCandidate()
        private
        view
        returns (address candidate, uint256 candidateStake, bool isIdleUnsubscribed)
    {
        uint256 minIdleStake = uint256(-1);
        address minIdleOwner = address(0);
        uint256 minActiveStake = uint256(-1);
        address minActiveOwner = address(0);

        uint256 len = eligibleOracles.length();
        for (uint256 i = 0; i < len; i++) {
            address owner = eligibleOracles.at(i);
            uint256 ownerStake = getStake(owner);
            // solhint-disable-next-line not-rely-on-time
            bool graceElapsed = block.timestamp >= registeredAt[owner].add(REGISTRATION_GRACE_PERIOD);
            if (graceElapsed && !_isSubscribedToAny(owner)) {
                if (ownerStake < minIdleStake) {
                    minIdleStake = ownerStake;
                    minIdleOwner = owner;
                }
            } else {
                if (ownerStake < minActiveStake) {
                    minActiveStake = ownerStake;
                    minActiveOwner = owner;
                }
            }
        }

        if (minIdleOwner != address(0)) {
            return (minIdleOwner, minIdleStake, true);
        }
        return (minActiveOwner, minActiveStake, false);
    }

    /// @dev Enters an oracle owner into eligibleOracles, evicting the best candidate if full.
    function _enterEligibleOracles(address ownerAddr) private {
        require(!eligibleOracles.contains(ownerAddr), "Oracle already eligible");

        uint256 ownerStake = getStake(ownerAddr);
        if (eligibleOracles.length() >= maxEligibleOracles) {
            (
                address victim,
                uint256 victimStake,
                bool victimIdleUnsubscribed
            ) = _findEvictionCandidate();
            require(
                victim != address(0) &&
                    (ownerStake > victimStake ||
                        (victimIdleUnsubscribed && ownerStake >= minCPSubscriptionStake)),
                "Not enough stake to register"
            );
            _evictOracle(victim);
        }

        eligibleOracles.add(ownerAddr);
        // solhint-disable-next-line not-rely-on-time
        registeredAt[ownerAddr] = block.timestamp;
        emit OracleEligibleAdded(ownerAddr);
    }

    /// @dev Removes an evicted oracle from eligibleOracles and unsubscribes it from all coin pairs.
    ///      Its identity remains in registeredOracles so any active round completes uninterrupted.
    function _evictOracle(address ownerAddr) private {
        eligibleOracles.remove(ownerAddr);
        _unsubscribeAll(ownerAddr);
        delete registeredAt[ownerAddr];
        emit OracleEvicted(ownerAddr);
    }

    /// @notice Returns true if an oracle satisfies conditions to be removed from system.
    /// @param ownerAddr the address of the owner of the oracle to lookup.
    function _canRemoveOracle(address ownerAddr) private view returns (bool) {
        uint256 coinPairCount = coinPairRegisterData._getCoinPairCount();
        for (uint256 i = 0; i < coinPairCount; i++) {
            CoinPairPrice cp = _getCoinPairAddress(coinPairRegisterData._getCoinPairAtIndex(i));
            if (cp.isOracleInCurrentRound(ownerAddr)) {
                return false;
            }
        }
        return true;
    }

    /// @dev Unsubscribe a registered oracle from participating in all registered coin-pairs
    /// @param ownerAddr Address of the oracle owner.
    function _unsubscribeAll(address ownerAddr) private {
        uint256 coinPairCount = coinPairRegisterData._getCoinPairCount();
        for (uint256 i = 0; i < coinPairCount; i++) {
            CoinPairPrice cp = _getCoinPairAddress(coinPairRegisterData._getCoinPairAtIndex(i));
            if (cp.isSubscribed(ownerAddr)) {
                cp.unsubscribe(ownerAddr);
            }
        }
    }

    // A change contract can act as the owner of an Oracle
    /// @param oracleOwner Message sender's address
    function _isOwnerRegistered(address oracleOwner) private view returns (bool) {
        return registeredOracles._isOwnerRegistered(oracleOwner);
    }

    /// @notice Return the contract address for a specified registered coin pair.
    /// @param coinpair Coin-pair string to lookup (e.g: BTCUSD)
    /// @return address Address of contract or zero if does not exist or was deleted.
    function _getCoinPairAddress(bytes32 coinpair) private view returns (CoinPairPrice) {
        return CoinPairPrice(coinPairRegisterData._getContractAddress(coinpair));
    }
}
