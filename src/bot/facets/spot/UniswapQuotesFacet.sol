// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../../libraries/spot/LibUniswapStorage.sol";
import "../../interfaces/Modifiers.sol";
import "../../interfaces/dex/IDexQuotesFacet.sol";
import "../../interfaces/IDexFacet.sol";

contract UniswapQuotesFacet is IDexQuotesFacet, Modifiers {
    using LibUniswapStorage for LibUniswapStorage.UniswapStorage;

    // ───────────────────────────── Guards & params ─────────────────────────────
    int24   constant MAX_ABS_TICK_GUARD  = 10_000;
    uint256 constant MAX_SWEEP_ITERS     = 2;
    uint256 constant DUST                = 300e18;     // для 18dec токенов
    uint256 constant MIN_IN              = 10e18;       // не гоняем “пыль”
    uint128 constant MIN_POOL_LIQ        = 1;          // >0
    uint256 constant MIN_TOKENS_SUM      = 10_000e18;   // суммарный баланс токенов пула (грубый фильтр живости)

    // ───────────────────────────── Shortcuts ─────────────────────────────
    function _pool() private view returns (IUniswapV3Pool) {
        return IUniswapV3Pool(LibUniswapStorage.uni().pool);
    }
    function _npm()  private view returns (INonfungiblePositionManager) {
        return INonfungiblePositionManager(LibUniswapStorage.uni().npmAddress);
    }
    function _router() private view returns (ISwapRouter) {
        return ISwapRouter(LibUniswapStorage.uni().swapRouter);
    }
    function _quoter() private view returns (IQuoterV2) {
        return IQuoterV2(LibUniswapStorage.uni().quoterV2);
    }

    function _safeApprove(address token, address spender, uint256 amount) private {
        if (amount == 0) return;
        IERC20(token).approve(spender, 0);
        IERC20(token).approve(spender, amount);
    }

    // ───────────────────────────── Admin ─────────────────────────────
    function withdraw(address token) external onlyAdmin {
        IERC20(token).transfer(msg.sender, IERC20(token).balanceOf(address(this)));
    }

    function _isTickSane() internal view returns (bool) {
        (,int24 t,,,,,) = _pool().slot0();
        return (t <= MAX_ABS_TICK_GUARD && t >= -MAX_ABS_TICK_GUARD);
    }

    function _getPoolClosestTicks() private view returns (int24 tickLower, int24 tickUpper) {
        (,int24 tick,, , , ,) = _pool().slot0();
        int24 spacing = _pool().tickSpacing();
        // берём текущий ближний “окно-тик”
        int24 upper = (tick / spacing) * spacing;
        if (tick >= 0) {
            if (upper < tick) upper += spacing;
        } else {
            if (upper > tick) {} // already <= tick
        }
        tickUpper = upper;
        tickLower = upper - spacing;
        if (tickUpper == tick) { tickUpper += spacing; tickLower += spacing; }
    }

    function _sqrtTriplet() internal view returns (uint160 sqrtP, uint160 sqrtL, uint160 sqrtU) {
        (uint160 s,, , , , ,) = _pool().slot0();
        (int24 tL, int24 tU) = _getPoolClosestTicks();
        return (s, TickMath.getSqrtRatioAtTick(tL), TickMath.getSqrtRatioAtTick(tU));
    }
    function _sqrtTripletWithTicks(int24 tL, int24 tU) internal view returns (uint160 sqrtP, uint160 sqrtL, uint160 sqrtU) {
        (uint160 s,, , , , ,) = _pool().slot0();
        return (s, TickMath.getSqrtRatioAtTick(tL), TickMath.getSqrtRatioAtTick(tU));
    }

    // ───────────────────────────── Routing & quoting ─────────────────────────────
    function _hasPool(address tokenA, address tokenB, uint24 fee) internal view returns (address poolAddr) {
        poolAddr = IUniswapV3Factory(LibUniswapStorage.uni().factory).getPool(tokenA, tokenB, fee);
        if (poolAddr == address(0)) return address(0);
        // жив ли пул?
        try IUniswapV3Pool(poolAddr).liquidity() returns (uint128 L) {
            if (L < MIN_POOL_LIQ) return address(0);
        } catch { return address(0); }
        // балансы токенов > MIN_TOKENS_SUM
        address t0 = IUniswapV3Pool(poolAddr).token0();
        address t1 = IUniswapV3Pool(poolAddr).token1();
        uint256 sum = IERC20(t0).balanceOf(poolAddr) + IERC20(t1).balanceOf(poolAddr);
        if (sum < MIN_TOKENS_SUM) return address(0);
    }

    function _quotePathOut(bytes memory path, uint256 amountIn) internal returns (uint256 out) {
        if (path.length == 0 || amountIn == 0) return 0;
        try _quoter().quoteExactInput(path, amountIn)
            returns (uint256 aOut, uint160[] memory, uint32[] memory, uint256)
        { return aOut; } catch { return 0; }
    }

    uint160 constant MIN_SQRT_RATIO_PLUS1 = 4295128739 + 1;
    uint160 constant MAX_SQRT_RATIO_MINUS1 = 1461446703485210103287273052203988822378723970342 - 1;

    // Насколько «отпускаем» цену при квоте (в bps). 500 = 5%
    uint256 constant QUOTE_BOUND_BPS = 1000;

    function _sqrtLimitBounded(address pool, address tokenIn) internal view returns (uint160 limit) {
        (uint160 sqrtP,,,,,,) = IUniswapV3Pool(pool).slot0();
        bool zeroForOne = (tokenIn == IUniswapV3Pool(pool).token0());

        // ВАЖНО: ограничиваем *sqrt*-цену на ±5% (проще и безопасно для газа).
        // Если хочешь именно ±5% по *обычной* цене, умножь на ~sqrt(1±0.05) ≈ 10247/10000 и 9747/10000.
        if (zeroForOne) {
            // token0 -> token1: лимит должен быть НИЖЕ текущей sqrt-цены
            uint256 lim = (uint256(sqrtP) * (10000 - QUOTE_BOUND_BPS)) / 10000;
            if (lim < MIN_SQRT_RATIO_PLUS1) lim = MIN_SQRT_RATIO_PLUS1;
            limit = uint160(lim);
        } else {
            // token1 -> token0: лимит должен быть ВЫШЕ текущей sqrt-цены
            uint256 lim = (uint256(sqrtP) * (10000 + QUOTE_BOUND_BPS)) / 10000;
            if (lim > MAX_SQRT_RATIO_MINUS1) lim = MAX_SQRT_RATIO_MINUS1;
            limit = uint160(lim);
        }
    }


    // сетка долей (в bps от доступного side)
    function getGrid() public pure returns (uint16[6] memory) {
        return [uint16(1000), uint16(2500), uint16(4000), uint16(5500), uint16(7000), uint16(8500)];
    }

    function _bestQuoteExactIn(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        bool skip
    ) internal returns (bytes memory bestPath, uint256 bestOut) {
        LibUniswapStorage.UniswapStorage storage S = LibUniswapStorage.uni();
        if (amountIn < MIN_IN) return ("", 0);

        uint24 currentFee = _pool().fee();

        // 1) однохоповые: tokenIn -> tokenOut
        for (uint256 i = 0; i < S.routeFeeCnt; ++i) {
            uint24 f = S.routeFees[i];
            if (skip && f == currentFee) continue;

            address pool = _hasPool(tokenIn, tokenOut, f);
            if (pool == address(0)) continue;

            uint160 limit = _sqrtLimitBounded(pool, tokenIn);

            try _quoter().quoteExactInputSingle(
                IQuoterV2.QuoteExactInputSingleParams({
                    tokenIn: tokenIn,
                    tokenOut: tokenOut,
                    amountIn: amountIn,
                    fee: f,
                    sqrtPriceLimitX96: limit
                })
            ) returns (uint256 out, uint160 , uint32, uint256) {
                if (out > bestOut) {
                    bestOut  = out;
                    bestPath = abi.encodePacked(tokenIn, f, tokenOut);
                }
            } catch {
                // квота с таким лимитом не прошла — пропускаем
            }
        }

        // 2) двуххоповые: tokenIn -> mid -> tokenOut
        address[3] memory mids = [S.usdt, S.usdc, S.alpha];
        for (uint256 m = 0; m < mids.length; ++m) {
            address mid = mids[m];

            for (uint256 i = 0; i < S.routeFeeCnt; ++i) {
                uint24 f1 = S.routeFees[i];
                if (skip && f1 == currentFee) continue;

                address poolA = _hasPool(tokenIn, mid, f1);
                if (poolA == address(0)) continue;

                // hop#1: tokenIn -> mid
                uint160 limitA = _sqrtLimitBounded(poolA, tokenIn);
                uint256 amtMid;
                try _quoter().quoteExactInputSingle(
                    IQuoterV2.QuoteExactInputSingleParams({
                        tokenIn: tokenIn,
                        tokenOut: mid,
                        amountIn: amountIn,
                        fee: f1,
                        sqrtPriceLimitX96: limitA
                    })
                ) returns (uint256 outA, uint160 , uint32, uint256) {
                    amtMid = outA;
                } catch {
                    continue;
                }
                if (amtMid == 0) continue;

                for (uint256 j = 0; j < S.routeFeeCnt; ++j) {
                    uint24 f2 = S.routeFees[j];
                    if (skip && f2 == currentFee) continue;

                    address poolB = _hasPool(mid, tokenOut, f2);
                    if (poolB == address(0)) continue;
                    if (poolA == poolB)       continue; // избегаем LOK в Quoter

                    // hop#2: mid -> tokenOut
                    uint160 limitB = _sqrtLimitBounded(poolB, mid);
                    try _quoter().quoteExactInputSingle(
                        IQuoterV2.QuoteExactInputSingleParams({
                            tokenIn: mid,
                            tokenOut: tokenOut,
                            amountIn: amtMid,
                            fee: f2,
                            sqrtPriceLimitX96: limitB
                        })
                    ) returns (uint256 outB, uint160 , uint32, uint256) {
                        if (outB > bestOut) {
                            bestOut  = outB;
                            bestPath = abi.encodePacked(tokenIn, f1, mid, f2, tokenOut);
                        }
                    } catch {
                        // не прошла — пробуем следующий f2
                    }
                }
            }
        }
    }

    // PUBLIC ручки для кросс-фасетных вызовов из Manage/Arb
    function bestQuoteExactIn(address tokenIn, address tokenOut, uint256 amountIn, bool skip)
        external
        onlyDiamond
        returns (bytes memory path, uint256 amountOut)
    { return _bestQuoteExactIn(tokenIn, tokenOut, amountIn, skip); }

    function swapBestExactIn(address tokenIn, address tokenOut, uint256 amountIn, uint256 slippageBps)
        external
        onlyDiamond
        returns (uint256 amountOut)
    {
        (bytes memory path, uint256 quoted) = _bestQuoteExactIn(tokenIn, tokenOut, amountIn, false);
        require(path.length > 0 && quoted > 0, "no route");

        uint256 minOut = quoted * (10_000 - slippageBps) / 10_000;
        _safeApprove(tokenIn, address(_router()), amountIn);

        return _router().exactInput(
            ISwapRouter.ExactInputParams({
                path: path,
                recipient: address(this),
                amountIn: amountIn,
                amountOutMinimum: minOut
            })
        );
    }
}
