// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;


interface IDexArbitrageFacet {
    function arbitrage() external returns (bool);
}