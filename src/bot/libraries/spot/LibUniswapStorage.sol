// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

library LibUniswapStorage {
    bytes32 internal constant UNISWAP_STORAGE_POSITION = keccak256("uniswap.storage");

    struct UniswapStorage {
        address pool;
        address npmAddress;
        address factory;
        uint256 tokenId;
        address swapRouter;
        address quoterV2;
        address usdt;
        address alpha;
        address usdc;
        uint24[4] routeFees;
        uint8 routeFeeCnt;
    }

    function uni() internal pure returns (UniswapStorage storage s) {
        bytes32 position = UNISWAP_STORAGE_POSITION;
        assembly { s.slot := position }
    }
}
