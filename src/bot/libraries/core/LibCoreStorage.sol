// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

library LibCoreStorage {

    bytes32 constant CORE_STORAGE_POSITION = keccak256("core.storage");

    struct CoreStorage {
        address diamond;
    }

    function coreStorage() internal pure returns (CoreStorage storage ds) {
        bytes32 position = CORE_STORAGE_POSITION;
        assembly {
            ds.slot := position
        }
    }
}