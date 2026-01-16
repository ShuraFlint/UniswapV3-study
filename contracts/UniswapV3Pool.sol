// SPDX-License-Identifier: BUSL-1.1
pragma solidity =0.7.6;

import './interfaces/IUniswapV3Pool.sol';

import './NoDelegateCall.sol';

import './libraries/LowGasSafeMath.sol';
import './libraries/SafeCast.sol';
import './libraries/Tick.sol';
import './libraries/TickBitmap.sol';
import './libraries/Position.sol';
import './libraries/Oracle.sol';

import './libraries/FullMath.sol';
import './libraries/FixedPoint128.sol';
import './libraries/TransferHelper.sol';
import './libraries/TickMath.sol';
import './libraries/LiquidityMath.sol';
import './libraries/SqrtPriceMath.sol';
import './libraries/SwapMath.sol';

import './interfaces/IUniswapV3PoolDeployer.sol';
import './interfaces/IUniswapV3Factory.sol';
import './interfaces/IERC20Minimal.sol';
import './interfaces/callback/IUniswapV3MintCallback.sol';
import './interfaces/callback/IUniswapV3SwapCallback.sol';
import './interfaces/callback/IUniswapV3FlashCallback.sol';

contract UniswapV3Pool is IUniswapV3Pool, NoDelegateCall {
    using LowGasSafeMath for uint256;
    using LowGasSafeMath for int256;
    using SafeCast for uint256;
    using SafeCast for int256;
    using Tick for mapping(int24 => Tick.Info);
    using TickBitmap for mapping(int16 => uint256);
    using Position for mapping(bytes32 => Position.Info);
    using Position for Position.Info;
    using Oracle for Oracle.Observation[65535];

    /// @inheritdoc IUniswapV3PoolImmutables
    address public immutable override factory;
    /// @inheritdoc IUniswapV3PoolImmutables
    address public immutable override token0;
    /// @inheritdoc IUniswapV3PoolImmutables
    address public immutable override token1;
    /// @inheritdoc IUniswapV3PoolImmutables
    uint24 public immutable override fee;

    /// @inheritdoc IUniswapV3PoolImmutables
    int24 public immutable override tickSpacing;

    /// @inheritdoc IUniswapV3PoolImmutables
    //表示 每个 tick 最大可以承载的流动性，Pool 会用它限制在单个 tick 上可以添加的流动性量，作用是防止溢出（overflow）和保证安全
    uint128 public immutable override maxLiquidityPerTick;

    struct Slot0 {
        // the current price
        // 当前价格的平方根，用固定点数表示
        //sqrt(price) = (sqrtPriceX96 / 2 ** 96)
        //sqrt(price) 的位数就是 160 - 96 = 64
        //price 的位数是 64 * 2 = 128
        // maxPrive = 2 ** 128
        // minPrice = 2 ** -128

        //maxPrice = 2 ** 128 = 1.0001 ** tick      =>  maxTick = 887272
        //minPrice = 2 ** -128 = 1.0001 ** tick     =>  minTick = -887272
        uint160 sqrtPriceX96;
        // the current tick
        //当前价格对应的 tick index
        //tick 是价格的离散化单位，每个 tick 对应一个固定的价格点
        //便于在 Pool 内高效更新和管理流动性
        //price = 1.0001 ** tick
        int24 tick;
        // the most-recently updated index of the observations array
        //最新一次写入的观察值（observation）数组的索引
        // 观察值用于 TWAP（时间加权平均价格）计算
        // 每次 swap 或 liquidity 变化可能更新 observation
        uint16 observationIndex;
        // the current maximum number of observations that are being stored
        //当前最大的观察值数量
        // 超过这个数量会导致旧的观察值被覆盖
        uint16 observationCardinality;
        // the next maximum number of observations to store, triggered in observations.write
        //下一次写入的观察值数量，由 observations.grow 触发
        uint16 observationCardinalityNext;
        // the current protocol fee as a percentage of the swap fee taken on withdrawal
        // represented as an integer denominator (1/x)%
        uint8 feeProtocol;
        // whether the pool is locked
        bool unlocked;
    }
    /// @inheritdoc IUniswapV3PoolState
    Slot0 public override slot0;

    /// @inheritdoc IUniswapV3PoolState
    //表示：从池子创建到现在，每 1 单位流动性累计“赚到”的手续费
    /*
    ⚠️ 不是总手续费
    ⚠️ 不是某个 LP 的手续费
    ⚠️ 而是“单位流动性”的全局累计值

    四、什么时候会更新它？🔁（重点）
    📍 只有在 swap 发生时

    在 UniswapV3Pool.swap() 中：

    如果 token0 被收取手续费：
        feeGrowthGlobal0X128 += fee / liquidity
    如果 token1 被收取手续费：
        feeGrowthGlobal1X128 += fee / liquidity
     */
    uint256 public override feeGrowthGlobal0X128;
    /// @inheritdoc IUniswapV3PoolState
    uint256 public override feeGrowthGlobal1X128;

    // accumulated protocol fees in token0/token1 units
    struct ProtocolFees {
        uint128 token0;
        uint128 token1;
    }
    /// @inheritdoc IUniswapV3PoolState
    /*
    从池子创建以来，累计属于 Uniswap 协议本身的手续费数量
    token0：协议应得的 token0 数量
    token1：协议应得的 token1 数量
     */
    ProtocolFees public override protocolFees;

    /// @inheritdoc IUniswapV3PoolState
    uint128 public override liquidity;

    /// @inheritdoc IUniswapV3PoolState
    mapping(int24 => Tick.Info) public override ticks;
    /// @inheritdoc IUniswapV3PoolState
    mapping(int16 => uint256) public override tickBitmap;
    /// @inheritdoc IUniswapV3PoolState
    //用一个 bytes32 作为 key，映射到一个用户的 Position（头寸）信息
    // 每一个 key = 一个唯一的头寸
    // 同一个人 在同一个价格区间 多次 mint👉 都会累加到同一个 Position
    //一个头寸 = (owner, tickLower, tickUpper)
    mapping(bytes32 => Position.Info) public override positions;
    /// @inheritdoc IUniswapV3PoolState
    Oracle.Observation[65535] public override observations;

    /// @dev Mutually exclusive reentrancy protection into the pool to/from a method. This method also prevents entrance
    /// to a function before the pool is initialized. The reentrancy guard is required throughout the contract because
    /// we use balance checks to determine the payment status of interactions such as mint, swap and flash.
    modifier lock() {
        require(slot0.unlocked, 'LOK');
        slot0.unlocked = false;
        _;
        slot0.unlocked = true;
    }

    /// @dev Prevents calling a function from anyone except the address returned by IUniswapV3Factory#owner()
    modifier onlyFactoryOwner() {
        require(msg.sender == IUniswapV3Factory(factory).owner());
        _;
    }

    constructor() {
        int24 _tickSpacing;
        (factory, token0, token1, fee, _tickSpacing) = IUniswapV3PoolDeployer(msg.sender).parameters();
        tickSpacing = _tickSpacing;

        //根据 tickSpacing，计算出“每个 tick 允许的最大流动性上限”。
        maxLiquidityPerTick = Tick.tickSpacingToMaxLiquidityPerTick(_tickSpacing);
    }

    function msgSender() public returns (address) {
        return msg.sender;
    }

    /// @dev Common checks for valid tick inputs.
    function checkTicks(int24 tickLower, int24 tickUpper) private pure {
        require(tickLower < tickUpper, 'TLU');
        require(tickLower >= TickMath.MIN_TICK, 'TLM');
        require(tickUpper <= TickMath.MAX_TICK, 'TUM');
    }

    /// @dev Returns the block timestamp truncated to 32 bits, i.e. mod 2**32. This method is overridden in tests.
    function _blockTimestamp() internal view virtual returns (uint32) {
        return uint32(block.timestamp); // truncation is desired
    }

    /// @dev Get the pool's balance of token0
    /// @dev This function is gas optimized to avoid a redundant extcodesize check in addition to the returndatasize
    /// check
    //token0中本pool地址的数量
    function balance0() private view returns (uint256) {
        (bool success, bytes memory data) = token0.staticcall(
            abi.encodeWithSelector(IERC20Minimal.balanceOf.selector, address(this))
        );
        require(success && data.length >= 32);
        return abi.decode(data, (uint256));
    }

    /// @dev Get the pool's balance of token1
    /// @dev This function is gas optimized to avoid a redundant extcodesize check in addition to the returndatasize
    /// check
    function balance1() private view returns (uint256) {
        (bool success, bytes memory data) = token1.staticcall(
            abi.encodeWithSelector(IERC20Minimal.balanceOf.selector, address(this))
        );
        require(success && data.length >= 32);
        return abi.decode(data, (uint256));
    }

    /// @inheritdoc IUniswapV3PoolDerivedState
    function snapshotCumulativesInside(
        int24 tickLower,
        int24 tickUpper
    )
        external
        view
        override
        noDelegateCall
        /**
        tickCumulativeInside
        tick × 时间 的累计值, 用来算 TWAP（时间加权平均价格）
        某一段时间内的价格平均值    TWAP_tick = (tickCumulative(t2) - tickCumulative(t1)) / (t2 - t1)

        secondsPerLiquidityInsideX128
        // 价格在区间内：累积时间 ✅
        时间流逝5秒 → secondsPerLiquidityInsideX128 += (5 * 2^128) / 流动性

        // 价格超出区间：不累积时间 ❌  
        时间流逝7秒 → secondsPerLiquidityInsideX128 不变

        单位流动性在该区间内累计停留的时间
        用来算 手续费分配
        手续费 ∝ secondsPerLiquidityInside × 我的流动性

        secondsInside
        当前时间之前
        价格在 [tickLower, tickUpper) 区间内的总秒数
         */
        returns (int56 tickCumulativeInside, uint160 secondsPerLiquidityInsideX128, uint32 secondsInside)
    {
        checkTicks(tickLower, tickUpper);

        int56 tickCumulativeLower;
        int56 tickCumulativeUpper;
        uint160 secondsPerLiquidityOutsideLowerX128;
        uint160 secondsPerLiquidityOutsideUpperX128;
        uint32 secondsOutsideLower;
        uint32 secondsOutsideUpper;

        /**
        // tick初始化时的完整逻辑
if (liquidityGrossBefore == 0) {  // 新tick
    if (tick <= tickCurrent) {
        // tick在价格左侧：记录全局累积作为参考点
        info.tickCumulativeOutside = tickCumulative;
        info.secondsPerLiquidityOutsideX128 = secondsPerLiquidityCumulativeX128;
        info.secondsOutside = time;
    } else {
        // tick在价格右侧：保持默认值0
        // tickCumulativeOutside = 0
        // secondsPerLiquidityOutsideX128 = 0  
        // secondsOutside = 0
    }
    info.initialized = true;
}
         */

        //用于获取指定价格区间 [tickLower, tickUpper] 的累积统计数据。
        {
            //// 获取下边界tick的信息
            Tick.Info storage lower = ticks[tickLower];
            Tick.Info storage upper = ticks[tickUpper];

            // 从下边界tick读取外部累积值
            bool initializedLower;
            //tickCumulativeLower = to,i = fo,i * time
            //info.tickCumulativeOutside = tickCumulative; tick<=tickCurrent
            //info.tickCumulativeOutside = 0; tick > tickCurrent

            //info.tickCumulativeOutside = tickCumulative - info.tickCumulativeOutside; tick被穿越时
            (tickCumulativeLower, secondsPerLiquidityOutsideLowerX128, secondsOutsideLower, initializedLower) = (
                //tickCumulativeOutside = ∑(tick × Δtime) 在tick外部的变化
                //"外部" = tick的另一侧（相对于当前价格位置）
                //当前价格在tick左侧 → 外部 = tick右侧
                // 当前价格在tick右侧 → 外部 = tick左侧
                lower.tickCumulativeOutside,
                /**
                概念	                    累积对象	        单位	        用途
                feeGrowthInside	            手续费 ÷ 流动性	    手续费/流动性	实际手续费计算
                secondsPerLiquidityInside	时间 ÷ 流动性	    秒/流动性	    时间权重统计
                 */
                lower.secondsPerLiquidityOutsideX128,
                lower.secondsOutside,
                lower.initialized
            );
            // 确保下边界tick已初始化
            require(initializedLower);

            // 从上边界tick读取外部累积值
            bool initializedUpper;
            (tickCumulativeUpper, secondsPerLiquidityOutsideUpperX128, secondsOutsideUpper, initializedUpper) = (
                upper.tickCumulativeOutside,
                upper.secondsPerLiquidityOutsideX128,
                upper.secondsOutside,
                upper.initialized
            );
            // 确保上边界tick已初始化
            require(initializedUpper);
        }

        Slot0 memory _slot0 = slot0;

        /**
        三个返回值的作用：
        tickCumulativeInside - tick累积值（用于TWAP计算）
        secondsPerLiquidityInsideX128 - 单位流动性秒数累积
        secondsInside - 价格在区间内的时间
        */
        if (_slot0.tick < tickLower) {
            return (
                tickCumulativeLower - tickCumulativeUpper,
                secondsPerLiquidityOutsideLowerX128 - secondsPerLiquidityOutsideUpperX128,
                secondsOutsideLower - secondsOutsideUpper
            );
        } else if (_slot0.tick < tickUpper) {
            uint32 time = _blockTimestamp();
            (int56 tickCumulative, uint160 secondsPerLiquidityCumulativeX128) = observations.observeSingle(
                //self参数传入的是observations
                time,
                0,
                _slot0.tick,
                _slot0.observationIndex,
                liquidity,
                _slot0.observationCardinality
            );
            return (
                tickCumulative - tickCumulativeLower - tickCumulativeUpper,
                secondsPerLiquidityCumulativeX128 -
                    secondsPerLiquidityOutsideLowerX128 -
                    secondsPerLiquidityOutsideUpperX128,
                time - secondsOutsideLower - secondsOutsideUpper
            );
        } else {
            return (
                tickCumulativeUpper - tickCumulativeLower,
                secondsPerLiquidityOutsideUpperX128 - secondsPerLiquidityOutsideLowerX128,
                secondsOutsideUpper - secondsOutsideLower
            );
        }
    }

    /// @inheritdoc IUniswapV3PoolDerivedState
    function observe(
        uint32[] calldata secondsAgos
    )
        external
        view
        override
        noDelegateCall
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s)
    {
        return
            observations.observe(
                //当前区块时间
                _blockTimestamp(),
                //[0, 30, 300, 1800]
                secondsAgos,
                //当前价格状态
                slot0.tick,
                //当前最新（最近一次写入）的 Observation 在环形数组中的索引位置。
                slot0.observationIndex,
                //当前 in-range 流动性
                liquidity,
                //当前 oracle buffer 的有效长度
                slot0.observationCardinality
            );
    }

    /// @inheritdoc IUniswapV3PoolActions
    function increaseObservationCardinalityNext(
        uint16 observationCardinalityNext
    ) external override lock noDelegateCall {
        uint16 observationCardinalityNextOld = slot0.observationCardinalityNext; // for the event
        uint16 observationCardinalityNextNew = observations.grow(
            observationCardinalityNextOld,
            observationCardinalityNext
        );
        slot0.observationCardinalityNext = observationCardinalityNextNew;
        if (observationCardinalityNextOld != observationCardinalityNextNew)
            emit IncreaseObservationCardinalityNext(observationCardinalityNextOld, observationCardinalityNextNew);
    }

    /// @inheritdoc IUniswapV3PoolActions
    /// @dev not locked because it initializes unlocked
    //整个池子生命周期的起点。
    //sqrtPriceX96 = 根号价格 x 2**96
    function initialize(uint160 sqrtPriceX96) external override {
        require(slot0.sqrtPriceX96 == 0, 'AI');

        int24 tick = TickMath.getTickAtSqrtRatio(sqrtPriceX96);

        (uint16 cardinality, uint16 cardinalityNext) = observations.initialize(_blockTimestamp());

        slot0 = Slot0({
            sqrtPriceX96: sqrtPriceX96,
            tick: tick,
            observationIndex: 0,
            observationCardinality: cardinality,
            observationCardinalityNext: cardinalityNext,
            feeProtocol: 0,
            unlocked: true
        });

        emit Initialize(sqrtPriceX96, tick);
    }

    struct ModifyPositionParams {
        // the address that owns the position
        address owner;
        // the lower and upper tick of the position
        int24 tickLower;
        int24 tickUpper;
        // any change in liquidity
        int128 liquidityDelta;
    }

    /// @dev Effect some changes to a position
    /// @param params the position details and the change to the position's liquidity to effect
    /// @return position a storage pointer referencing the position with the given owner and tick range
    /// @return amount0 the amount of token0 owed to the pool, negative if the pool should pay the recipient
    /// @return amount1 the amount of token1 owed to the pool, negative if the pool should pay the recipient
    //根据流动性算出再区间内我应该存入的token0与token1
    function _modifyPosition(
        ModifyPositionParams memory params
    ) private noDelegateCall returns (Position.Info storage position, int256 amount0, int256 amount1) {
        /*
        保证：
        tickLower < tickUpper
        tick 对齐 tickSpacing
        在 min / max tick 范围内
         */
        checkTicks(params.tickLower, params.tickUpper);

        /*
        里面有：
        当前 tick
        当前价格 sqrtPriceX96
        oracle 索引
        */
        Slot0 memory _slot0 = slot0; // SLOAD for gas optimization

        /**
        这个函数干的事：
        更新 Position.Info
        更新 tickLower / tickUpper 的 liquidityGross / liquidityNet
        不转账
        不更新池子总 liquidity
        */
        position = _updatePosition(
            params.owner,
            params.tickLower,
            params.tickUpper,
            //用户想要增加的流动性
            params.liquidityDelta,
            _slot0.tick
        );

        if (params.liquidityDelta != 0) {
            if (_slot0.tick < params.tickLower) {
                // current tick is below the passed range; liquidity can only become in range by crossing from left to
                // right, when we'll need _more_ token0 (it's becoming more valuable) so user must provide it
                amount0 = SqrtPriceMath.getAmount0Delta(
                    TickMath.getSqrtRatioAtTick(params.tickLower),
                    TickMath.getSqrtRatioAtTick(params.tickUpper),
                    params.liquidityDelta
                );
            } else if (_slot0.tick < params.tickUpper) {
                // current tick is inside the passed range
                uint128 liquidityBefore = liquidity; // SLOAD for gas optimization

                // write an oracle entry
                //因为池子有效流动性马上要变
                // oracle 的积分必须“先结算到旧状态”
                (slot0.observationIndex, slot0.observationCardinality) = observations.write(
                    // // 当前最新 observation 的 index
                    /**
                    现在最新的一条 observation 在数组中的位置，指向“上一条时间锚点”，新写入的 observation 基于它计算
                     */
                    _slot0.observationIndex,
                    // 当前区块时间
                    /**
                    用来算 delta = now - last.blockTimestamp  决定是否真的要写一条新 observation
                     */
                    _blockTimestamp(),
                    // 当前价格 tick
                    //用于计算： tickCumulative += tick × Δtime
                    _slot0.tick,
                    // 写入前的有效流动性
                    //写 observation 时使用的是“修改前的流动性”
                    liquidityBefore,
                    // 当前 observation 数量
                    //当前已启用的 observation 数量
                    //决定环形数组的长度，新 index = (index + 1) % cardinality
                    _slot0.observationCardinality,
                    // 允许的最大数量
                    //允许增长到的最大 observation 数量
                    _slot0.observationCardinalityNext
                );

                amount0 = SqrtPriceMath.getAmount0Delta(
                    //当前池子的价格
                    _slot0.sqrtPriceX96,
                    //区间顶部的价格
                    TickMath.getSqrtRatioAtTick(params.tickUpper),
                    params.liquidityDelta
                );
                amount1 = SqrtPriceMath.getAmount1Delta(
                    //区间底部的价格
                    TickMath.getSqrtRatioAtTick(params.tickLower),
                    //当前池子的价格
                    _slot0.sqrtPriceX96,
                    params.liquidityDelta
                );

                liquidity = LiquidityMath.addDelta(liquidityBefore, params.liquidityDelta);
            } else {
                // current tick is above the passed range; liquidity can only become in range by crossing from right to
                // left, when we'll need _more_ token1 (it's becoming more valuable) so user must provide it
                amount1 = SqrtPriceMath.getAmount1Delta(
                    TickMath.getSqrtRatioAtTick(params.tickLower),
                    TickMath.getSqrtRatioAtTick(params.tickUpper),
                    params.liquidityDelta
                );
            }
        }
    }

    /// @dev Gets and updates a position with the given liquidity delta
    /// @param owner the owner of the position
    /// @param tickLower the lower tick of the position's tick range
    /// @param tickUpper the upper tick of the position's tick range
    /// @param tick the current tick, passed to avoid sloads
    //用户头寸（Position）真正发生状态变化的唯一入口
    /*
    它同时负责：
    更新 Position（头寸）
    更新 Tick（区间边界）
    结算 手续费
    更新 时间 / oracle 相关数据
    必要时更新 tick bitmap
     */
    function _updatePosition(
        //owner 在 [tickLower, tickUpper] 这个价格区间里，
        // 想把自己的流动性改动 liquidityDelta（可正可负）
        address owner,
        int24 tickLower,
        int24 tickUpper,
        int128 liquidityDelta,
        int24 tick // 当前价格所在 tick
    ) private returns (Position.Info storage position) {
        //根据 (owner, tickLower, tickUpper) 定位唯一一个头寸，返回 storage 引用
        position = positions.get(owner, tickLower, tickUpper);

        //当前为止，全池累计的手续费增长
        uint256 _feeGrowthGlobal0X128 = feeGrowthGlobal0X128; // SLOAD for gas optimization
        uint256 _feeGrowthGlobal1X128 = feeGrowthGlobal1X128; // SLOAD for gas optimization

        // if we need to update the ticks, do it
        bool flippedLower;
        bool flippedUpper;
        if (liquidityDelta != 0) {
            uint32 time = _blockTimestamp();
            (int56 tickCumulative, uint160 secondsPerLiquidityCumulativeX128) = observations.observeSingle(
                time,
                0,
                slot0.tick,
                slot0.observationIndex,
                liquidity,
                slot0.observationCardinality
            );

            //在 tickLower 这个价格点上：增加 / 减少流动性，记录手续费 & 时间快照
            flippedLower = ticks.update(
                tickLower,
                tick,
                liquidityDelta,
                _feeGrowthGlobal0X128,
                _feeGrowthGlobal1X128,
                secondsPerLiquidityCumulativeX128,
                tickCumulative,
                time,
                false,
                maxLiquidityPerTick
            );

            ////在 tickUpper 这个价格点上：增加 / 减少流动性，记录手续费 & 时间快照
            flippedUpper = ticks.update(
                tickUpper,
                tick,
                liquidityDelta,
                _feeGrowthGlobal0X128,
                _feeGrowthGlobal1X128,
                secondsPerLiquidityCumulativeX128,
                tickCumulative,
                time,
                true,
                maxLiquidityPerTick
            );

            //flipped = 这个 tick 从“空” ↔ “非空”
            if (flippedLower) {
                tickBitmap.flipTick(tickLower, tickSpacing);
            }
            if (flippedUpper) {
                tickBitmap.flipTick(tickUpper, tickSpacing);
            }
        }

        //计算区间内手续费增长
        (uint256 feeGrowthInside0X128, uint256 feeGrowthInside1X128) = ticks.getFeeGrowthInside(
            tickLower,
            tickUpper,
            tick,
            _feeGrowthGlobal0X128,
            _feeGrowthGlobal1X128
        );

        position.update(liquidityDelta, feeGrowthInside0X128, feeGrowthInside1X128);

        // clear any tick data that is no longer needed
        //如果这个 tick 上已经 没有任何流动性
        // 就可以把它的 storage 清空
        // 节省 gas & 状态空间
        if (liquidityDelta < 0) {
            if (flippedLower) {
                ticks.clear(tickLower);
            }
            if (flippedUpper) {
                ticks.clear(tickUpper);
            }
        }
    }

    /// @inheritdoc IUniswapV3PoolActions
    /// @dev noDelegateCall is applied indirectly via _modifyPosition
    /*
    在 [tickLower, tickUpper] 价格区间内，
为 recipient 创建 / 增加一笔头寸（Position），
并向调用者收取所需的 token0 / token1。
     */
    //流动性是记给 recipient，token 是从 msg.sender 转进池子
    function mint(
        // 头寸归属人
        address recipient,
        // 价格下界
        int24 tickLower,
        // 价格上界
        int24 tickUpper,
        // 要增加的 liquidity 数量
        uint128 amount,
        // 回调参数（常用于携带 payer 信息
        bytes calldata data
    ) external override lock returns (uint256 amount0, uint256 amount1) {
        //没有流动性 → 什么都不做 → 拒绝
        require(amount > 0);
        //计算需要多少 token0 / token1
        (, int256 amount0Int, int256 amount1Int) = _modifyPosition(
            ModifyPositionParams({
                owner: recipient,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: int256(amount).toInt128()
            })
        );

        amount0 = uint256(amount0Int);
        amount1 = uint256(amount1Int);

        uint256 balance0Before;
        uint256 balance1Before;
        //记录池子原始余额（防作弊）
        //池子 不主动 transferFrom token，而是：“我告诉你该付多少，你自己转进来，我事后检查”
        //池子中token0的数量
        if (amount0 > 0) balance0Before = balance0();
        //池子中token1的数量
        if (amount1 > 0) balance1Before = balance1();
        //池子调用 调用者（msg.sender），要求它：给池子转 amount0 / amount1
        //谁调用了 pool.mint()，谁就必须实现 uniswapV3MintCallback
        //“我不管你是谁，只要你地址上有这个函数，我就调”
        IUniswapV3MintCallback(msg.sender).uniswapV3MintCallback(amount0, amount1, data);
        //池子 无法阻止你多转，但是少转一定会阻止
        if (amount0 > 0) require(balance0Before.add(amount0) <= balance0(), 'M0');
        if (amount1 > 0) require(balance1Before.add(amount1) <= balance1(), 'M1');

        emit Mint(msg.sender, recipient, tickLower, tickUpper, amount, amount0, amount1);
    }

    /// @inheritdoc IUniswapV3PoolActions
    //用户主动收集池子中能够让自己收集的手续费
    function collect(
        address recipient,
        int24 tickLower,
        int24 tickUpper,
        uint128 amount0Requested,
        uint128 amount1Requested
    ) external override lock returns (uint128 amount0, uint128 amount1) {
        // we don't need to checkTicks here, because invalid positions will never have non-zero tokensOwed{0,1}
        Position.Info storage position = positions.get(msg.sender, tickLower, tickUpper);

        //如何用户提取的amount0Requested大于postion中积累的手续费，那么最大智能提取postion中积累的手续费
        amount0 = amount0Requested > position.tokensOwed0 ? position.tokensOwed0 : amount0Requested;
        amount1 = amount1Requested > position.tokensOwed1 ? position.tokensOwed1 : amount1Requested;

        if (amount0 > 0) {
            position.tokensOwed0 -= amount0;
            TransferHelper.safeTransfer(token0, recipient, amount0);
        }
        if (amount1 > 0) {
            position.tokensOwed1 -= amount1;
            TransferHelper.safeTransfer(token1, recipient, amount1);
        }

        emit Collect(msg.sender, recipient, tickLower, tickUpper, amount0, amount1);
    }

    /// @inheritdoc IUniswapV3PoolActions
    /// @dev noDelegateCall is applied indirectly via _modifyPosition
    //burn = 减少某个 tick 区间的流动性，并把应得的 token 记账给 LP
    function burn(
        int24 tickLower,
        int24 tickUpper,
        //要移除的流动性数量
        uint128 amount
        //返回值 amount0 / amount1 本次 burn 应得 的 token 数量
    ) external override lock returns (uint256 amount0, uint256 amount1) {
        //根据我想要得到的负流动性，计算出我应该在区间内存入的token0与tonken1的数量
        //amount0Int < 0	pool 要给 LP token0
        // amount1Int < 0	pool 要给 LP token1
        (Position.Info storage position, int256 amount0Int, int256 amount1Int) = _modifyPosition(
            ModifyPositionParams({
                owner: msg.sender,
                tickLower: tickLower,
                tickUpper: tickUpper,
                //负数表示要：减少流动性（burn）
                liquidityDelta: -int256(amount).toInt128()
            })
        );

        amount0 = uint256(-amount0Int);
        amount1 = uint256(-amount1Int);

        /*
        为什么不直接 transfer？
        V3 的 LP Position 是 NFT
        可能：
        多次 burn
        多次 swap 累计手续费
        所以统一用：
        */
        if (amount0 > 0 || amount1 > 0) {
            (position.tokensOwed0, position.tokensOwed1) = (
                position.tokensOwed0 + uint128(amount0),
                position.tokensOwed1 + uint128(amount1)
            );
        }

        emit Burn(msg.sender, tickLower, tickUpper, amount, amount0, amount1);
    }

    /*
    **SwapCache 是 swap 过程中的“共享只读缓存”，
    专门缓存那些：
    不随 swap step 变化
    或只需要算一次的变量**
    */
    /*
    Oracle 的目标
给你一个“过去一段时间的平均价格”
这就是 TWAP（Time Weighted Average Price）
     */
    struct SwapCache {
        // the protocol fee for the input token
        //协议手续费比例（Uniswap 协议抽成）
        // 只针对 输入 token（exactInput / exactOutput）
        uint8 feeProtocol;
        // liquidity at the beginning of the swap
        //swap 开始时的流动性
        //swap 中 liquidity 会变（跨 tick），
        // 但这里保存的是 “起始快照”。
        uint128 liquidityStart;
        // the timestamp of the current block
        //当前区块时间,用于：oracle（TWAP）tick 累积计算
        uint32 blockTimestamp;
        // the current value of the tick accumulator, computed only if we cross an initialized tick
        //tick × 时间 的累计值,只有在 swap 跨越“已初始化 tick”时才算
        int56 tickCumulative;
        // the current value of seconds per liquidity accumulator, computed only if we cross an initialized tick
        //每单位流动性的时间累积
        uint160 secondsPerLiquidityCumulativeX128;
        // whether we've computed and cached the above two accumulators
        //标记：tickCumulative,secondsPerLiquidityCumulativeX128,是否已经算过
        bool computedLatestObservation;
    }

    // the top level state of the swap, the results of which are recorded in storage at the end
    //SwapState = 全局进度
    struct SwapState {
        // the amount remaining to be swapped in/out of the input/output asset
        //还没完成的 swap 数量
        int256 amountSpecifiedRemaining;
        // the amount already swapped out/in of the output/input asset
        //已经算出来的结果
        //和 amountSpecifiedRemaining 方向相反
        int256 amountCalculated;
        // current sqrt(price)
        //当前价格（平方根形式）
        uint160 sqrtPriceX96;
        // the tick associated with the current price
        //当前价格对应的 tick
        int24 tick;
        // the global fee growth of the input token
        //全局手续费累积
        uint256 feeGrowthGlobalX128;
        // amount of input token paid as protocol fee
        //协议抽成的手续费
        uint128 protocolFee;
        // the current liquidity in range
        //当前价格区间内可用的流动性
        uint128 liquidity;
    }

    //StepComputations = 当前这一步怎么算
    struct StepComputations {
        // the price at the beginning of the step
        //本 step 开始时的价格 等于 state.sqrtPriceX96
        uint160 sqrtPriceStartX96;
        // the next tick to swap to from the current tick in the swap direction
        //沿 swap 方向 的下一个 tick 来自 tickBitmap.nextInitializedTickWithinOneWord(...)
        int24 tickNext;
        // whether tickNext is initialized or not
        /*
        tickNext 上 是否有流动性变化
        决定：
        是否要 crossing tick
        是否更新 liquidity
         */
        bool initialized;
        // sqrt(price) for the next tick (1/0)
        //tickNext 对应的价格
        uint160 sqrtPriceNextX96;
        // how much is being swapped in in this step
        //本 step 实际消耗的输入 token
        // 不包含手续费（fee 单独算）
        uint256 amountIn;
        // how much is being swapped out
        //本 step 实际得到的输出 token
        uint256 amountOut;
        // how much fee is being paid in
        //本 step 支付的手续费
        uint256 feeAmount;
    }

    /// @inheritdoc IUniswapV3PoolActions
    //swap() = 初始化 → while 分步 swap → 跨 tick 更新流动性 → 更新 oracle → 结算手续费 → 回调收钱
    function swap(
        //谁接收 swap 的输出代币
        //swap 得到的代币 会直接转给这个地址
        // 输入代币不是从这里扣，而是通过 callback 扣
        address recipient,
        /*
        zeroForOne	含义
        true	用 token0 换 token1
        false	用 token1 换 token0

        🧠 对应价格变化方向：
        zeroForOne = true → 价格下降（tick 向左）
        zeroForOne = false → 价格上升（tick 向右）
         */
        bool zeroForOne,
        /*
        amountSpecified	类型
        > 0	Exact Input（我指定投入多少）
        < 0	Exact Output（我指定想要多少输出）
         */
        int256 amountSpecified,
        //本次 swap 允许价格走到的极限
        //防止：被滑点吃光，被 MEV / sandwich 攻击
        uint160 sqrtPriceLimitX96,
        //传给 callback 的任意数据
        bytes calldata data
        /*
        📌 最终 token0 / token1 的净变化

        🔑 记住这个规则：

        正数 = 池子收到的
        负数 = 池子付出的
         */
    ) external override noDelegateCall returns (int256 amount0, int256 amount1) {
        require(amountSpecified != 0, 'AS');

        Slot0 memory slot0Start = slot0;

        //锁“整个池子在一次状态更新过程中，不能被再次进入”。
        /*
        只要是下面这些函数，都会用这个锁：
        swap
        mint
        burn
        collect
        flash
        👉 凡是会修改 pool storage 的函数，都必须拿锁
         */
        require(slot0Start.unlocked, 'LOK');
        /*
            价格保护（滑点限制）
            zeroForOne：价格只能 下降   sqrtPriceLimitX96 < slot0Start.sqrtPriceX96
            oneForZero：价格只能 上升   sqrtPriceLimitX96 > slot0Start.sqrtPriceX96
             */
        require(
            zeroForOne
                ? sqrtPriceLimitX96 < slot0Start.sqrtPriceX96 && sqrtPriceLimitX96 > TickMath.MIN_SQRT_RATIO
                : sqrtPriceLimitX96 > slot0Start.sqrtPriceX96 && sqrtPriceLimitX96 < TickMath.MAX_SQRT_RATIO,
            'SPL'
        );

        slot0.unlocked = false;

        /*
        SwapCache = 整个 swap 只算一次的东西
        用途：
        oracle
        protocol fee
        初始流动性快照
        */
        SwapCache memory cache = SwapCache({
            //swap 开始时，池子在当前 tick 区间内的总流动性
            liquidityStart: liquidity,
            //当前 block 的时间戳（uint32）
            blockTimestamp: _blockTimestamp(),
            /*
            slot0Start.feeProtocol 是什么？
            这是一个 8 位 packed 配置字段：
            [ 高 4 bit | 低 4 bit ]
              token1      token0
            低 4 bit → token0 的协议费比例
            高 4 bit → token1 的协议费比例
             */
            //zeroForOne == true → 输入是 token0
            // zeroForOne == false → 输入是 token1
            //% 16  取低 4 bit（token0 协议费）
            // >> 4  取高 4 bit（token1 协议费）
            feeProtocol: zeroForOne ? (slot0Start.feeProtocol % 16) : (slot0Start.feeProtocol >> 4),
            /*
            用于 oracle 的累积变量（秒 / 流动性）
            为什么初始化为 0？
            惰性计算
            只有在 第一次跨初始化 tick 时才计算真实值
             */
            secondsPerLiquidityCumulativeX128: 0,
            /*
            tick × 时间 的累计值（TWAP 核心）
            也是：
            只有跨 tick 才需要
            没跨就不算
             */
            tickCumulative: 0,
            //oracle 的“最新观测值是否已经算过了？”
            computedLatestObservation: false
        });

        /*
        模式	amountSpecified	含义
        Exact Input	> 0	我给你 确定数量的输入，输出多少随价格
        Exact Output	< 0	我指定 必须拿到这么多输出，输入最多你自己算
        */
        bool exactInput = amountSpecified > 0;

        //👉 它不是全局状态
        // 👉 它是一次 swap 过程中的“临时工作区”
        SwapState memory state = SwapState({
            /*
            📌 还剩多少没处理的 swap 数量
            如果 exactInput == true
            👉 表示 还剩多少输入 token 没用完
            如果 exactInput == false
            👉 表示 还差多少输出 token 才满足用户要求
            🔁 在 swap 循环中：
            每跨一个 tick
            每算一次 swap step
            都会不断 减少它
             */
            amountSpecifiedRemaining: amountSpecified,
            /*
            📌 已经计算出来的对侧 token 数量
            exactInput：
            你给定输入
            👉 amountCalculated = 已得到的输出
            exactOutput：
            你给定输出
            👉 amountCalculated = 实际消耗的输入
            💡 最终返回的 amount0 / amount1 就来源于它
             */
            amountCalculated: 0,
            /*
            📌 当前 swap 过程中的价格
            初始值 = 当前池子真实价格
            swap 过程中：
            每一步都会更新
            会逐渐逼近：
            下一个 tick 的价格
            或 sqrtPriceLimitX96
            ⚠️ 注意：
            这是 swap 内部的临时价格，
            最终会写回 slot0.sqrtPriceX96
             */
            sqrtPriceX96: slot0Start.sqrtPriceX96,
            /*
            📌 当前价格所在的 tick
            初始值 = pool 当前 tick
            每当价格穿过 tick boundary：
            tick 会更新
            会触发 tick crossing 逻辑（流动性变化）
             */
            tick: slot0Start.tick,
            /*
            📌 当前 swap 方向对应的手续费累积变量
            zeroForOne == true
            用 token0 换 token1
            👉 手续费收的是 token0
            zeroForOne == false
            用 token1 换 token0
            👉 手续费收的是 token1
            💡 这是 LP 计算收益的核心变量
            swap 每一步都会累加它
             */
            feeGrowthGlobalX128: zeroForOne ? feeGrowthGlobal0X128 : feeGrowthGlobal1X128,
            /*
            📌 本次 swap 中累积的“协议手续费”
            如果开启了 protocol fee：
            swap 中会把一部分手续费划给协议
            最终：
            这部分会累加进 protocolFees
            📦 这里先从 0 开始算
             */
            protocolFee: 0,
            /*
            📌 当前 swap step 可用的流动性
            初始值 = 当前 tick 区间的 active liquidity
            每次：
            跨 tick
            调用 crossTick
            流动性会 + / -
            ⚠️ 这是：
            “当前价格区间内能参与 swap 的真实流动性”
             */
            liquidity: cache.liquidityStart
        });

        // continue swapping as long as we haven't used the entire input/output and haven't reached the price limit
        //钱用完 / 目标 amount 达成
        // 价格碰到限制
        while (state.amountSpecifiedRemaining != 0 && state.sqrtPriceX96 != sqrtPriceLimitX96) {
            StepComputations memory step;

            step.sqrtPriceStartX96 = state.sqrtPriceX96;

            //找 swap 方向上 的下一个 tick
            // 👉 initialized 决定是否要 cross tick 
            //tickNext 不是“本 step 实际走到的 tick”，
            // 而是“本 step 理论上最多能走到的边界”。
            //tickNext = 沿 swap 方向，下一个“可能导致状态变化的边界 tick”
            /*
            它只可能是以下三类之一：
            下一个初始化 tick（流动性变化点）
            MIN_TICK / MAX_TICK
            被 priceLimit 截断的边界
            ⚠️ 绝对不会是区间内部的某个 tick
             */
            (step.tickNext, step.initialized) = tickBitmap.nextInitializedTickWithinOneWord(
                state.tick,
                tickSpacing,
                //zeroForOne == true 价格下降（向左）
                zeroForOne
            );

            // ensure that we do not overshoot the min/max tick, as the tick bitmap is not aware of these bounds
            if (step.tickNext < TickMath.MIN_TICK) {
                step.tickNext = TickMath.MIN_TICK;
            } else if (step.tickNext > TickMath.MAX_TICK) {
                step.tickNext = TickMath.MAX_TICK;
            }

            // get the price for the next tick
            step.sqrtPriceNextX96 = TickMath.getSqrtRatioAtTick(step.tickNext);

            // compute values to swap to the target tick, price limit, or point where input/output amount is exhausted
            //在“当前流动性”下，从当前价格 → 目标价格（tick / limit），算这一小步能走多远
            /*
            结果是：
            新价格
            本 step 用了多少 input
            得到多少 output
            交了多少 fee
             */
            //在当前 tick 区间内，用现有流动性，把价格从 state.sqrtPriceX96 推到一个“目标价格”，算出：
            // 实际用了多少输入、给了多少输出、收了多少手续费，以及新的价格。
            (state.sqrtPriceX96, step.amountIn, step.amountOut, step.feeAmount) = SwapMath.computeSwapStep(
                //swap 是从这个价格开始推进
                state.sqrtPriceX96,
                /*
                🎯 它在干嘛？
                决定本 step 最远能把价格推到哪里
                目标价只有两种可能：
                1️⃣ 下一个 initialized tick 的价格
                2️⃣ 用户设定的价格上限 sqrtPriceLimitX96
                取 “更早会碰到的那个”
                 */
                (zeroForOne ? step.sqrtPriceNextX96 < sqrtPriceLimitX96 : step.sqrtPriceNextX96 > sqrtPriceLimitX96)
                    ? sqrtPriceLimitX96
                    : step.sqrtPriceNextX96,
                /*
                👉 当前 tick 区间内的有效流动性
                不跨 tick 时：它是常量
                一旦 cross tick：会改变
                 */
                state.liquidity,
                /*
                👉 本次 swap 还剩多少没完成
                exactInput：
                是 还没花掉的输入
                exactOutput：
                是 还没拿到的输出（负数）
                ⚠️ 正负号非常重要
                 */
                state.amountSpecifiedRemaining,
                //LP 手续费（如 3000 = 0.3%）
                fee
            );

            /*
            exactInput = true
            用户给定的是 输入数量（想投入多少 token）
            */
            if (exactInput) {
                //剩余要投入的输入 token
                state.amountSpecifiedRemaining -= (step.amountIn + step.feeAmount).toInt256();
                //已经得到的输出 token（注意 sub() 这里用了负号，因为 swap 的正负语义）
                state.amountCalculated = state.amountCalculated.sub(step.amountOut.toInt256());
            } else {
                state.amountSpecifiedRemaining += step.amountOut.toInt256();
                state.amountCalculated = state.amountCalculated.add((step.amountIn + step.feeAmount).toInt256());
            }

            // if the protocol fee is on, calculate how much is owed, decrement feeAmount, and increment protocolFee
            //👉 LP 手续费 vs 协议抽成
            // 👉 抽成部分不进 LP
            if (cache.feeProtocol > 0) {
                /*
                step.feeAmount = 0.3 token0
                feeProtocol = 4 （表示 1/4 给协议）
                delta = 0.3 / 4 = 0.075 token0 给协议
                 */
                uint256 delta = step.feeAmount / cache.feeProtocol;
                //剩下的 step.feeAmount 仍然是 给 LP 的手续费
                step.feeAmount -= delta;
                //累积 本 swap step 的协议手续费
                state.protocolFee += uint128(delta);
            }

            // update global fee tracker
            //判断当前区间是否有流动性，如果没有流动性，手续费不需要累积（因为没人分配）
            if (state.liquidity > 0)
                //FullMath.mulDiv(a, b, c)，先做 a*b 再除以 c，高精度乘除法，避免溢出
                //feeGrowthGlobalX128 += (step.feeAmount * 2^128) / liquidity
                /*
                feeGrowthGlobalX128 表示 每单位流动性已累积的手续费
                当 LP 查询自己的收益时：
                LP手续费 = (feeGrowthGlobalX128_now - feeGrowthGlobalX128_last) * LP_liquidity / 2^128
                用 2^128 只是为了在 整数运算中保留小数精度
                 */
                state.feeGrowthGlobalX128 += FullMath.mulDiv(step.feeAmount, FixedPoint128.Q128, state.liquidity);

            // shift tick if we reached the next price
            //这一 step 正好撞到了 tick 边界
            //sqrtPriceNextX96是swap方向上遇到的第一个界限
            //当价格到达这个边界的时候才会执行以下if逻辑
            if (state.sqrtPriceX96 == step.sqrtPriceNextX96) {
                // if the tick is initialized, run the tick transition
                /*
                initialized = true → 该 tick 上有人提供过流动性
                只有 初始化的 tick 才会触发流动性 net 变化
                如果 tick 没有人提供流动性（未初始化），跨过去直接跳过
                 */
                if (step.initialized) {
                    // check for the placeholder value, which we replace with the actual value the first time the swap
                    // crosses an initialized tick
                    if (!cache.computedLatestObservation) {
                        /*
                        tickCumulative = 价格累加，用于 oracle
                        secondsPerLiquidityCumulativeX128 = 每单位流动性累积秒数，用于 TWAP
                        只在 第一次跨 tick 时计算，避免重复计算
                         */
                        (cache.tickCumulative, cache.secondsPerLiquidityCumulativeX128) = observations.observeSingle(
                            cache.blockTimestamp,
                            0,
                            slot0Start.tick,
                            slot0Start.observationIndex,
                            cache.liquidityStart,
                            slot0Start.observationCardinality
                        );
                        cache.computedLatestObservation = true;
                    }
                    /*
                    ticks.cross() 计算跨 tick 后的 流动性净变化：
                    liquidityNet > 0 → 增加流动性
                    liquidityNet < 0 → 减少流动性
                    参数包含：
                    当前 tick 的 feeGrowth、oracle 累计值、timestamp
                    跨 tick 后 LP 手续费和 TWAP 更新
                     */
                    //liquidityNet表示下一个区间内的流动性，根据流动性计算区间内能够给出的代币数量
                    int128 liquidityNet = ticks.cross(
                        step.tickNext,
                        (zeroForOne ? state.feeGrowthGlobalX128 : feeGrowthGlobal0X128),
                        (zeroForOne ? feeGrowthGlobal1X128 : state.feeGrowthGlobalX128),
                        cache.secondsPerLiquidityCumulativeX128,
                        cache.tickCumulative,
                        cache.blockTimestamp
                    );
                    // if we're moving leftward, we interpret liquidityNet as the opposite sign
                    // safe because liquidityNet cannot be type(int128).min
                    //左移价格时，流动性符号翻转
                    // 这样可以保证流动性加减方向正确
                    if (zeroForOne) liquidityNet = -liquidityNet;

                    //把跨 tick 后的流动性 net 加到当前区间
                    // 这保证 跨 tick 后 swap step 继续用新的流动性计算下一步价格
                    state.liquidity = LiquidityMath.addDelta(state.liquidity, liquidityNet);
                }

                /*
                如果价格下降（zeroForOne = true），tick = 左边界 - 1
                如果价格上升，tick = 右边界
                这样保证 tick 对应当前价格所在区间
                 */
                state.tick = zeroForOne ? step.tickNext - 1 : step.tickNext;
            } else if (state.sqrtPriceX96 != step.sqrtPriceStartX96) {
                // recompute unless we're on a lower tick boundary (i.e. already transitioned ticks), and haven't moved
                /*
                价格有移动，但没跨 tick
                重新计算 tick 对应的价格区间
                避免 tick 值和价格不一致
                 */
                state.tick = TickMath.getTickAtSqrtRatio(state.sqrtPriceX96);
            }
        }

        // update tick and write an oracle entry if the tick change
        //state.tick 是 本轮 swap 计算后的 tick
        // slot0Start.tick 是 swap 开始时的 tick
        //意思：本轮 swap 是否跨越了一个 tick
        // 为什么重要：跨 tick 才可能影响 TWAP（价格加权平均），不跨 tick 的话 oracle 不需要写新值
        if (state.tick != slot0Start.tick) {
            /*
            目的：记录本轮 swap 前的 tick、时间、流动性到 oracle
            作用：
            TWAP 计算需要历史价格和流动性
            每次 tick 改变时写一次，可以保证 oracle 的精度
            返回值：
            observationIndex：新的观测点索引
            observationCardinality：观测点总容量
             */
            /*
             oracle 数组里每一个元素是一个 Observation，结构如下（简化版）：
            struct Observation {
                uint32 blockTimestamp;                       // 记录时间
                int56  tickCumulative;                       // tick 的时间累积值
                uint160 secondsPerLiquidityCumulativeX128;   // 单位流动性的时间累积
                bool initialized;                            // 是否有效
            }
              */
            //observationIndex是oracle数组索引，observationCardinality是oracle数组容量
            (uint16 observationIndex, uint16 observationCardinality) = observations.write(
                slot0Start.observationIndex,
                cache.blockTimestamp,
                slot0Start.tick,
                cache.liquidityStart,
                slot0Start.observationCardinality,
                slot0Start.observationCardinalityNext
            );
            /*
            更新 slot0，保证：
            当前价格
            当前 tick
            oracle 最新观测索引
            oracle 容量
            这四项都是池子全局状态最关键的数据
             */
            (slot0.sqrtPriceX96, slot0.tick, slot0.observationIndex, slot0.observationCardinality) = (
                state.sqrtPriceX96,
                state.tick,
                observationIndex,
                observationCardinality
            );
        } else {
            // otherwise just update the price
            //如果本轮 swap 没有跨 tick：不需要写新的 oracle, 只更新价格即可
            slot0.sqrtPriceX96 = state.sqrtPriceX96;
        }

        // update liquidity if it changed
        //swap 过程中流动性可能变化很多次，但真正写入全局状态（storage）的，只在 swap 结束时统一写一次。
        if (cache.liquidityStart != state.liquidity) liquidity = state.liquidity;

        // update fee growth global and, if necessary, protocol fees
        // overflow is acceptable, protocol has to withdraw before it hits type(uint128).max fees
        //把 swap 过程中在 memory 里累计的手续费结果，一次性写回全局状态（storage）。
        if (zeroForOne) {
            //feeGrowthGlobalX128 是每 1 单位流动性累计获得的手续费 feeGrowthGlobal += feeAmount / liquidity
            feeGrowthGlobal0X128 = state.feeGrowthGlobalX128;
            //把协议应得的 token0 手续费加入协议账户
            if (state.protocolFee > 0) protocolFees.token0 += state.protocolFee;
        } else {
            feeGrowthGlobal1X128 = state.feeGrowthGlobalX128;
            if (state.protocolFee > 0) protocolFees.token1 += state.protocolFee;
        }

        //amountSpecified   用户在调用 swap 时给的参数
        //state.amountSpecifiedRemaining，swap 过程中 还没用掉 / 还没满足的数量，会在 while 循环里不断变化
        //state.amountCalculated，swap 过程中 已经计算出的“另一种 token 的数量”

        // 对 exact input：
        // 是“已算出的输出量”（负数）
        // 对 exact output：
        // 是“已算出的输入量”（正数）

        //amountSpecified - state.amountSpecifiedRemaining 表示用户给的token0数量没有用完，减去剩余的
        //state.amountCalculated是计算出的token1数量
        (amount0, amount1) = zeroForOne == exactInput
            ? (amountSpecified - state.amountSpecifiedRemaining, state.amountCalculated)
            : (state.amountCalculated, amountSpecified - state.amountSpecifiedRemaining);

        // do the transfers and collect payment
        if (zeroForOne) {
            //说明token1是给用户的，先发送过去
            if (amount1 < 0) TransferHelper.safeTransfer(token1, recipient, uint256(-amount1));

            uint256 balance0Before = balance0();
            /*
            bytes memory data = abi.encode(
                SwapCallbackData({
                    path: path,          // tokenA -> tokenB -> tokenC
                    payer: msg.sender    // 谁付钱
                })
            );

            pool 必须知道：
                谁付钱
                用什么 token
                是否多跳
             */
            IUniswapV3SwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
            require(balance0Before.add(uint256(amount0)) <= balance0(), 'IIA');
        } else {
            if (amount0 < 0) TransferHelper.safeTransfer(token0, recipient, uint256(-amount0));

            uint256 balance1Before = balance1();
            IUniswapV3SwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
            require(balance1Before.add(uint256(amount1)) <= balance1(), 'IIA');
        }

        emit Swap(msg.sender, recipient, amount0, amount1, state.sqrtPriceX96, state.liquidity, state.tick);
        slot0.unlocked = true;
    }

    /// @inheritdoc IUniswapV3PoolActions
    //闪电贷
    /*
    flash = 从池子借 token → 在 callback 里用 → 同一笔交易还本 + 手续费

    📌 不需要事先有资产
    📌 不改价格、不动 tick
    📌 本质是 “基于池子余额安全检查的闪电贷”
     */
    function flash(
        //借到 token 的地址
        address recipient,
        //借 token0 数量
        uint256 amount0,
        //借 token1 数量
        uint256 amount1,
        //原样透传给 callback（和 swap 一样）
        bytes calldata data
    ) external override lock noDelegateCall {
        //没 LP，不允许 flash
        // 因为 feeGrowth 要按 liquidity 分摊
        uint128 _liquidity = liquidity;
        require(_liquidity > 0, 'L');

        uint256 fee0 = FullMath.mulDivRoundingUp(amount0, fee, 1e6);
        uint256 fee1 = FullMath.mulDivRoundingUp(amount1, fee, 1e6);
        //借之前池子中的余额
        uint256 balance0Before = balance0();
        uint256 balance1Before = balance1();

        if (amount0 > 0) TransferHelper.safeTransfer(token0, recipient, amount0);
        if (amount1 > 0) TransferHelper.safeTransfer(token1, recipient, amount1);

        IUniswapV3FlashCallback(msg.sender).uniswapV3FlashCallback(fee0, fee1, data);

        //归还后池子中的余额
        uint256 balance0After = balance0();
        uint256 balance1After = balance1();

        require(balance0Before.add(fee0) <= balance0After, 'F0');
        require(balance1Before.add(fee1) <= balance1After, 'F1');

        // sub is safe because we know balanceAfter is gt balanceBefore by at least fee
        //用户多付的余额
        uint256 paid0 = balance0After - balance0Before;
        uint256 paid1 = balance1After - balance1Before;
        //→ 一部分给协议        → 剩下的按流动性比例记给 LP
        if (paid0 > 0) {
            /*
            feeProtocol = [ token1 | token0 ]
                             4 bits   4 bits
            % 16 👉 取低 4 位（token0）
             */
            uint8 feeProtocol0 = slot0.feeProtocol % 16;
            /*
            举例：
            paid0 = 100
            feeProtocol0 = 4
            👉 协议费 = 100 / 4 = 25
            👉 LP 分到 = 75
             */
            uint256 fees0 = feeProtocol0 == 0 ? 0 : paid0 / feeProtocol0;
            if (uint128(fees0) > 0) protocolFees.token0 += uint128(fees0);
            //单位流动性（1 liquidity）能分到多少 token0 手续费
            feeGrowthGlobal0X128 += FullMath.mulDiv(paid0 - fees0, FixedPoint128.Q128, _liquidity);
        }
        if (paid1 > 0) {
            //>> 4取高四位 token1
            uint8 feeProtocol1 = slot0.feeProtocol >> 4;
            uint256 fees1 = feeProtocol1 == 0 ? 0 : paid1 / feeProtocol1;
            if (uint128(fees1) > 0) protocolFees.token1 += uint128(fees1);
            feeGrowthGlobal1X128 += FullMath.mulDiv(paid1 - fees1, FixedPoint128.Q128, _liquidity);
        }

        emit Flash(msg.sender, recipient, amount0, amount1, paid0, paid1);
    }

    /// @inheritdoc IUniswapV3PoolOwnerActions
    function setFeeProtocol(uint8 feeProtocol0, uint8 feeProtocol1) external override lock onlyFactoryOwner {
        require(
            /*
            允许值：
                0 → 不收协议费
                4~10 → 收协议费，分母 = 4~10
                例：4 → 1/4 给协议，6 → 1/6 给协议
             */
            (feeProtocol0 == 0 || (feeProtocol0 >= 4 && feeProtocol0 <= 10)) &&
                (feeProtocol1 == 0 || (feeProtocol1 >= 4 && feeProtocol1 <= 10))
        );
        uint8 feeProtocolOld = slot0.feeProtocol;
        /*
        << 是 左移运算符
        意思：把 feeProtocol1 的二进制向左移动 4 位
        目的：把 token1 的费率放到高 4 位
         */
        slot0.feeProtocol = feeProtocol0 + (feeProtocol1 << 4);
        emit SetFeeProtocol(feeProtocolOld % 16, feeProtocolOld >> 4, feeProtocol0, feeProtocol1);
    }

    /// @inheritdoc IUniswapV3PoolOwnerActions
    //协议费提取函数
    function collectProtocol(
        //协议费要转给谁
        address recipient,
        //本次请求提取 token0 的最大数量
        uint128 amount0Requested,
        //本次请求提取 token1 的最大数量
        uint128 amount1Requested
    ) external override lock onlyFactoryOwner returns (uint128 amount0, uint128 amount1) {
        amount0 = amount0Requested > protocolFees.token0 ? protocolFees.token0 : amount0Requested;
        amount1 = amount1Requested > protocolFees.token1 ? protocolFees.token1 : amount1Requested;

        if (amount0 > 0) {
            //目的是 不让 protocolFees.token0 减为 0，避免清零存储槽（SSTORE）链上清零很费 gas，所以保留 1 单位就行，未来可以累加再提
            if (amount0 == protocolFees.token0) amount0--; // ensure that the slot is not cleared, for gas savings
            protocolFees.token0 -= amount0;
            TransferHelper.safeTransfer(token0, recipient, amount0);
        }
        if (amount1 > 0) {
            if (amount1 == protocolFees.token1) amount1--; // ensure that the slot is not cleared, for gas savings
            protocolFees.token1 -= amount1;
            TransferHelper.safeTransfer(token1, recipient, amount1);
        }

        emit CollectProtocol(msg.sender, recipient, amount0, amount1);
    }
}
