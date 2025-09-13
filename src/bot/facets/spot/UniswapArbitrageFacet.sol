// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../../libraries/spot/LibUniswapStorage.sol";
import "../../libraries/util/Util.sol"; // типы: IUniswapV3Pool, INonfungiblePositionManager, ISwapRouter, IQuoterV2, TickMath, LiquidityAmounts
import "../../interfaces/Modifiers.sol";
import "../../interfaces/IDexFacet.sol";
import "../../interfaces/dex/IDexArbitrageFacet.sol";

contract UniswapArbitrageFacet is IDexArbitrageFacet, Modifiers {
    using LibUniswapStorage for LibUniswapStorage.UniswapStorage;

    // ───────────────────────── constants / params
    uint256 constant QUOTE_CAP        = 50_000e18; // кап для квотера (ускоряет quoteExactInput)
    uint256 constant MIN_IN           = 1e15;      // не гоняем крошки
    uint256 constant DUST             = 1e15;      // пыль
    uint256 constant MIN_PROFIT_USDT  = 5e16;      // ≥ $0.05
    uint256 constant MAX_WITHDRAW_BPS = 3000;      // до 30% позиции на пополнение старта
    int24   constant EXTREME_TICK     = 10_000;    // экстремальный тик — LP не трогаем

    // ───────────────────────── shortcuts
    function _pool() private view returns (IUniswapV3Pool) {
        return IUniswapV3Pool(LibUniswapStorage.uni().pool);
    }
    function _npm()  private view returns (INonfungiblePositionManager) {
        return INonfungiblePositionManager(LibUniswapStorage.uni().npmAddress);
    }
    function _router() private view returns (ISwapRouter) {
        return ISwapRouter(LibUniswapStorage.uni().swapRouter);
    }

    // ───────────────────────── utils
    function _bal(address t) private view returns (uint256) {
        return IERC20(t).balanceOf(address(this));
    }
    function _approve(address t, address s, uint256 a) private {
        if (a == 0) return;
        IERC20(t).approve(s, 0);
        IERC20(t).approve(s, a);
    }
    function _firstToken(bytes memory path) private pure returns (address t) {
        require(path.length >= 20, "bad path");
        assembly ("memory-safe") { t := shr(96, mload(add(path, 32))) }
    }

    // цена ALPHA/USDT (token1/token0 * 1e18) — из основного LP
    function _alphaPerUsdt1e18() private view returns (uint256) {
        return IDexFacet(address(this)).getPrice();
    }

    // привести величину к USDT (для метрик/порогов)
    function _toUSDT(address token, uint256 amount) internal returns (uint256) {
        LibUniswapStorage.UniswapStorage storage S = LibUniswapStorage.uni();
        if (amount == 0) return 0;
        if (token == S.usdt) return amount;
        if (token == S.alpha) {
            uint256 px = _alphaPerUsdt1e18(); // alpha/usdt * 1e18
            return (amount * px) / 1e18;
        }
        if (token == S.usdc) {
            (bytes memory p, uint256 out) =
                IDexFacet(address(this)).bestQuoteExactIn(S.usdc, S.usdt, amount > QUOTE_CAP ? QUOTE_CAP : amount, false);
            p; // silence
            return amount > QUOTE_CAP && out > 0 ? (out * amount) / QUOTE_CAP : out;
        }
        return 0;
    }

    // ───────────────────────── учёт LP и частичное изъятие ликвидности
    function _getLPAmounts()
        internal view
        returns (uint256 amt0, uint256 amt1, uint128 L, int24 tL, int24 tU, uint160 sP)
    {
        LibUniswapStorage.UniswapStorage storage S = LibUniswapStorage.uni();
        if (S.tokenId == 0) return (0,0,0,0,0,0);
        (uint160 sqrtP,, , , , ,) = _pool().slot0();
        (,,,,, tL, tU, L, , , ,) = _npm().positions(S.tokenId);
        if (L == 0) return (0,0,L,tL,tU,sqrtP);
        uint160 sL = TickMath.getSqrtRatioAtTick(tL);
        uint160 sU = TickMath.getSqrtRatioAtTick(tU);
        (amt0, amt1) = LiquidityAmounts.getAmountsForLiquidity(sqrtP, sL, sU, L);
        return (amt0, amt1, L, tL, tU, sqrtP);
    }

    // аккуратно подтянуть стартовый токен из LP, если нужно профинансировать amountIn
    function _withdrawForToken(address wantToken, uint256 needed) internal returns (uint256 got) {
        LibUniswapStorage.UniswapStorage storage S = LibUniswapStorage.uni();
        if (S.tokenId == 0 || needed == 0) return 0;

        // экстремальный тик — LP не трогаем
        (,int24 curTick,, , , ,) = _pool().slot0();
        if (curTick > EXTREME_TICK || curTick < -EXTREME_TICK) return 0;

        address t0 = _pool().token0();
        address t1 = _pool().token1();
        if (wantToken != t0 && wantToken != t1) return 0;

        (,, uint128 Ltot, int24 tL, int24 tU, uint160 sP) = _getLPAmounts();
        if (Ltot == 0) return 0;

        uint160 sL = TickMath.getSqrtRatioAtTick(tL);
        uint160 sU = TickMath.getSqrtRatioAtTick(tU);
        (uint256 per0, uint256 per1) = LiquidityAmounts.getAmountsForLiquidity(sP, sL, sU, 1e18);
        uint256 perTarget = (wantToken == t0) ? per0 : per1;
        if (perTarget == 0) return 0; // в этом режиме нужный сайд линейно не извлечь

        uint256 Lneed = (needed * 1e18 + perTarget - 1) / perTarget; // ceil
        uint256 Lcap  = (uint256(Ltot) * MAX_WITHDRAW_BPS) / 10_000;
        if (Lneed > Lcap) Lneed = Lcap;
        if (Lneed == 0) return 0;

        uint128 liq = Lneed > type(uint128).max ? type(uint128).max : uint128(Lneed);

        try _npm().decreaseLiquidity(
            INonfungiblePositionManager.DecreaseLiquidityParams({
                tokenId: S.tokenId,
                liquidity: liq,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + 300
            })
        ) {
            _npm().collect(
                INonfungiblePositionManager.CollectParams({
                    tokenId: S.tokenId,
                    recipient: address(this),
                    amount0Max: type(uint128).max,
                    amount1Max: type(uint128).max
                })
            );
        } catch {
            return 0; // безопасно отвалимся
        }

        got = IERC20(wantToken).balanceOf(address(this));
    }

    // ───────────────────────── план арбитража
    struct ArbPlan {
        address startToken;
        uint256 amountIn;
        bytes   pathAB;
        bytes   pathBA;
        uint256 estMid;
        uint256 estBack;
        uint256 profitUSDT;
    }

    function _grid() internal pure returns (uint16[7] memory g) {
        g = [uint16(100), uint16(1000), 2500, 5000, 7000, 8500, 10000]; // bps от доступного сайда
    }



    // ───────────────────────── исполнение
    event ArbExecuted(address startToken, uint256 amountIn, uint256 amountBack, uint256 profitUSDT);

    function _bestPlanAcrossTokens() internal returns (ArbPlan memory best) {
        LibUniswapStorage.UniswapStorage storage S = LibUniswapStorage.uni();
        address[3] memory cand = [S.usdt, S.usdc, S.alpha];

        address t0 = IUniswapV3Pool(S.pool).token0();
        address t1 = IUniswapV3Pool(S.pool).token1();
        (uint256 lp0, uint256 lp1,, , ,) = _getLPAmounts();
        (,int24 curTick,, , , ,) = IUniswapV3Pool(S.pool).slot0();
        bool banLP = (curTick > EXTREME_TICK || curTick < -EXTREME_TICK);

        for (uint ci=0; ci<cand.length; ci++) {
            address st = cand[ci];
            if (st == address(0)) continue;

            uint256 idle  = _bal(st);
            uint256 extra = 0;
            if (!banLP) {
                if (st == t0) extra = (lp0 * MAX_WITHDRAW_BPS) / 10_000;
                else if (st == t1) extra = (lp1 * MAX_WITHDRAW_BPS) / 10_000;
            }
            uint256 avail = idle + extra;
            if (avail < MIN_IN) continue;

            uint16[7] memory grid = _grid();
            for (uint g=0; g<grid.length; g++) {
                uint256 amtIn = (avail * grid[g]) / 10_000;
                if (amtIn < MIN_IN) continue;

                (bytes memory pathCycle, uint256 outCycle) = IDexFacet(address(this)).bestQuoteExactIn(st, st, amtIn, false);
                if (pathCycle.length == 0 || outCycle <= amtIn) continue;

                uint256 profitUSDT = _toUSDT(st, outCycle - amtIn);
                if (profitUSDT > best.profitUSDT) {
                    best.startToken = st;
                    best.amountIn   = amtIn;
                    best.pathAB     = pathCycle; // используем одно поле для полного цикла
                    best.pathBA     = "";        // пусто — не нужно
                    best.estMid     = 0;
                    best.estBack    = outCycle;
                    best.profitUSDT = profitUSDT;
                }
            }
        }
    }

    // --- исполнение: один exactInput по полному циклу ---
    function arbitrage() external returns (bool) {
        uint256 slippageBps = 200; // например, 2%
        ArbPlan memory plan = _bestPlanAcrossTokens();
        if (plan.amountIn < MIN_IN || plan.profitUSDT < MIN_PROFIT_USDT) return false;

        // профинансируем старт
        uint256 have = _bal(plan.startToken);
        if (have + DUST < plan.amountIn) {
            _withdrawForToken(plan.startToken, plan.amountIn - have);
            if (_bal(plan.startToken) < plan.amountIn) return false;
        }

        // safety: path должен начинаться и заканчиваться startToken
        if (plan.pathAB.length < 20 || _firstToken(plan.pathAB) != plan.startToken) return false;

        // minBack — по квоте и слиппеджу, этого достаточно
        uint256 minBack = (plan.estBack * (10_000 - slippageBps)) / 10_000;

        _approve(plan.startToken, address(_router()), plan.amountIn);
        uint256 backOut;
        try _router().exactInput(
            ISwapRouter.ExactInputParams({
                path: plan.pathAB,              // полный цикл start→mid→start
                recipient: address(this),
                amountIn: plan.amountIn,
                amountOutMinimum: minBack
            })
        ) returns (uint256 out) {
            backOut = out;
        } catch {
            return false;
        }

        if (backOut <= plan.amountIn) return false; // на всякий случай
        uint256 profitUSDT = _toUSDT(plan.startToken, backOut - plan.amountIn);
        if (profitUSDT < MIN_PROFIT_USDT) return false;

        emit ArbExecuted(plan.startToken, plan.amountIn, backOut, profitUSDT);
        return true;
    }
}
