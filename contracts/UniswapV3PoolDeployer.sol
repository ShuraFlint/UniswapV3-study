// SPDX-License-Identifier: BUSL-1.1
pragma solidity =0.7.6;

import './interfaces/IUniswapV3PoolDeployer.sol';

import './UniswapV3Pool.sol';

contract UniswapV3PoolDeployer is IUniswapV3PoolDeployer {
    struct Parameters {
        address factory;
        address token0;
        address token1;
        uint24 fee;
        int24 tickSpacing;
    }

    /// @inheritdoc IUniswapV3PoolDeployer
    Parameters public override parameters;

    /// @dev Deploys a pool with the given parameters by transiently setting the parameters storage slot and then
    /// clearing it after deploying the pool.
    /// @param factory The contract address of the Uniswap V3 factory
    /// @param token0 The first token of the pool by address sort order
    /// @param token1 The second token of the pool by address sort order
    /// @param fee The fee collected upon every swap in the pool, denominated in hundredths of a bip
    /// @param tickSpacing The spacing between usable ticks
    function deploy(
        address factory,
        address token0,
        address token1,
        uint24 fee,
        int24 tickSpacing
    ) internal returns (address pool) {
        /**
        在 UniswapV3Pool.sol 里，有这样的代码（精简版）：
        constructor() {
            (
                factory,
                token0,
                token1,
                fee,
                tickSpacing
            ) = IUniswapV3PoolDeployer(msg.sender).parameters();

            require(factory != address(0));
        }
         */
        parameters = Parameters({factory: factory, token0: token0, token1: token1, fee: fee, tickSpacing: tickSpacing});
        //parameters 不是给 new 用的，而是给 UniswapV3Pool 的构造函数“主动读取”的
        //在 Solidity 0.6+ 版本中：带 {salt: ...} 的 new 会自动使用 EVM 的 CREATE2 指令
        pool = address(new UniswapV3Pool{salt: keccak256(abi.encode(token0, token1, fee))}());
        delete parameters;
    }

    /**
    //预测pool地址
    function computePoolAddress(
    address deployer,
    address token0,
    address token1,
    uint24 fee,
    bytes32 poolInitCodeHash
    ) public pure returns (address) {
        bytes32 salt = keccak256(abi.encode(token0, token1, fee));
        bytes32 hash = keccak256(
            abi.encodePacked(
                bytes1(0xff),
                deployer,
                salt,
                poolInitCodeHash
            )
        );
        return address(uint160(uint256(hash)));
    }
     */
}
