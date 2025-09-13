// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;


interface IDexManageFacet {
    function manage(uint8 mode, uint256 slippageBps, address pool) external;
    function exit() external;
}