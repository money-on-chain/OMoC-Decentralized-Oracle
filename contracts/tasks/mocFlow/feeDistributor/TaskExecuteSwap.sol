// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.24;

import { ITask } from "../../../ITask.sol";

contract TaskExecuteSwap is ITask {
    error ZeroAddress();
    error IdenticalTokens();

    IMocFeeDistributorSwap public immutable feeDistributor;
    address public immutable tokenIn;
    address public immutable tokenOut;
    uint256 public lastRevertTimestamp;
    /// @notice Consecutive swap errors recorded outside backoff; reset after a successful execution.
    uint256 public errorCount;
    uint256 public immutable BASE_SLEEP_TIME;
    uint256 public immutable MAX_REVERT_SLEEP_TIME;

    event ExecuteSwapReverted(string reason, bytes data);

    /**
     * @notice Constructor
     * @dev A zero base or maximum disables the retry delay.
     * @param feeDistributor_ Address of the MocFeeDistributor contract.
     * @param tokenIn_ Input token address (address(0) for native rBTC).
     * @param tokenOut_ Output token address (address(0) for native rBTC).
     * @param baseRevertSleepTime_ Initial delay in seconds after a revert.
     * @param maxRevertSleepTime_ Maximum delay in seconds after consecutive reverts.
     */
    constructor(
        address feeDistributor_,
        address tokenIn_,
        address tokenOut_,
        uint256 baseRevertSleepTime_,
        uint256 maxRevertSleepTime_
    ) {
        if (feeDistributor_ == address(0)) revert ZeroAddress();
        if (tokenIn_ == tokenOut_) revert IdenticalTokens();
        feeDistributor = IMocFeeDistributorSwap(feeDistributor_);
        tokenIn = tokenIn_;
        tokenOut = tokenOut_;
        BASE_SLEEP_TIME = baseRevertSleepTime_;
        MAX_REVERT_SLEEP_TIME = maxRevertSleepTime_;
    }

    /**
     * @inheritdoc ITask
     */
    function checkTask() public view returns (bool) {
        bool backoffComplete = errorCount == 0 || block.timestamp - lastRevertTimestamp >= currentRevertSleepTime();
        return backoffComplete && feeDistributor.readyToExecuteSwap(tokenIn, tokenOut);
    }

    /// @notice Current retry delay: min(BASE_SLEEP_TIME * 2**(errorCount - 1), MAX_REVERT_SLEEP_TIME).
    function currentRevertSleepTime() public view returns (uint256) {
        if (errorCount == 0 || BASE_SLEEP_TIME == 0) return 0;
        uint256 exponent = errorCount - 1;
        // Right shifts of 256 bits or more yield zero, so this also handles large error counts.
        if (BASE_SLEEP_TIME > (MAX_REVERT_SLEEP_TIME >> exponent)) {
            return MAX_REVERT_SLEEP_TIME;
        }
        return BASE_SLEEP_TIME << exponent;
    }

    /**
     * @inheritdoc ITask
     */
    function runTask() external {
        try feeDistributor.executeSwap(tokenIn, tokenOut) {
            errorCount = 0;
            lastRevertTimestamp = 0;
        } catch Error(string memory reason) {
            _recordError();
            emit ExecuteSwapReverted(reason, "");
        } catch (bytes memory data) {
            _recordError();
            emit ExecuteSwapReverted("", data);
        }
    }

    function _recordError() private {
        // Keep attempts callable without letting failures during backoff extend the wait.
        if (errorCount != 0 && block.timestamp - lastRevertTimestamp < currentRevertSleepTime()) return;

        ++errorCount;
        lastRevertTimestamp = block.timestamp;
    }
}

interface IMocFeeDistributorSwap {
    function readyToExecuteSwap(address tokenIn_, address tokenOut_) external view returns (bool);
    function executeSwap(address tokenIn_, address tokenOut_) external;
}
