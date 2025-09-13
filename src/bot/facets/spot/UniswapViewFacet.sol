// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "../../libraries/util/Util.sol";
import "../../interfaces/dex/IDexViewFacet.sol";
import "../../interfaces/Modifiers.sol";

contract UniswapViewFacet is IDexViewFacet, Modifiers {
    using LibUniswapStorage for LibUniswapStorage.UniswapStorage;

    function setUniswapStorage(LibUniswapStorage.UniswapStorage memory params) external onlyAdmin {
        LibUniswapStorage.uni().pool = params.pool;
        LibUniswapStorage.uni().npmAddress = params.npmAddress;
        LibUniswapStorage.uni().factory = params.factory;
        // LibUniswapStorage.uni().tokenId = params.tokenId;
        LibUniswapStorage.uni().swapRouter = params.swapRouter;
        LibUniswapStorage.uni().quoterV2 = params.quoterV2;

        LibUniswapStorage.uni().usdt = params.usdt;
        LibUniswapStorage.uni().alpha = params.alpha;
        LibUniswapStorage.uni().usdc = params.usdc;

        LibUniswapStorage.uni().routeFeeCnt = uint8(params.routeFees.length);
        unchecked {
            for (uint i = 0; i < params.routeFees.length; i++) {
                LibUniswapStorage.uni().routeFees[i] = params.routeFees[i];
            }
            for (uint i = params.routeFees.length; i < 3; i++) {
                LibUniswapStorage.uni().routeFees[i] = 0;
            }
        }
    }

    // ---- views ----
    function _getPool() internal view returns (IUniswapV3Pool) { return IUniswapV3Pool(LibUniswapStorage.uni().pool); }
    function _getNpm()  internal view returns (INonfungiblePositionManager) { return INonfungiblePositionManager(LibUniswapStorage.uni().npmAddress); }

    function getStorage() public view returns (LibUniswapStorage.UniswapStorage memory) {
        return LibUniswapStorage.uni();
    }

    function getTickSpacing() public view returns (int24) { return _getPool().tickSpacing(); }
    function getCurrentTick() public view returns (int24 t) { (,t,, , , ,) = _getPool().slot0(); }

    function getPoolClosestTicks() public view returns (int24 tickLower, int24 tickUpper) {
        int24 currentTick = getCurrentTick();
        int24 spacing     = getTickSpacing();
        if (currentTick >= 0) {
            tickUpper = (currentTick / spacing) * spacing + spacing;
            tickLower = tickUpper - spacing;
            if (tickUpper == currentTick) { tickUpper += spacing; tickLower += spacing; }
        } else {
            tickUpper = (currentTick / spacing) * spacing;
            tickLower = tickUpper - spacing;
            if (tickUpper == currentTick) { tickUpper += spacing; tickLower += spacing; }
        }
    }

    function getPositionTicks() public view returns (int24 tickLower, int24 tickUpper) {
        uint256 id = LibUniswapStorage.uni().tokenId;
        if (id == 0) return (0,0);
        (,,,,, tickLower, tickUpper, , , , ,) = _getNpm().positions(id);
    }

    function getPrice() public view returns (uint256 currentPrice1e18) {
        (uint160 sqrtRatioX96,, , , , ,) = _getPool().slot0();
        currentPrice1e18 = FullMath.mulDiv(uint256(sqrtRatioX96), uint256(sqrtRatioX96) * 1e18, 2**192);
    }

    function getAmounts() public view returns (uint256 amount0, uint256 amount1) {
        uint256 id = LibUniswapStorage.uni().tokenId;
        if (id == 0) return (0,0);
        (uint160 sqrtRatioX96,, , , , ,) = _getPool().slot0();
        (int24 tl, int24 tu) = getPositionTicks();
        if (tl == 0 && tu == 0) return (0,0);
        (,,,,,, , uint128 L, , , ,) = _getNpm().positions(id);
        if (L == 0) return (0,0);
        uint160 sqrtA = TickMath.getSqrtRatioAtTick(tl);
        uint160 sqrtB = TickMath.getSqrtRatioAtTick(tu);
        (amount0, amount1) = LiquidityAmounts.getAmountsForLiquidity(sqrtRatioX96, sqrtA, sqrtB, L);
    }

    function tokenId() public view returns (uint256) {
        return LibUniswapStorage.uni().tokenId;
    }

}