// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;


interface IDexActionsFacet {
    function investAllIdleAtTick(int24 tickLower, uint256 /*slippageBps*/) external;
    function withdraw(address token) external;
}