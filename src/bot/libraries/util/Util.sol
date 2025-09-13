// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "./UniswapV3.sol";

library Util {
    function getSqrtRatioByPrice(uint256 price, uint256 decimals) internal pure returns (uint160) {
        return SafeCast.toUint160(sqrt(FullMath.mulDiv(price, 2 ** 192, 10 ** decimals)));
    }

    function getPriceBySqrtRatio(uint160 sqrtRatio, uint256 decimals) internal pure returns (uint256) {
        return FullMath.mulDiv(uint256(sqrtRatio), uint256(sqrtRatio) * decimals, 2 ** 192);
    }

    function priceToTick(uint256 price, uint256 dec0, int24 tickSpacing) internal pure returns (int24 tick) {

        tick = TickMath.getTickAtSqrtRatio(getSqrtRatioByPrice(price, dec0));

        if (tick % tickSpacing != 0) {
            tick = tick > 0 ? tick - tick % tickSpacing : tick - tickSpacing - (tick % tickSpacing);
        }
    }

    function sqrt(uint y) internal pure returns (uint z) {
        if (y > 3) {
            z = y;
            uint x = y / 2 + 1;
            while (x < z) {
                z = x;
                x = (y / x + x) / 2;
            }
        } else if (y != 0) {
            z = 1;
        }
    }
}

