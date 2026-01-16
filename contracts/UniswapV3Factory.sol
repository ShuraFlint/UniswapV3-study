// SPDX-License-Identifier: BUSL-1.1
pragma solidity =0.7.6;

import './interfaces/IUniswapV3Factory.sol';

import './UniswapV3PoolDeployer.sol';
import './NoDelegateCall.sol';

import './UniswapV3Pool.sol';

/// @title Canonical Uniswap V3 factory
/// @notice Deploys Uniswap V3 pools and manages ownership and control over pool protocol fees
//🎯 创建 Pool（交易池）
// 🎯 管理手续费档位（fee → tickSpacing）
// 🎯 记录并查询 Pool 地址
contract UniswapV3Factory is IUniswapV3Factory, UniswapV3PoolDeployer, NoDelegateCall {
    /// @inheritdoc IUniswapV3Factory
    address public override owner;

    /// @inheritdoc IUniswapV3Factory
    /**
    fee	    tickSpacing
    500	    10
    3000	60
    10000	200
     */
    mapping(uint24 => int24) public override feeAmountTickSpacing;
    /// @inheritdoc IUniswapV3Factory
    //token0, token1, fee => pool
    mapping(address => mapping(address => mapping(uint24 => address))) public override getPool;

    constructor() {
        owner = msg.sender;
        emit OwnerChanged(address(0), msg.sender);

        // p = 1.0001 ** tick

        //0.05%     tick间隔是10
        /**
        🟢 低手续费池（0.05%）
        典型：
        USDC / USDT
        DAI / USDC
        特点：
        价格 极稳定
        大部分时间就在 1 附近微小波动
        每笔手续费 很少
        👉 LP 想赚钱只能靠：
        价格非常贴近市场
        流动性极度集中
        成交量很大
        📌 所以：
        手续费小 → 允许更密的 tick，是为了让价格以更高“分辨率”变化，从而支持精细定价和高效套利
         */
        feeAmountTickSpacing[500] = 10;
        emit FeeAmountEnabled(500, 10);

        //0.3%     tick间隔是60
        feeAmountTickSpacing[3000] = 60;
        emit FeeAmountEnabled(3000, 60);
        //1%        tick间隔是200
        /**
        典型：

        山寨币 / ETH
        高波动、低流动性资产
        特点：
        价格 大幅跳动
        交易不频繁
        每笔手续费 很高
        👉 LP 赚钱靠的是：
        一次 swap 就赚很多 fee
        而不是贴着市场精确报价
        📌 所以：
        不需要 tick 很密
         */
        feeAmountTickSpacing[10000] = 200;
        emit FeeAmountEnabled(10000, 200);
    }

    /// @inheritdoc IUniswapV3Factory
    function createPool(
        address tokenA,
        address tokenB,
        uint24 fee
        //noDelegateCall：只能是这个factory合约去创建createPool
    ) external override noDelegateCall returns (address pool) {
        require(tokenA != tokenB);
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        require(token0 != address(0));
        int24 tickSpacing = feeAmountTickSpacing[fee];
        require(tickSpacing != 0);
        require(getPool[token0][token1][fee] == address(0));
        //理论上你可以启用很多 fee，但现实中大多数 Factory 只启用 3~5 个档位
        pool = deploy(address(this), token0, token1, fee, tickSpacing);
        getPool[token0][token1][fee] = pool;
        // populate mapping in the reverse direction, deliberate choice to avoid the cost of comparing addresses
        getPool[token1][token0][fee] = pool;
        emit PoolCreated(token0, token1, fee, tickSpacing, pool);
    }

    /// @inheritdoc IUniswapV3Factory
    function setOwner(address _owner) external override {
        require(msg.sender == owner);
        emit OwnerChanged(owner, _owner);
        owner = _owner;
    }

    /// @inheritdoc IUniswapV3Factory
    //由owner主动添加手续费档位
    function enableFeeAmount(uint24 fee, int24 tickSpacing) public override {
        require(msg.sender == owner);
        /**
        fee 在 Uniswap V3 中表示“每笔交易收取的手续费”，单位是百万分之一（hundredths of a bip）
        1 bip = 0.01% = 0.0001
        fee = 500 → 0.05%
        fee = 3000 → 0.3%
        fee = 10000 → 1%
        上限 1,000,000 = 100%
        理论上不可能收超过 100% 的手续费
        所以这是一个合理的上限防护
        fee 不可以为负数
        Solidity 的 uint24 是无符号整数
        所以根本无法为负数 ✅
         */
        require(fee < 1000000);
        // tick spacing is capped at 16384 to prevent the situation where tickSpacing is so large that
        // TickBitmap#nextInitializedTickWithinOneWord overflows int24 container from a valid tick
        // 16384 ticks represents a >5x price change with ticks of 1 bips
        require(tickSpacing > 0 && tickSpacing < 16384);
        require(feeAmountTickSpacing[fee] == 0);

        feeAmountTickSpacing[fee] = tickSpacing;
        emit FeeAmountEnabled(fee, tickSpacing);
    }
}
