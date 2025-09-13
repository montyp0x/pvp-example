// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;


interface IDexQuotesFacet {
    function swapBestExactIn(address tokenIn, address tokenOut, uint256 amountIn, uint256 slippageBps)
        external returns (uint256 amountOut);

    function bestQuoteExactIn(address tokenIn, address tokenOut, uint256 amountIn, bool skip)
        external returns (bytes memory path, uint256 amountOut);
}