// SPDX-License-Identifier: BUSL-1.1
pragma solidity =0.7.6;
pragma abicoder v2;

import {UniswapV3Factory} from './../contracts/UniswapV3Factory.sol';
import {UniswapV3Pool} from './../contracts/UniswapV3Pool.sol';
import {Test} from 'forge-std/Test.sol';
import {TokenA} from './../contracts/TokenA.sol';
import {TokenB} from './../contracts/TokenB.sol';
import {Oracle} from './../contracts/libraries/Oracle.sol';
import {TickMath} from './../contracts/libraries/TickMath.sol';

contract UniswapV3FactoryTest is Test {
    struct Position {
        uint128 liquidity;
        uint256 feeGrowthInside0LastX128;
        uint256 feeGrowthInside1LastX128;
        uint128 tokensOwed0;
        uint128 tokensOwed1;
    }

    UniswapV3Factory factory;
    UniswapV3Pool pool;
    TokenA tokenA;
    TokenB tokenB;
    Position position;

    function setUp() public {
        factory = new UniswapV3Factory();
        tokenA = new TokenA(address(this), address(this));
        tokenB = new TokenB(address(this), address(this));
        pool = UniswapV3Pool(factory.createPool(address(tokenA), address(tokenB), 10000));
    }

    function tokenAmount() public {
        emit log('');
        emit log('===========balanceOf info===========');
        emit log_named_decimal_uint('tokenA address(this)', tokenA.balanceOf(address(this)), 18);
        emit log_named_decimal_uint('tokenB address(this)', tokenB.balanceOf(address(this)), 18);
        emit log_named_decimal_uint('tokenA pool', tokenA.balanceOf(address(pool)), 18);
        emit log_named_decimal_uint('tokenB pool', tokenB.balanceOf(address(pool)), 18);
    }

    function getBalance(address addr, string memory log) public {
        emit log_named_decimal_uint(log, tokenA.balanceOf(addr), 18);
        emit log_named_decimal_uint(log, tokenB.balanceOf(addr), 18);
    }

    function getInitialize() public {
        emit log_named_address('msg.sender', msg.sender);
        emit log_named_address('address(this)', address(this));

        emit log_named_address('factory address', address(factory));
        emit log_named_address('pool', address(pool));
        emit log_named_address('tokenA', address(tokenA));
        emit log_named_address('tokenB', address(tokenB));
    }

    function getFactory() public {
        emit log_named_int('feeAmountTickSpacing[10000]', int24(factory.feeAmountTickSpacing(10000)));
        emit log_named_address('pool', address(pool));
        emit log_named_address('getPool', factory.getPool(address(tokenA), address(tokenB), 10000));
        assert(factory.getPool(address(tokenA), address(tokenB), 10000) == address(pool));
        emit log_named_address('factory owner', factory.owner());
        assert(factory.owner() == address(this));
        factory.enableFeeAmount(50000, 1000);
        emit log_named_int('feeAmountTickSpacing[50000]', int24(factory.feeAmountTickSpacing(50000)));
        assert(factory.feeAmountTickSpacing(50000) == 1000);
        factory.setOwner(vm.addr(1));
        emit log_named_address('factory owner', factory.owner());
        assert(factory.owner() == vm.addr(1));
    }

    function getObservation(uint32 i) public {
        (
            uint32 blockTimestamp,
            int56 tickCumulative,
            uint160 secondsPerLiquidityCumulativeX128,
            bool initialized
        ) = pool.observations(i);
        string memory init = initialized ? 'true' : 'false';
        emit log_named_uint('blockTimestamp', blockTimestamp);
        emit log_named_int('tickCumulative', tickCumulative);
        emit log_named_uint('secondsPerLiquidityCumulativeX128', secondsPerLiquidityCumulativeX128);
        emit log_named_string('initialized', init);
    }

    function getPool() public {
        emit log_named_address('factory address', pool.factory());
        emit log_named_int("pool's fee", pool.fee());
        emit log_named_uint('feeGrowthGlobal0', pool.feeGrowthGlobal0X128());
        emit log_named_uint('feeGrowthGlobal1', pool.feeGrowthGlobal1X128());
        emit log_named_uint('liquidity', pool.liquidity());
        emit log_named_uint('maxLiquidityPerTick', pool.maxLiquidityPerTick());
    }

    //这是池子通过回调，调用的函数，这个函数中的msg.sender是池子的地址
    function uniswapV3MintCallback(uint256 amount0, uint256 amount1, bytes calldata) external {
        if (amount0 > 0) {
            tokenA.transfer(msg.sender, amount0);
        }
        if (amount1 > 0) {
            tokenB.transfer(msg.sender, amount1);
        }
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external {
        if (amount0Delta > 0) {
            tokenA.transfer(msg.sender, uint256(amount0Delta));
        }
        if (amount1Delta > 0) {
            tokenB.transfer(msg.sender, uint256(amount1Delta));
        }
    }

    function getPostionInfo(Position memory position) public {
        emit log('');
        emit log('===========position info===========');
        emit log_named_decimal_uint('liquidity', position.liquidity, 18);
        emit log_named_decimal_uint('feeGrowthInside0LastX128', position.feeGrowthInside0LastX128, 18);
        emit log_named_decimal_uint('feeGrowthInside1LastX128', position.feeGrowthInside1LastX128, 18);
        emit log_named_decimal_uint('tokensOwed0', position.tokensOwed0, 18);
        emit log_named_decimal_uint('tokensOwed1', position.tokensOwed1, 18);
    }

    function getPosition(address owner, int24 tickLower, int24 tickUpper) public returns (Position memory position) {
        bytes32 key = keccak256(abi.encodePacked(owner, tickLower, tickUpper));
        (
            uint128 liquidity,
            uint256 feeGrowthInside0LastX128,
            uint256 feeGrowthInside1LastX128,
            uint128 tokensOwed0,
            uint128 tokensOwed1
        ) = pool.positions(key);

        position = Position({
            liquidity: liquidity,
            feeGrowthInside0LastX128: feeGrowthInside0LastX128,
            feeGrowthInside1LastX128: feeGrowthInside1LastX128,
            tokensOwed0: tokensOwed0,
            tokensOwed1: tokensOwed1
        });
    }

    function testInitializePool() public {
        // sqrtPriceX96 = 2^96 表示 token0 == token1（1:1）
        pool.initialize(uint160(1 << 96));

        int24 tickLower = -200;
        int24 tickUpper = 200;
        uint128 liquidity = 10000e18;
        // bytes calldata data = '';

        emit log('');
        emit log('this mint');
        pool.mint(
            address(this), // recipient
            tickLower, // tickLower
            tickUpper, // tickUpper
            liquidity, // liquidity
            ''
        );
        tokenAmount();
        position = getPosition(address(this), tickLower, tickUpper);
        getPostionInfo(position);

        emit log('');
        emit log('this swap');
        uint160 sqrtPriceLimitX96 = TickMath.getSqrtRatioAtTick(-600);
        pool.swap(address(this), true, 10e18, sqrtPriceLimitX96, '');
        tokenAmount();
        position = getPosition(address(this), tickLower, tickUpper);
        getPostionInfo(position);

        emit log('');
        emit log('this burn');
        pool.burn(tickLower, tickUpper, liquidity);
        tokenAmount();
        position = getPosition(address(this), tickLower, tickUpper);
        getPostionInfo(position);

        emit log('');
        emit log('this collect');
        pool.collect(address(this), tickLower, tickUpper, 200e18, 200e18);
        tokenAmount();
        position = getPosition(address(this), tickLower, tickUpper);
        getPostionInfo(position);
    }
}
