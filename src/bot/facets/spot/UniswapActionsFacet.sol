// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../../libraries/spot/LibUniswapStorage.sol";
import "../../interfaces/Modifiers.sol";
import "../../interfaces/dex/IDexActionsFacet.sol";
import "../../interfaces/IDexFacet.sol";

contract UniswapActionsFacet is IDexActionsFacet, Modifiers {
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

    // ───────────────────────────── Max-L for текущего диапазона ─────────────────────────────
    function _maximizeLForDirection(
        bool zeroForOne,
        address token0, address token1,
        uint256 bal0, uint256 bal1,
        uint160 sqrtP, uint160 sqrtL, uint160 sqrtU
    ) internal returns (uint256 bestIn, uint256 bestOut, uint256 bestL)
    {
        bestL = LiquidityAmounts.getLiquidityForAmounts(sqrtP, sqrtL, sqrtU, bal0, bal1);

        uint256 avail = zeroForOne ? bal0 : bal1;
        if (avail < MIN_IN) return (0, 0, bestL);

        (bytes memory bestPath,) = IDexFacet(address(this)).bestQuoteExactIn(
            zeroForOne ? token0 : token1,
            zeroForOne ? token1 : token0,
            avail,
            true
        );
        if (bestPath.length == 0) return (0, 0, bestL);

        uint16[6] memory grid = getGrid();
        for (uint i=0; i<grid.length; i++) {
            uint256 inAmt = (avail * grid[i]) / 10_000;
            if (inAmt < MIN_IN) continue;

            uint256 outAmt = _quotePathOut(bestPath, inAmt);
            if (outAmt == 0) continue;

            uint256 a0 = zeroForOne ? (bal0 - inAmt) : (bal0 + outAmt);
            uint256 a1 = zeroForOne ? (bal1 + outAmt) : (bal1 - inAmt);
            uint256 L  = LiquidityAmounts.getLiquidityForAmounts(sqrtP, sqrtL, sqrtU, a0, a1);

            if (L > bestL) { bestL = L; bestIn = inAmt; bestOut = outAmt; }
        }
    }

    // helper: расчёт ребаланса под произвольные тики
    function _calcRebalanceMaxLForTicks(
        int24 tL, int24 tU,
        address token0, address token1,
        uint256 bal0, uint256 bal1
    ) internal returns (bool zeroForOne, uint256 amountIn, uint256 quotedOut)
    {
        (uint160 sqrtP, uint160 sqrtL, uint160 sqrtU) = _sqrtTripletWithTicks(tL, tU);

        uint256 bestL = LiquidityAmounts.getLiquidityForAmounts(sqrtP, sqrtL, sqrtU, bal0, bal1);
        bool bestDir; uint256 bestIn; uint256 bestOut;

        if (bal0 >= MIN_IN) {
            (uint256 in0, uint256 out0, uint256 L0) =
                _maximizeLForDirection(true,  token0, token1, bal0, bal1, sqrtP, sqrtL, sqrtU);
            if (L0 > bestL) { bestL = L0; bestDir = true;  bestIn = in0; bestOut = out0; }
        }
        if (bal1 >= MIN_IN) {
            (uint256 in1, uint256 out1, uint256 L1) =
                _maximizeLForDirection(false, token0, token1, bal0, bal1, sqrtP, sqrtL, sqrtU);
            if (L1 > bestL) { bestL = L1; bestDir = false; bestIn = in1; bestOut = out1; }
        }

        if (bestIn == 0 || bestOut == 0) return (false, 0, 0);
        return (bestDir, bestIn, bestOut);
    }

    // вариант: инвест в заданный диапазон lower/upper
    function _sweepOnceIntoRangeAtTicks(
        bool firstMint,
        int24 lower, int24 upper,
        uint256 slippageBps
    ) internal returns (uint256 used0, uint256 used1)
    {
        address token0 = _pool().token0();
        address token1 = _pool().token1();

        (uint160 sP, uint160 sL, uint160 sU) = _sqrtTripletWithTicks(lower, upper);
        uint256 bal0 = IERC20(token0).balanceOf(address(this));
        uint256 bal1 = IERC20(token1).balanceOf(address(this));

        (bool zf1, uint256 amtIn,) =
            _calcRebalanceMaxLForTicks(lower, upper, token0, token1, bal0, bal1);
        if (amtIn >= MIN_IN) {
            (bytes memory path, uint256 qOut) =
                IDexFacet(address(this)).bestQuoteExactIn(zf1 ? token0 : token1, zf1 ? token1 : token0, amtIn, true);
            if (path.length > 0 && qOut > 0) {
                uint256 minOutFinal = (qOut * (10_000 - slippageBps)) / 10_000;
                _safeApprove(zf1 ? token0 : token1, address(_router()), amtIn);
                _router().exactInput(
                    ISwapRouter.ExactInputParams({
                        path: path,
                        recipient: address(this),
                        amountIn: amtIn,
                        amountOutMinimum: minOutFinal
                    })
                );
            }
        }
        sP; sL; sU; // silence, для наглядности могли бы использовать в дебаг-ивентах

        // 2) докладываем в нужный диапазон
        uint256 a0 = IERC20(token0).balanceOf(address(this));
        uint256 a1 = IERC20(token1).balanceOf(address(this));
        if (a0 <= DUST && a1 <= DUST) return (0, 0);

        if (a0 > 0) _safeApprove(token0, LibUniswapStorage.uni().npmAddress, a0);
        if (a1 > 0) _safeApprove(token1, LibUniswapStorage.uni().npmAddress, a1);

        if (firstMint) {
            (uint256 id, uint128 L, uint256 u0, uint256 u1) = _npm().mint(
                INonfungiblePositionManager.MintParams({
                    token0: token0,
                    token1: token1,
                    fee:    _pool().fee(),
                    tickLower: lower,
                    tickUpper: upper,
                    amount0Desired: a0,
                    amount1Desired: a1,
                    amount0Min: 0,
                    amount1Min: 0,
                    recipient: address(this),
                    deadline: block.timestamp + 300
                })
            );
            LibUniswapStorage.uni().tokenId = id;
            used0 = u0; used1 = u1;  L;
        } else {
            (uint128 L, uint256 u0, uint256 u1) = _npm().increaseLiquidity(
                INonfungiblePositionManager.IncreaseLiquidityParams({
                    tokenId: LibUniswapStorage.uni().tokenId,
                    amount0Desired: a0,
                    amount1Desired: a1,
                    amount0Min: 0,
                    amount1Min: 0,
                    deadline: block.timestamp + 300
                })
            );
            used0 = u0; used1 = u1;  L;
        }
    }


    function sweepIntoRangeWithIterationsAtTicks(
        int24 lower,
        int24 upper,
        bool firstMint,
        uint256 slippageBps
    ) public onlyDiamond {
        for (uint256 i = 0; i < MAX_SWEEP_ITERS; ++i) {
            (uint256 u0, uint256 u1) = _sweepOnceIntoRangeAtTicks(firstMint && i == 0, lower, upper, slippageBps);
            if (u0 <= DUST && u1 <= DUST) break;

            address t0 = _pool().token0();
            address t1 = _pool().token1();
            if (IERC20(t0).balanceOf(address(this)) <= DUST && IERC20(t1).balanceOf(address(this)) <= DUST) break;
        }
    }

    // ───────────────────────────── External entry points ─────────────────────────────
    // “старый” расчёт (по ближнему диапазону)
    function calcRebalanceAmountMaxLiquidity(
        address token0, address token1, uint24 /*fee*/,
        uint256 bal0, uint256 bal1
    ) public returns (bool zeroForOne, uint256 amountIn, uint256 quotedOut)
    {
        (uint160 sqrtP, uint160 sqrtL, uint160 sqrtU) = _sqrtTriplet();

        uint256 bestL = LiquidityAmounts.getLiquidityForAmounts(sqrtP, sqrtL, sqrtU, bal0, bal1);
        bool bestDir; uint256 bestIn; uint256 bestOut;

        if (bal0 >= MIN_IN) {
            (uint256 in0, uint256 out0, uint256 L0) =
                _maximizeLForDirection(true,  token0, token1, bal0, bal1, sqrtP, sqrtL, sqrtU);
            if (L0 > bestL) { bestL = L0; bestDir = true;  bestIn = in0; bestOut = out0; }
        }
        if (bal1 >= MIN_IN) {
            (uint256 in1, uint256 out1, uint256 L1) =
                _maximizeLForDirection(false, token0, token1, bal0, bal1, sqrtP, sqrtL, sqrtU);
            if (L1 > bestL) { bestL = L1; bestDir = false; bestIn = in1; bestOut = out1; }
        }

        if (bestIn == 0 || bestOut == 0) return (false, 0, 0);
        return (bestDir, bestIn, bestOut);
    }


    /// @notice Инвестировать все idle В УКАЗАННЫЙ диапазон.
    /// Если позиция уже существует и её тики не совпадают — РЕВЕРТ (ожидается, что ManageFacet предварительно мигрирует).
    function investAllIdleAtTick(int24 lower, uint256 slippageBps) external onlyDiamond {
        if (!_isTickSane()) return;

        uint256 id = LibUniswapStorage.uni().tokenId;
        if (id == 0) {
            sweepIntoRangeWithIterationsAtTicks(lower, lower + _pool().tickSpacing(), true /* mint */, slippageBps);
            return;
        }

        // проверим соответствие тиков
        (, , , , , int24 tl, int24 tu, uint128 L, , , ,) = _npm().positions(id);
        require(L > 0, "empty position");
        require(tl == lower && tu == lower + _pool().tickSpacing(), "tick mismatch");

        sweepIntoRangeWithIterationsAtTicks(lower, lower + _pool().tickSpacing(), false /* increase */, slippageBps);
    }
}
