// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "./interfaces/IERC20.sol";
import {IPoolManagerV4, IUnlockCallbackV4} from "./interfaces/IPoolManagerV4.sol";
import {SafeTransferLib} from "./libraries/SafeTransferLib.sol";
import {ReentrancyGuard} from "./utils/ReentrancyGuard.sol";
import {EphFeeYieldStakingVault} from "./EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "./EphOperatorBondRegistry.sol";

/// @title EphV4HookZap
/// @notice Zero-burn Uniswap v4 Hook Zap and Buyback adapter for $EPH.
///         Routes native ETH directly through the live Uniswap v4 $EPH PoolKey
///         (preserving the 2% Uniswap v4 hook fee flywheel) and atomically:
///           - Path A1: swaps ETH -> $EPH and stakes into EphFeeYieldStakingVault on behalf of msg.sender
///           - Path A2: swaps ETH -> $EPH and bonds into EphOperatorBondRegistry on behalf of msg.sender
///           - Path B:  swaps protocol ETH fees -> $EPH for EphFeeRouter buyback-and-stake distribution
/// @dev Strictly zero supply reduction: no burn function and no dead-address transfers.
///      Enforces callback-in-progress state (_unlockPending), exact $EPH take delta verification,
///      int128.min-safe delta decoding, and zero residual ETH/$EPH balances.
contract EphV4HookZap is IUnlockCallbackV4, ReentrancyGuard {
    using SafeTransferLib for IERC20;

    /// @notice Share of swapped or routed $EPH that leaves circulation. Fixed at zero by design.
    uint16 public constant SUPPLY_REDUCTION_BPS = 0;

    /// @notice Uniswap v4 TickMath.MIN_SQRT_PRICE + 1 for zeroForOne (ETH -> $EPH) swaps.
    ///         Slippage protection is strictly enforced by minEphOut.
    uint160 public constant MIN_SQRT_PRICE_PLUS_ONE = 4295128740;

    /// @notice Canonical Ethereum mainnet Uniswap v4 $EPH hook address pinned in PoolKey.
    address public constant CANONICAL_EPH_HOOK = 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc;

    IPoolManagerV4 public immutable poolManager;
    IERC20 public immutable ephToken;
    EphFeeYieldStakingVault public immutable stakingVault;
    EphOperatorBondRegistry public immutable bondRegistry;

    address public immutable currency0;
    address public immutable currency1;
    uint24 public immutable poolFee;
    int24 public immutable tickSpacing;
    address public immutable hooks;
    bytes32 public immutable poolId;

    uint256 private _unlockPending = 1; // 1 = idle, 2 = awaiting single unlockCallback
    uint256 public totalEthZapped;
    uint256 public totalEphAcquired;

    event ZappedAndStaked(
        address indexed user,
        uint256 ethSpent,
        uint256 ephStaked,
        EphFeeYieldStakingVault.LockTier indexed tier,
        uint256 indexed positionId
    );
    event ZappedAndBonded(
        address indexed operator,
        uint256 ethSpent,
        uint256 ephBonded,
        EphOperatorBondRegistry.OperatorRole indexed role
    );
    event EthSwappedForEph(
        address indexed caller, address indexed recipient, uint256 ethSpent, uint256 ephOut
    );

    error ZeroAddress();
    error ZeroAmount();
    error ZeroMinOut();
    error InvalidPoolKey();
    error InvalidHookAddress(address provided, address expected);
    error DeadlineExpired(uint256 deadline, uint256 currentTimestamp);
    error NotPoolManager();
    error UnlockNotInProgress();
    error AmountTooLarge();
    error UnexpectedSwapDelta(int128 amount0, int128 amount1);
    error ExcessiveEthOwed(uint256 ethOwed, uint256 ethIn);
    error InsufficientOutput(uint256 actualOut, uint256 minOut);
    error EthRefundFailed();
    error DirectEthNotAccepted();
    error TakeDeltaMismatch(uint256 received, uint256 expected);

    constructor(
        IPoolManagerV4 poolManager_,
        IERC20 ephToken_,
        EphFeeYieldStakingVault stakingVault_,
        EphOperatorBondRegistry bondRegistry_,
        IPoolManagerV4.PoolKey memory key_
    ) {
        if (
            address(poolManager_) == address(0) || address(ephToken_) == address(0)
                || address(stakingVault_) == address(0) || address(bondRegistry_) == address(0)
                || key_.hooks == address(0)
        ) revert ZeroAddress();
        if (key_.currency0 != address(0) || key_.currency1 != address(ephToken_)) {
            revert InvalidPoolKey();
        }
        if (key_.tickSpacing <= 0) revert InvalidPoolKey();
        if (key_.hooks != CANONICAL_EPH_HOOK) revert InvalidHookAddress(key_.hooks, CANONICAL_EPH_HOOK);

        poolManager = poolManager_;
        ephToken = ephToken_;
        stakingVault = stakingVault_;
        bondRegistry = bondRegistry_;

        currency0 = key_.currency0;
        currency1 = key_.currency1;
        poolFee = key_.fee;
        tickSpacing = key_.tickSpacing;
        hooks = key_.hooks;
        poolId = keccak256(abi.encode(key_));
    }

    /// @notice Returns the immutable Uniswap v4 PoolKey for the $EPH hook pool.
    function poolKey() public view returns (IPoolManagerV4.PoolKey memory) {
        return IPoolManagerV4.PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: poolFee,
            tickSpacing: tickSpacing,
            hooks: hooks
        });
    }

    /// @notice Path A1: Swaps native ETH -> $EPH via the live Uniswap v4 hook pool and
    ///         stakes the resulting $EPH into EphFeeYieldStakingVault for msg.sender.
    function zapEthAndStake(
        EphFeeYieldStakingVault.LockTier tier,
        uint256 minEphOut,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 ephOut, uint256 positionId) {
        _checkSwapInputs(msg.value, minEphOut, deadline);

        uint256 ethSpent;
        (ephOut, ethSpent) = _swapEthToEph(msg.value, minEphOut);

        totalEthZapped += ethSpent;
        totalEphAcquired += ephOut;

        ephToken.safeApprove(address(stakingVault), ephOut);
        positionId = stakingVault.stakeFor(msg.sender, ephOut, tier);
        ephToken.safeApprove(address(stakingVault), 0);

        _refundSurplusEth(msg.sender, msg.value - ethSpent);
        emit ZappedAndStaked(msg.sender, ethSpent, ephOut, tier, positionId);
    }

    /// @notice Path A2: Swaps native ETH -> $EPH via the live Uniswap v4 hook pool and
    ///         bonds the resulting $EPH into EphOperatorBondRegistry for msg.sender.
    function zapEthAndBond(
        EphOperatorBondRegistry.OperatorRole role,
        uint256 minEphOut,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 ephOut) {
        _checkSwapInputs(msg.value, minEphOut, deadline);

        uint256 ethSpent;
        (ephOut, ethSpent) = _swapEthToEph(msg.value, minEphOut);

        totalEthZapped += ethSpent;
        totalEphAcquired += ephOut;

        ephToken.safeApprove(address(bondRegistry), ephOut);
        bondRegistry.bondFor(msg.sender, role, ephOut);
        ephToken.safeApprove(address(bondRegistry), 0);

        _refundSurplusEth(msg.sender, msg.value - ethSpent);
        emit ZappedAndBonded(msg.sender, ethSpent, ephOut, role);
    }

    /// @notice Path B: Swaps native ETH -> $EPH via the live Uniswap v4 hook pool and
    ///         transfers the acquired $EPH to recipient (used by EphFeeRouter for
    ///         protocol fee buyback-and-stake).
    function swapEthForEph(uint256 minEphOut, uint256 deadline, address recipient)
        external
        payable
        nonReentrant
        returns (uint256 ephOut, uint256 ethSpent)
    {
        if (recipient == address(0)) revert ZeroAddress();
        _checkSwapInputs(msg.value, minEphOut, deadline);

        (ephOut, ethSpent) = _swapEthToEph(msg.value, minEphOut);

        totalEthZapped += ethSpent;
        totalEphAcquired += ephOut;

        ephToken.safeTransfer(recipient, ephOut);
        _refundSurplusEth(msg.sender, msg.value - ethSpent);
        emit EthSwappedForEph(msg.sender, recipient, ethSpent, ephOut);
    }

    /// @inheritdoc IUnlockCallbackV4
    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        if (_unlockPending != 2) revert UnlockNotInProgress();
        _unlockPending = 1;

        (uint256 ethIn, uint256 minEphOut) = abi.decode(data, (uint256, uint256));
        if (ethIn > uint256(uint128(type(int128).max))) revert AmountTooLarge();

        int256 delta = poolManager.swap(
            poolKey(),
            IPoolManagerV4.SwapParams({
                zeroForOne: true,
                amountSpecified: -int256(ethIn),
                sqrtPriceLimitX96: MIN_SQRT_PRICE_PLUS_ONE
            }),
            ""
        );

        int128 amount0 = int128(delta >> 128);
        int128 amount1 = int128(delta);
        if (amount0 >= 0 || amount1 <= 0) revert UnexpectedSwapDelta(amount0, amount1);

        // Safe negation via int256 so even type(int128).min cannot overflow.
        uint256 ethOwed = uint256(-int256(amount0));
        uint256 ephExpected = uint256(uint128(amount1));
        if (ethOwed > ethIn) revert ExcessiveEthOwed(ethOwed, ethIn);
        if (ephExpected < minEphOut) revert InsufficientOutput(ephExpected, minEphOut);

        uint256 paid = poolManager.settle{value: ethOwed}();
        if (paid != ethOwed) revert ExcessiveEthOwed(paid, ethOwed);

        // verify the take by balance delta so a short delivery can never be
        // topped up from $EPH that happens to sit in the zap.
        // Strict equality on a balance delta: any reentrant balance change makes this revert,
        // and the only caller is the immutable PoolManager, so slither's stale balance read is
        // intended here.
        // slither-disable-start reentrancy-balance
        uint256 ephBefore = ephToken.balanceOf(address(this));
        poolManager.take(currency1, address(this), ephExpected);
        uint256 ephReceived = ephToken.balanceOf(address(this)) - ephBefore;
        if (ephReceived != ephExpected) revert TakeDeltaMismatch(ephReceived, ephExpected);
        // slither-disable-end reentrancy-balance
        return abi.encode(ephExpected, ethOwed);
    }

    /// @notice Only accepts ETH refunds from PoolManager during unlock settlement.
    receive() external payable {
        if (msg.sender != address(poolManager)) revert DirectEthNotAccepted();
    }

    function _checkSwapInputs(uint256 ethIn, uint256 minEphOut, uint256 deadline) internal view {
        if (ethIn == 0) revert ZeroAmount();
        if (minEphOut == 0) revert ZeroMinOut();
        if (block.timestamp > deadline) revert DeadlineExpired(deadline, block.timestamp);
    }

    function _swapEthToEph(uint256 ethIn, uint256 minEphOut)
        internal
        returns (uint256 ephOut, uint256 ethSpent)
    {
        _unlockPending = 2;
        bytes memory res = poolManager.unlock(abi.encode(ethIn, minEphOut));
        if (_unlockPending != 1) revert UnlockNotInProgress();
        (ephOut, ethSpent) = abi.decode(res, (uint256, uint256));
    }

    function _refundSurplusEth(address to, uint256 surplus) internal {
        if (surplus != 0) {
            (bool ok,) = to.call{value: surplus}("");
            if (!ok) revert EthRefundFailed();
        }
    }
}
