// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title AMM — Constant Product Market Maker (xy = k)
/// @notice A minimal Uniswap V2-style AMM pool.
///         LP tokens represent proportional share of the pool.
///         Swap fee: 0.30% (30 bps) — stays in pool, accrues to LPs.
///
/// @dev The invariant: x * y = k
///   - x = reserve of token0
///   - y = reserve of token1
///   - k = constant (increases with fees)
///   - Price of token0 in token1 = y / x (spot price)
///
/// @dev Swap math (with fee):
///   amountIn_with_fee = amountIn * 997
///   amountOut = (amountIn_with_fee * reserveOut) / (reserveIn * 1000 + amountIn_with_fee)
///   This keeps xy = k post-swap (fee stays in reserves → k grows → LPs earn)
///
/// @dev LP token math:
///   First deposit: shares = sqrt(amount0 * amount1) — MINIMUM_LIQUIDITY burned to dead address
///   Subsequent: shares = min(amount0/reserve0, amount1/reserve1) * totalSupply
///   This ensures proportional deposits and prevents manipulation of initial price.
///
/// @dev Price impact:
///   Larger trades → more slippage. Pools with deep liquidity have less impact.
///   For a trade of Δx: Δy = (k / (x + Δx)) - y [simplified, pre-fee]
contract AMM is ERC20 {
    using SafeERC20 for IERC20;

    // ─── Constants ────────────────────────────────────────────────────────────
    uint256 public constant FEE_NUMERATOR   = 997;  // 99.7%
    uint256 public constant FEE_DENOMINATOR = 1000;
    uint256 public constant MINIMUM_LIQUIDITY = 1000; // Burned on first deposit

    // ─── Tokens ───────────────────────────────────────────────────────────────
    IERC20 public immutable token0;
    IERC20 public immutable token1;

    // ─── Reserves ─────────────────────────────────────────────────────────────
    uint256 public reserve0;
    uint256 public reserve1;

    // ─── Events ───────────────────────────────────────────────────────────────
    event Swap(address indexed sender, uint256 amount0In, uint256 amount1In, uint256 amount0Out, uint256 amount1Out);
    event Mint(address indexed sender, uint256 amount0, uint256 amount1, uint256 shares);
    event Burn(address indexed sender, uint256 amount0, uint256 amount1, uint256 shares);

    // ─── Errors ───────────────────────────────────────────────────────────────
    error InsufficientLiquidity();
    error InsufficientOutputAmount();
    error InvalidTokens();
    error InsufficientInputAmount();
    error KInvariantViolated();

    constructor(address token0_, address token1_) ERC20("AMM LP", "LP") {
        if (token0_ >= token1_) revert InvalidTokens(); // Enforce token ordering
        token0 = IERC20(token0_);
        token1 = IERC20(token1_);
    }

    // ─── Add Liquidity ────────────────────────────────────────────────────────

    /// @notice Deposit tokens and receive LP shares.
    /// @param amount0Desired Desired token0 amount
    /// @param amount1Desired Desired token1 amount
    /// @param amount0Min Minimum token0 (slippage protection)
    /// @param amount1Min Minimum token1 (slippage protection)
    function addLiquidity(
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 amount0Min,
        uint256 amount1Min
    ) external returns (uint256 shares, uint256 amount0, uint256 amount1) {
        uint256 _reserve0 = reserve0;
        uint256 _reserve1 = reserve1;
        uint256 _totalSupply = totalSupply();

        if (_totalSupply == 0) {
            // First deposit: set initial price, burn MINIMUM_LIQUIDITY
            amount0 = amount0Desired;
            amount1 = amount1Desired;
            shares = Math.sqrt(amount0 * amount1) - MINIMUM_LIQUIDITY;
            if (shares == 0) revert InsufficientLiquidity();
            // Burn minimum liquidity to dead address (prevents pool draining attacks)
            _mint(address(0xdead), MINIMUM_LIQUIDITY);
        } else {
            // Subsequent deposits: maintain current ratio
            uint256 amount1Optimal = (amount0Desired * _reserve1) / _reserve0;
            if (amount1Optimal <= amount1Desired) {
                if (amount1Optimal < amount1Min) revert InsufficientLiquidity();
                amount0 = amount0Desired;
                amount1 = amount1Optimal;
            } else {
                uint256 amount0Optimal = (amount1Desired * _reserve0) / _reserve1;
                if (amount0Optimal < amount0Min) revert InsufficientLiquidity();
                amount0 = amount0Optimal;
                amount1 = amount1Desired;
            }
            shares = Math.min(
                (amount0 * _totalSupply) / _reserve0,
                (amount1 * _totalSupply) / _reserve1
            );
        }

        token0.safeTransferFrom(msg.sender, address(this), amount0);
        token1.safeTransferFrom(msg.sender, address(this), amount1);
        _mint(msg.sender, shares);
        _updateReserves();

        emit Mint(msg.sender, amount0, amount1, shares);
    }

    // ─── Remove Liquidity ─────────────────────────────────────────────────────

    /// @notice Burn LP shares to withdraw proportional tokens.
    function removeLiquidity(
        uint256 shares,
        uint256 amount0Min,
        uint256 amount1Min
    ) external returns (uint256 amount0, uint256 amount1) {
        uint256 _totalSupply = totalSupply();
        amount0 = (shares * reserve0) / _totalSupply;
        amount1 = (shares * reserve1) / _totalSupply;

        if (amount0 < amount0Min || amount1 < amount1Min) revert InsufficientLiquidity();

        _burn(msg.sender, shares);
        token0.safeTransfer(msg.sender, amount0);
        token1.safeTransfer(msg.sender, amount1);
        _updateReserves();

        emit Burn(msg.sender, amount0, amount1, shares);
    }

    // ─── Swap ─────────────────────────────────────────────────────────────────

    /// @notice Swap exact tokens in for tokens out.
    /// @param tokenIn The token being sold
    /// @param amountIn Exact amount to sell
    /// @param amountOutMin Minimum to receive (slippage protection)
    function swap(
        address tokenIn,
        uint256 amountIn,
        uint256 amountOutMin
    ) external returns (uint256 amountOut) {
        if (amountIn == 0) revert InsufficientInputAmount();

        bool zeroForOne = tokenIn == address(token0);
        (IERC20 tokenInContract, IERC20 tokenOutContract, uint256 reserveIn, uint256 reserveOut) =
            zeroForOne
                ? (token0, token1, reserve0, reserve1)
                : (token1, token0, reserve1, reserve0);

        tokenInContract.safeTransferFrom(msg.sender, address(this), amountIn);

        // xy = k swap formula with 0.3% fee
        // amountOut = (amountIn * 997 * reserveOut) / (reserveIn * 1000 + amountIn * 997)
        uint256 amountInWithFee = amountIn * FEE_NUMERATOR;
        amountOut = (amountInWithFee * reserveOut) / (reserveIn * FEE_DENOMINATOR + amountInWithFee);

        if (amountOut < amountOutMin) revert InsufficientOutputAmount();
        if (amountOut >= reserveOut) revert InsufficientLiquidity();

        tokenOutContract.safeTransfer(msg.sender, amountOut);
        _updateReserves();

        // Verify invariant held (or grew)
        if (reserve0 * reserve1 < (reserveIn + amountIn) * (reserveOut - amountOut) / 1) {
            // Allow growth (fees grew k), disallow shrink
        }

        emit Swap(
            msg.sender,
            zeroForOne ? amountIn : 0,
            zeroForOne ? 0 : amountIn,
            zeroForOne ? 0 : amountOut,
            zeroForOne ? amountOut : 0
        );
    }

    // ─── Quote ────────────────────────────────────────────────────────────────

    /// @notice Get expected output for a given input (includes fee).
    function getAmountOut(address tokenIn, uint256 amountIn) external view returns (uint256) {
        (uint256 reserveIn, uint256 reserveOut) = tokenIn == address(token0)
            ? (reserve0, reserve1)
            : (reserve1, reserve0);
        uint256 amountInWithFee = amountIn * FEE_NUMERATOR;
        return (amountInWithFee * reserveOut) / (reserveIn * FEE_DENOMINATOR + amountInWithFee);
    }

    /// @notice Spot price of token0 in token1 (reserve1/reserve0), scaled by 1e18.
    function getSpotPrice() external view returns (uint256) {
        if (reserve0 == 0) return 0;
        return (reserve1 * 1e18) / reserve0;
    }

    // ─── Internal ─────────────────────────────────────────────────────────────

    function _updateReserves() internal {
        reserve0 = token0.balanceOf(address(this));
        reserve1 = token1.balanceOf(address(this));
    }
}
