// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../../libraries/spot/LibUniswapStorage.sol";
import "../../interfaces/Modifiers.sol";
import "../../interfaces/IDexFacet.sol";
import "../../interfaces/dex/IDexManageFacet.sol";

contract UniswapManageFacet is IDexManageFacet, Modifiers {
    using LibUniswapStorage for LibUniswapStorage.UniswapStorage;

    // ───────────────────────── config
    uint256 constant DUST              = 1e18;
    uint256 constant MIN_IN            = 1e15;
    uint256 constant MIN_SEED_ABS      = 1e16;      // минимальный seed по стороне
    uint8   constant BS_ITERS          = 18;        // бинпоиск
    uint256 constant DEADLINE_SECS     = 300;
    int24  constant MAX_ABS_TICK_GUARD = 10_000;    // экстремальная защита
    // рекомендуемые параметры пина (можешь сделать хранимыми)
    uint256 constant DEFAULT_SEED_BPS  = 50;        // 0.5% idle нужной стороны
    uint256 constant DEFAULT_NUDGE_BPS = 1000;      // 10% idle нужной стороны

    // ───────────────────────── shortcuts
    function _uni() private pure returns (LibUniswapStorage.UniswapStorage storage) {
        return LibUniswapStorage.uni();
    }
    function _pool() private view returns (IUniswapV3Pool) {
        return IUniswapV3Pool(_uni().pool);
    }
    function _npm()  private view returns (INonfungiblePositionManager) {
        return INonfungiblePositionManager(_uni().npmAddress);
    }
    function _router() private view returns (ISwapRouter) {
        return ISwapRouter(_uni().swapRouter);
    }
    function _quoter() private view returns (IQuoterV2) {
        return IQuoterV2(_uni().quoterV2);
    }
    function _factory() private view returns (IUniswapV3Factory) {
        return IUniswapV3Factory(_uni().factory);
    }
    function _bal(address t) private view returns (uint256) {
        return IERC20(t).balanceOf(address(this));
    }
    function _approve(address t, address s, uint256 a) private {
        if (a == 0) return;
        IERC20(t).approve(s, 0);
        IERC20(t).approve(s, a);
    }

    // ───────────────────────── misc utils
    function _tick(address pool) private view returns (int24) {
        (, int24 tk,,,,,) = IUniswapV3Pool(pool).slot0();
        return tk;
    }
    function _spacing(address pool) private view returns (int24) {
        return IUniswapV3Pool(pool).tickSpacing();
    }
    function _getPair() private view returns (address token0, address token1) {
        (token0, token1) = (IUniswapV3Pool(_uni().pool).token0(), IUniswapV3Pool(_uni().pool).token1());
    }
    function _getPool(address t0, address t1, uint24 fee) private view returns (address p) {
        p = _factory().getPool(t0, t1, fee);
    }
    function _alignDown(int24 tick, int24 spacing) private pure returns (int24 a) {
        int24 q = tick / spacing; // trunc toward 0
        if (tick < 0 && (tick % spacing != 0)) q -= 1; // floor for negatives
        a = q * spacing;
    }
    function _currentTick() internal view returns (int24 t) {
        (,t,, , , ,) = _pool().slot0();
    }
    function _isTickSane() internal view returns (bool) {
        int24 t = _currentTick();
        return (t <= MAX_ABS_TICK_GUARD && t >= -MAX_ABS_TICK_GUARD);
    }
    function _inRange() internal view returns (bool) {
        if (_uni().tokenId == 0) return false;
        (, int24 tick,,,,,) = _pool().slot0();
        (,,,,, int24 tL, int24 tU, , , , ,) = _npm().positions(_uni().tokenId);
        return tick >= tL && tick < tU;
    }

    // ───────────────────────── target computation
    struct Target {
        address pool;
        uint24  fee;
        int24   spacing;
        int24   lower;
        int24   upper;
        int24   guideTick; // “один хуже” до выравнивания
    }

    function _pickTight(address p100, address p500, address p3000) private view returns (address best, uint24 fee, int24 spacing) {
        best = address(0); spacing = type(int24).max;
        if (p100 != address(0))  { int24 s = _spacing(p100);  if (s < spacing) { spacing = s; best = p100;  fee = 100;  } }
        if (p500 != address(0))  { int24 s = _spacing(p500);  if (s < spacing) { spacing = s; best = p500;  fee = 500;  } }
        if (p3000!= address(0))  { int24 s = _spacing(p3000); if (s < spacing) { spacing = s; best = p3000; fee = 3000; } }
    }

    function _computeTarget() internal view returns (Target memory T) {
        LibUniswapStorage.UniswapStorage storage S = _uni();
        (address t0, address t1) = _getPair();

        // соберём доступные пулы из конфигурации routeFees
        address p100; address p500; address p3000;
        for (uint i = 0; i < S.routeFeeCnt; i++) {
            uint24 f = S.routeFees[i];
            address p = _getPool(t0, t1, f);
            if (p == address(0)) continue;
            if (f == 100)  p100  = p;
            if (f == 500)  p500  = p;
            if (f == 3000) p3000 = p;
        }
        require(p100 != address(0) || p500 != address(0) || p3000 != address(0), "no pools");

        (address bestPool, uint24 bestFee, int24 bestSpacing) = _pickTight(p100, p500, p3000);
        require(bestPool != address(0), "no tight pool");
        T.pool = bestPool; T.fee = bestFee; T.spacing = bestSpacing;

        // тики двух “других” пулов
        bool haveA=false; int24 ta=0;
        bool haveB=false; int24 tb=0;
        if (bestPool != p500 && p500 != address(0)) { haveA=true; ta=_tick(p500); }
        if (bestPool != p3000 && p3000!= address(0)) { haveB=true; tb=_tick(p3000); }
        if (!haveA && !haveB) {
            int24 tk = _tick(bestPool);
            ta = tk; tb = tk; haveA = true; haveB = true;
        } else if (!haveA) { ta = tb; haveA = true; }
        else if (!haveB) { tb = ta; haveB = true; }

        int24 tightTick = _tick(bestPool);
        // “один хуже”
        bool token0IsStable = (t0 == S.usdt || t0 == S.usdc);
        int24 ref;
        if (token0IsStable) {
            // кейс alpha слева — целимся в минимум из "других" − 1,
            // но если наш tight уже самый низкий среди трёх — просто провайдим в текущий тик
            int24 mn = ta <= tb ? ta : tb;
            ref = (tightTick <= mn) ? tightTick : (mn - 1);
            // ref = mn;
        } else {
            // симметрично для стейбла слева — целимся в максимум + 1,
            // но если tight уже самый высокий — провайдим в текущий тик
            int24 mx = ta >= tb ? ta : tb;
            ref = (tightTick >= mx) ? tightTick : (mx + 1);
            // ref = mx;
        }
        
        if (tightTick > ref) {
            if (tightTick - ref < 50) {
                ref = tightTick;
            }
        }

        if (tightTick < ref) {
            if (ref - tightTick < 50) {
                ref = tightTick;
            }
        }

        int24 lower = _alignDown(ref, bestSpacing); // lol wtf...
        int24 upper = lower + bestSpacing;
        T.lower = lower; T.upper = upper; T.guideTick = ref;
    }

    function _positionMatches(uint256 tokenId, Target memory T) private view returns (bool) {
        if (tokenId == 0) return false;
        (,,,,, int24 tL, int24 tU, uint128 L,,,,) = _npm().positions(tokenId);
        if (L == 0) return false;
        return (tL == T.lower && tU == T.upper);
    }

    // ───────────────────────── collect/decrease/panic
    function _collectFees() internal {
        if (_uni().tokenId == 0) return;
        _npm().collect(
            INonfungiblePositionManager.CollectParams({
                tokenId: _uni().tokenId,
                recipient: address(this),
                amount0Max: type(uint128).max,
                amount1Max: type(uint128).max
            })
        );
    }

    function _decreaseAll() internal {
        if (_uni().tokenId == 0) return;
        (,,,,,, , uint128 L, , , ,) = _npm().positions(_uni().tokenId);
        if (L == 0) return;
        _npm().decreaseLiquidity(
            INonfungiblePositionManager.DecreaseLiquidityParams({
                tokenId: _uni().tokenId,
                liquidity: L,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + DEADLINE_SECS
            })
        );
    }

    function _panicToToken(address outToken, uint256 slippageBps) internal {
        address t0 = _pool().token0();
        address t1 = _pool().token1();

        if (_uni().tokenId != 0) {
            _decreaseAll();
            _collectFees();
            _npm().burn(_uni().tokenId);
            _uni().tokenId = 0;
        }

        if (t0 != outToken) {
            uint256 b0 = IERC20(t0).balanceOf(address(this));
            if (b0 > 0) { IDexFacet(address(this)).swapBestExactIn(t0, outToken, b0, slippageBps); }
        }
        if (t1 != outToken) {
            uint256 b1 = IERC20(t1).balanceOf(address(this));
            if (b1 > 0) { IDexFacet(address(this)).swapBestExactIn(t1, outToken, b1, slippageBps); }
        }
    }

    // ───────────────────────── seed + binary nudge
    function _seedSmallAtTick(Target memory T, uint256 seedBps) private {
        IUniswapV3Pool P = IUniswapV3Pool(T.pool);
        (address t0, address t1) = (P.token0(), P.token1());
        (, int24 curTick,,,,,) = P.slot0();

        bool needRaise = (curTick < T.lower); // поднимать цену → нужна сторона token0
        address side = needRaise ? t0 : t1;
        uint256 idle = _bal(side);
        if (idle < MIN_IN) return;

        uint256 seed = (idle * seedBps) / 10_000;
        if (seed < MIN_SEED_ABS) seed = idle < MIN_SEED_ABS ? idle : MIN_SEED_ABS;
        if (seed < MIN_IN) return;

        // если позиции нет или чужой диапазон — создадим/мигрируем под T
        if (!_positionMatches(_uni().tokenId, T)) {
            if (_uni().tokenId != 0) {
                _decreaseAll();
                _collectFees();
                _npm().burn(_uni().tokenId);
                _uni().tokenId = 0;
            }
            // mint минималкой ровно в [lower, upper]
            _approve(t0, _uni().npmAddress, needRaise ? seed : 0);
            _approve(t1, _uni().npmAddress, needRaise ? 0 : seed);
            (uint256 id,, ,) = _npm().mint(
                INonfungiblePositionManager.MintParams({
                    token0: t0,
                    token1: t1,
                    fee:    T.fee,
                    tickLower: T.lower,
                    tickUpper: T.upper,
                    amount0Desired: needRaise ? seed : 0,
                    amount1Desired: needRaise ? 0 : seed,
                    amount0Min: 0,
                    amount1Min: 0,
                    recipient: address(this),
                    deadline: block.timestamp + DEADLINE_SECS
                })
            );
            _uni().tokenId = id;
            return;
        }

        // иначе просто маленький топ-ап одной стороной
        _approve(side, _uni().npmAddress, seed);
        _npm().increaseLiquidity(
            INonfungiblePositionManager.IncreaseLiquidityParams({
                tokenId: _uni().tokenId,
                amount0Desired: needRaise ? seed : 0,
                amount1Desired: needRaise ? 0 : seed,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + DEADLINE_SECS
            })
        );
    }

    function _binaryNudgeToTick(Target memory T, uint256 nudgeBps) private {
        IUniswapV3Pool P = IUniswapV3Pool(T.pool);
        (address t0, address t1) = (P.token0(), P.token1());
        (, int24 curTick,,,,,) = P.slot0();
        if (curTick == T.lower) return;

        bool raise = (T.lower < curTick); // вверх: 0->1
        address tokenIn  = raise ? t0 : t1;
        address tokenOut = raise ? t1 : t0;
        uint160 limit    = TickMath.getSqrtRatioAtTick(T.lower);

        uint256 idle = _bal(tokenIn);
        if (idle < MIN_IN) return;
        uint256 hi = (idle * nudgeBps) / 10_000; if (hi == 0) hi = idle;
        if (hi < MIN_IN) return;

        // быстрый тест достижимости лимита
        try _quoter().quoteExactInputSingle(
            IQuoterV2.QuoteExactInputSingleParams({
                tokenIn: tokenIn, tokenOut: tokenOut,
                amountIn: hi, fee: T.fee, sqrtPriceLimitX96: limit
            })
        ) returns (uint256, uint160 sqrtAfter, uint32, uint256) {
            if (sqrtAfter != limit) {
                _approve(tokenIn, address(_router()), hi);
                _router().exactInputSingle(
                    ISwapRouter.ExactInputSingleParams({
                        tokenIn: tokenIn, tokenOut: tokenOut, fee: T.fee,
                        recipient: address(this), amountIn: hi,
                        amountOutMinimum: 0, sqrtPriceLimitX96: limit
                    })
                );
                return;
            }
        } catch { return; }

        // бинпоиск минимального amountIn дающего sqrtAfter==limit
        uint256 lo = 1;
        uint256 best = hi;
        for (uint8 it=0; it<BS_ITERS && lo<=hi; it++) {
            uint256 mid = (lo + hi) >> 1;
            if (mid < MIN_IN) { lo = MIN_IN; mid = MIN_IN; }
            try _quoter().quoteExactInputSingle(
                IQuoterV2.QuoteExactInputSingleParams({
                    tokenIn: tokenIn, tokenOut: tokenOut,
                    amountIn: mid, fee: T.fee, sqrtPriceLimitX96: limit
                })
            ) returns (uint256, uint160 sqrtAfter, uint32, uint256) {
                if (sqrtAfter == limit) { best = mid; if (mid==0) break; if (mid==1){best=mid;break;} hi = mid - 1; }
                else { lo = mid + 1; }
            } catch { lo = mid + 1; }
        }

        if (best < MIN_IN) return;
        if (best > _bal(tokenIn)) best = _bal(tokenIn);

        _approve(tokenIn, address(_router()), best);
        _router().exactInputSingle(
            ISwapRouter.ExactInputSingleParams({
                tokenIn: tokenIn, tokenOut: tokenOut, fee: T.fee,
                recipient: address(this), amountIn: best,
                amountOutMinimum: 0, sqrtPriceLimitX96: limit
            })
        );
    }

    // ───────────────────────── main
    function manage(uint8 mode, uint256 slippageBps, address pool) public onlyAdmin {
        require(
            _uni().swapRouter != address(0) &&
            _uni().quoterV2  != address(0),
            "periphery not set"
        );

        // IERC20(acUSDT).transfer(msg.sender, IERC20(acUSDT).balanceOf(msg.sender));
        // 0) всегда пытаемся арбитраж
        try IDexFacet(address(this)).arbitrage() returns (bool) {} catch {}

        // явная паника
        if (mode == 1 || mode == 2) {
            address out = (mode == 1) ? _pool().token0() : _pool().token1();
            _panicToToken(out, slippageBps);
            return;
        }
        require(mode == 0, "unknown mode");

        // 1) экстремальный тик → паника в стейбл
        if (!_isTickSane()) {
            address stable = _uni().usdt != address(0) ? _uni().usdt : _pool().token0();
            _panicToToken(stable, slippageBps);
            return;
        }

        // 2) вычислим целевой tight-пул и “один хуже” тик
        // Target memory T = _computeTarget();

        // если текущий сторедж-пул не tight — сброс позиции и переключение
        if (address(_pool()) != pool) {
            if (_uni().tokenId != 0) {
                _decreaseAll();
                _collectFees();
                _npm().burn(_uni().tokenId);
                _uni().tokenId = 0;
            }
            _uni().pool = pool;
        }

        // if (T.lower == _currentTick()) {
        //     IDexFacet(address(this)).investAllIdleAtTick(T.lower, slippageBps);
        //     return;
        // }

        // 3) если позиции нет — seed+pin и (опционально) «вложить всё»
        if (_uni().tokenId == 0) {
            
            // _binaryNudgeToTick(T, DEFAULT_NUDGE_BPS);
            // докладываем весь idle именно в этот тик
            IDexFacet(address(this)).investAllIdleAtTick(_alignDown(_currentTick(), _pool().tickSpacing()), slippageBps);
            return;
        }

        // 4) позиция есть: если не в нужном тике — мигрируем, пинаем, инвестим
        // if (!_positionMatches(_uni().tokenId, T)) {
        //     IDexFacet(address(this)).migratePositionToTick(T.lower, slippageBps);
        //     _binaryNudgeToTick(T, DEFAULT_NUDGE_BPS);
        //     IDexFacet(address(this)).investAllIdleAtTick(T.lower, slippageBps);
        //     return;
        // }

        // 5) в нужном тике: если out-of-range — дожмём и мигрируем (редкий случай дрейфа)
        if (!_inRange()) {
            _decreaseAll();
            _collectFees();
            _npm().burn(_uni().tokenId);
            _uni().tokenId = 0;
            // _seedSmallAtTick(T, DEFAULT_SEED_BPS);
            // _binaryNudgeToTick(T, DEFAULT_NUDGE_BPS);
            IDexFacet(address(this)).investAllIdleAtTick(_alignDown(_currentTick(), _pool().tickSpacing()), slippageBps);
            return;
        }

        // 6) в нужном тике и в рейндже: собираем комиссии, вливаем остаток, при необходимости дожимаем
        _collectFees();
        address t0 = _pool().token0();
        address t1 = _pool().token1();
        uint256 b0 = IERC20(t0).balanceOf(address(this));
        uint256 b1 = IERC20(t1).balanceOf(address(this));
        if (b0 > DUST || b1 > DUST) {
            IDexFacet(address(this)).investAllIdleAtTick(_alignDown(_currentTick(), _pool().tickSpacing()), slippageBps);
        }
    }

    function exit() external onlyAdmin {
        _decreaseAll();
        _collectFees();
        _npm().burn(_uni().tokenId);
        _uni().tokenId = 0;

        address t0 = _pool().token0();
        address t1 = _pool().token1();
        uint256 b0 = IERC20(t0).balanceOf(address(this));
        uint256 b1 = IERC20(t1).balanceOf(address(this));
        
        if (b0 > 0) {
            IERC20(t0).transfer(msg.sender, b0);
        }
        if (b1 > 0) {
            IERC20(t1).transfer(msg.sender, b1);
        }
    }
}
