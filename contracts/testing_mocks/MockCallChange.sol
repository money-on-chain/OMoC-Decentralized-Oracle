// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.6.12;

import {ChangeContract} from "@moc/periphery/contracts/moc-governance/Governance/ChangeContract.sol";

/// @dev Test helper changer that forwards a single low-level call to a target contract.
contract MockCallChange is ChangeContract {
    address public target;
    bytes public callData;

    constructor(address _target, bytes memory _callData) public {
        target = _target;
        callData = _callData;
    }

    function execute() external override {
        (bool success, bytes memory ret) = target.call(callData);
        if (!success) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}
