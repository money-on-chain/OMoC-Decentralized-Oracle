// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.6.12;

import {SafeMath} from "@openzeppelin/contracts-ethereum-package/contracts/math/SafeMath.sol";
import {Initializable} from "@openzeppelin/contracts-ethereum-package/contracts/Initializable.sol";
import {IERC20} from "@openzeppelin/contracts-ethereum-package/contracts/token/ERC20/IERC20.sol";
import {Governed} from "@moc/periphery/contracts/moc-governance/Governance/Governed.sol";
import {IterableWhitelistLib, IIterableWhitelist} from "./libs/IterableWhitelistLib.sol";
import {RoundInfoLib} from "./libs/RoundInfoLib.sol";
import {SubscribedOraclesLib} from "./libs/SubscribedOraclesLib.sol";
import {OracleManager} from "./OracleManager.sol";
import {IRegistry} from "@moc/periphery/contracts/IRegistry.sol";


/*
    Abstract contract meant to be reused with all the configurable parameters of CoinPairPrice.
*/
contract CoinPairPriceStorage is Initializable, Governed, IIterableWhitelist {
    using SafeMath for uint256;
    using RoundInfoLib for RoundInfoLib.RoundInfo;
    using IterableWhitelistLib for IterableWhitelistLib.IterableWhitelistData;

    // The publish message has a version field
    uint256 public constant PUBLISH_MESSAGE_VERSION = 3;
    uint256 public constant PUBLISH_MESSAGE_VERSION_WITH_EXPIRATION = 4;

    // Maximum number of subscribed oracles.
    uint256 internal maxSubscribedOraclesPerRound;

    // Round information.
    RoundInfoLib.RoundInfo internal roundInfo;

    // The subscribed oracles to this coin-pair.
    SubscribedOraclesLib.SubscribedOracles internal subscribedOracles;

    // Whitelist used to store the addresses of contracts that can peek prices.
    IterableWhitelistLib.IterableWhitelistData internal pricePeekWhitelistData;

    // Whitelist used for emergency price publishing
    IterableWhitelistLib.IterableWhitelistData internal emergencyPublishWhitelistData;

    // The current price, accessible only by whitelisted contracts.
    uint256 internal currentPrice;

    // The coin-pair for which prices are reported in this contract.
    bytes32 internal coinPair;

    // The block where the last price publication occurred.
    uint256 internal lastPublicationBlock;

    // The amount of block during which a price is considered valid
    uint256 internal validPricePeriodInBlocks;

    // After emergencyPublishingPeriodInBlocks from last publication the emergency whitelisted oracles can publish
    uint256 internal emergencyPublishingPeriodInBlocks;

    OracleManager internal oracleManager;

    IERC20 internal token;

    IRegistry internal registry;

    // Maximum consecutive rounds without signature contribution before auto-unsubscribe.
    // 0 disables the mechanism.
    uint256 internal maxMissedSigRounds;

    // Consecutive rounds where each selected oracle owner did not sign a valid publication/execution.
    mapping(address => uint256) internal missedSignatureRoundsByOracle;

    // Last round number where each oracle owner signed a valid publication/execution.
    mapping(address => uint256) internal lastSignedRoundByOracle;

    enum PriceQueryMode {
        Ok,
        Invalid,
        Revert
    }

    // Forced price query mode. 0 = Ok, 1 = Invalid, 2 = Revert.
    PriceQueryMode internal priceQueryMode;

    // Whitelist of addresses allowed to change the forced price query mode.
    IterableWhitelistLib.IterableWhitelistData internal priceQueryModeWhitelistData;

    // Block number recorded when an oracle owner was added to the running round.
    // Used to prevent subscribe-and-withdraw quorum toggling.
    mapping(address => uint256) internal joinedAtBlock;

    // Empty internal constructor, to prevent people from mistakenly deploying
    // an instance of this contract, which should be used via inheritance.
    // solhint-disable-next-line no-empty-blocks
    constructor() internal {}

    // Reserved storage space to allow for layout changes in the future.
    uint256[43] private ______gap;

    /**
      @notice Modifier that protects the function
      @dev You should use this modifier in any function that should be called only by oracle manager
     */
    modifier onlyOracleManager() {
        require(msg.sender == address(oracleManager), "Oracle manager only");
        _;
    }
}
