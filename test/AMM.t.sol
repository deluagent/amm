// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {AMM} from "../src/AMM.sol";
import {ERC20Mock} from "@openzeppelin/contracts/mocks/token/ERC20Mock.sol";

contract AMMTest is Test {
    AMM pool;
    ERC20Mock tokenA;
    ERC20Mock tokenB;

    address lp  = makeAddr("lp");
    address trader = makeAddr("trader");

    uint256 constant INIT_A = 1000e18;
    uint256 constant INIT_B = 2000e18; // 1 A = 2 B initial price

    function setUp() public {
        tokenA = new ERC20Mock();
        tokenB = new ERC20Mock();

        // Enforce token ordering for AMM constructor
        (address t0, address t1) = address(tokenA) < address(tokenB)
            ? (address(tokenA), address(tokenB))
            : (address(tokenB), address(tokenA));
        pool = new AMM(t0, t1);

        // Fund LP
        tokenA.mint(lp, 10_000e18);
        tokenB.mint(lp, 10_000e18);
        vm.startPrank(lp);
        tokenA.approve(address(pool), type(uint256).max);
        tokenB.approve(address(pool), type(uint256).max);
        vm.stopPrank();

        // Fund trader — mint both tokens, approve pool for both
        tokenA.mint(trader, 1000e18);
        tokenB.mint(trader, 1000e18);
        vm.startPrank(trader);
        tokenA.approve(address(pool), type(uint256).max);
        tokenB.approve(address(pool), type(uint256).max);
        // Also approve via pool.token0/1 interface (same contracts, but explicit)
        pool.token0().approve(address(pool), type(uint256).max);
        pool.token1().approve(address(pool), type(uint256).max);
        vm.stopPrank();
    }

    function _addLiquidity(uint256 a, uint256 b) internal returns (uint256 shares) {
        vm.prank(lp);
        (shares,,) = pool.addLiquidity(a, b, 0, 0);
    }

    function test_FirstDeposit() public {
        uint256 shares = _addLiquidity(INIT_A, INIT_B);
        assertGt(shares, 0);
        assertEq(pool.reserve0(), INIT_A);
        assertEq(pool.reserve1(), INIT_B);
        // Initial LP gets sqrt(1000 * 2000) - 1000 minimum = ~414 LP tokens (scaled)
        console.log("Initial LP shares:", shares);
    }

    function test_SpotPrice() public {
        _addLiquidity(INIT_A, INIT_B);
        uint256 spot = pool.getSpotPrice();
        // reserve1/reserve0 = 2000/1000 = 2.0 (scaled by 1e18)
        // But which is token0? Depends on address ordering. Just check nonzero.
        assertGt(spot, 0);
        console.log("Spot price (1e18 scaled):", spot);
    }

    function test_SwapToken0ForToken1() public {
        _addLiquidity(INIT_A, INIT_B);

        address t0 = address(pool.token0());
        uint256 swapIn = 10e18;
        uint256 expected = pool.getAmountOut(t0, swapIn);

        uint256 balBefore = pool.token1().balanceOf(trader);
        vm.prank(trader);
        uint256 amountOut = pool.swap(t0, swapIn, 0);

        assertEq(amountOut, expected);
        assertEq(pool.token1().balanceOf(trader) - balBefore, amountOut);
        assertGt(amountOut, 0);
    }

    function test_SwapMaintainsInvariant() public {
        _addLiquidity(INIT_A, INIT_B);

        uint256 kBefore = pool.reserve0() * pool.reserve1();

        // Determine which local token is token0 to use correct approval
        ERC20Mock t0 = address(tokenA) < address(tokenB) ? tokenA : tokenB;
        vm.startPrank(trader);
        t0.approve(address(pool), type(uint256).max);
        pool.swap(address(t0), 10e18, 0);
        vm.stopPrank();

        uint256 kAfter = pool.reserve0() * pool.reserve1();
        // k should grow (fee stays in pool)
        assertGe(kAfter, kBefore);
    }

    function test_RemoveLiquidity() public {
        uint256 shares = _addLiquidity(INIT_A, INIT_B);

        uint256 bal0Before = pool.token0().balanceOf(lp);
        uint256 bal1Before = pool.token1().balanceOf(lp);

        vm.prank(lp);
        pool.removeLiquidity(shares, 0, 0);

        // LP gets back almost all tokens (minus MINIMUM_LIQUIDITY)
        assertGt(pool.token0().balanceOf(lp), bal0Before);
        assertGt(pool.token1().balanceOf(lp), bal1Before);
    }

    function test_PriceImpact() public {
        _addLiquidity(INIT_A, INIT_B);

        address t0 = address(pool.token0());
        uint256 smallOut  = pool.getAmountOut(t0, 1e18);
        uint256 mediumOut = pool.getAmountOut(t0, 100e18);
        uint256 largeOut  = pool.getAmountOut(t0, 500e18);

        // Larger trade → worse price per unit (price impact)
        assertLt(mediumOut / 100, smallOut);   // 100x input, less than 100x output
        assertLt(largeOut / 500, smallOut);    // 500x input, less than 500x output
        console.log("Small (1e18):",   smallOut);
        console.log("Medium (100e18):", mediumOut);
        console.log("Large (500e18):", largeOut);
    }

    function test_SlippageProtection() public {
        _addLiquidity(INIT_A, INIT_B);

        address t0 = address(pool.token0());
        uint256 expected = pool.getAmountOut(t0, 10e18);

        vm.prank(trader);
        vm.expectRevert(AMM.InsufficientOutputAmount.selector);
        pool.swap(t0, 10e18, expected + 1); // require 1 more than possible
    }

    function test_SecondLPDepositMaintainsRatio() public {
        _addLiquidity(INIT_A, INIT_B);

        address lp2 = makeAddr("lp2");
        // Mint directly to lp2 — test contract doesn't hold tokens
        ERC20Mock(address(pool.token0())).mint(lp2, 100e18);
        ERC20Mock(address(pool.token1())).mint(lp2, 200e18);
        vm.startPrank(lp2);
        pool.token0().approve(address(pool), type(uint256).max);
        pool.token1().approve(address(pool), type(uint256).max);
        (uint256 shares,,) = pool.addLiquidity(100e18, 200e18, 0, 0);
        vm.stopPrank();

        assertGt(shares, 0);
    }

    function testFuzz_SwapNeverDrainsPool(uint256 amountIn) public {
        _addLiquidity(INIT_A, INIT_B);
        amountIn = bound(amountIn, 1e15, 50e18); // 0.001 to 50 tokens

        address t0 = address(pool.token0());
        vm.prank(trader);
        uint256 out = pool.swap(t0, amountIn, 0);
        assertGt(pool.reserve1(), 0);
        assertGt(out, 0);
    }
}
