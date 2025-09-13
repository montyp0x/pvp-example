// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "../../libraries/spot/LibUniswapStorage.sol";


interface IDexViewFacet {
    function getTickSpacing() external view returns (int24);
    function getCurrentTick() external view returns (int24 t);
    function getPoolClosestTicks() external view returns (int24 tickLower, int24 tickUpper);
    function getPositionTicks() external view returns (int24 tickLower, int24 tickUpper);
    function getPrice() external view returns (uint256 currentPrice1e18);
    function getAmounts() external view returns (uint256 amount0, uint256 amount1);
    function tokenId() external view returns (uint256);

    function setUniswapStorage(LibUniswapStorage.UniswapStorage memory params) external;
}