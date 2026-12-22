// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.24;

import { ITask } from "../../../ITask.sol";

contract TaskIngestSources is ITask {
    error ZeroAddress();
    error InvalidMaxIngestions();

    IMocFeeDistributorIngest public immutable feeDistributor;
    uint256 public immutable maxIngestions;
    uint256 public lastRevertTimestamp;
    /// @notice Consecutive ingest errors or no-progress runs outside backoff; reset after a successful ingestion.
    uint256 public errorCount;
    uint256 public immutable BASE_SLEEP_TIME;
    uint256 public immutable MAX_REVERT_SLEEP_TIME;

    event IngestSourcesNoProgress();
    event IngestSourcesReverted(string reason, bytes data);

    /**
     * @notice Constructor
     * @dev A zero base or maximum disables the retry delay.
     * @param feeDistributor_ Address of the MocFeeDistributor contract.
     * @param maxIngestions_ Maximum number of ready sources to ingest per run.
     * @param baseRevertSleepTime_ Initial delay in seconds after a revert or no-progress run.
     * @param maxRevertSleepTime_ Maximum delay in seconds after consecutive failures.
     */
    constructor(
        address feeDistributor_,
        uint256 maxIngestions_,
        uint256 baseRevertSleepTime_,
        uint256 maxRevertSleepTime_
    ) {
        if (feeDistributor_ == address(0)) revert ZeroAddress();
        if (maxIngestions_ == 0) revert InvalidMaxIngestions();
        feeDistributor = IMocFeeDistributorIngest(feeDistributor_);
        maxIngestions = maxIngestions_;
        BASE_SLEEP_TIME = baseRevertSleepTime_;
        MAX_REVERT_SLEEP_TIME = maxRevertSleepTime_;
    }

    /**
     * @inheritdoc ITask
     */
    function checkTask() public view returns (bool) {
        bool backoffComplete = errorCount == 0 || block.timestamp - lastRevertTimestamp >= currentRevertSleepTime();
        return backoffComplete && feeDistributor.readyToIngestAnySource();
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
        try feeDistributor.ingestSourceBatch(maxIngestions) returns (uint256 processedCount) {
            if (processedCount > 0) {
                errorCount = 0;
                lastRevertTimestamp = 0;
            } else {
                _recordError();
                emit IngestSourcesNoProgress();
            }
        } catch Error(string memory reason) {
            _recordError();
            emit IngestSourcesReverted(reason, "");
        } catch (bytes memory data) {
            _recordError();
            emit IngestSourcesReverted("", data);
        }
    }

    function _recordError() private {
        // Keep attempts callable without letting failures during backoff extend the wait.
        if (errorCount != 0 && block.timestamp - lastRevertTimestamp < currentRevertSleepTime()) return;

        ++errorCount;
        lastRevertTimestamp = block.timestamp;
    }
}

interface IMocFeeDistributorIngest {
    function readyToIngestAnySource() external view returns (bool);
    function ingestSourceBatch(uint256 maxIngestions_) external returns (uint256);
}
