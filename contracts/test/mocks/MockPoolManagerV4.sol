// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "../../src/interfaces/IERC20.sol";
import {IPoolManagerV4, IUnlockCallbackV4} from "../../src/interfaces/IPoolManagerV4.sol";
import {SafeTransferLib} from "../../src/libraries/SafeTransferLib.sol";

/// @title MockPoolManagerV4
/// @notice Deterministic Uniswap v4 PoolManager mock for unit, fuzz and invariant tests.
///         Simulates a 2% hook fee (200 bps) taken on ETH input before swapping at a fixed
///         rate, enforcing unlock -> swap -> settle -> take accounting.
contract MockPoolManagerV4 is IPoolManagerV4 {
    using SafeTransferLib for IERC20;

    uint256 public constant HOOK_FEE_BPS = 200; // 2%
    uint256 public constant BPS_DENOMINATOR = 10_000;

    /// @notice Exchange rate in $EPH wei per 1 ETH wei (e.g. 10_000_000 = 10M $EPH per ETH).
    uint256 public ephPerEth;
    /// @notice Optional cap on ETH consumed per swap (0 = unlimited) to test partial-fill refunds.
    uint256 public maxEthFill;

    uint256 public totalHookFeesEth;
    uint256 public swapCount;

    bool private _unlocked;
    uint256 private _pendingEthOwed;
    uint256 private _pendingEphOut;
    address private _pendingCurrency1;

    error AlreadyUnlocked();
    error NotUnlocked();
    error UnsettledDelta();
    error InvalidSwapDirection();
    error ExactInputOnly();

    constructor(uint256 ephPerEth_) {
        ephPerEth = ephPerEth_;
    }

    function setMaxEthFill(uint256 cap) external {
        maxEthFill = cap;
    }

    function unlock(bytes calldata data) external override returns (bytes memory result) {
        if (_unlocked) revert AlreadyUnlocked();
        _unlocked = true;
        result = IUnlockCallbackV4(msg.sender).unlockCallback(data);
        if (_pendingEthOwed != 0 || _pendingEphOut != 0) revert UnsettledDelta();
        _unlocked = false;
    }

    function swap(PoolKey memory key, SwapParams memory params, bytes calldata)
        external
        override
        returns (int256 delta)
    {
        if (!_unlocked) revert NotUnlocked();
        if (!params.zeroForOne) revert InvalidSwapDirection();
        if (params.amountSpecified >= 0) revert ExactInputOnly();

        uint256 ethIn = uint256(-params.amountSpecified);
        if (maxEthFill != 0 && ethIn > maxEthFill) {
            ethIn = maxEthFill;
        }

        uint256 hookFee = (ethIn * HOOK_FEE_BPS) / BPS_DENOMINATOR;
        uint256 netEth = ethIn - hookFee;
        uint256 ephOut = netEth * ephPerEth;

        totalHookFeesEth += hookFee;
        swapCount += 1;

        _pendingEthOwed += ethIn;
        _pendingEphOut += ephOut;
        _pendingCurrency1 = key.currency1;

        int128 amount0 = -int128(uint128(ethIn));
        int128 amount1 = int128(uint128(ephOut));
        // Pack (amount0 << 128) | (amount1 & mask)
        delta = (int256(amount0) << 128) | int256(uint256(uint128(amount1)));
    }

    function settle() external payable override returns (uint256 paid) {
        if (!_unlocked) revert NotUnlocked();
        paid = msg.value;
        _pendingEthOwed -= paid;
    }

    function take(address currency, address to, uint256 amount) external override {
        if (!_unlocked) revert NotUnlocked();
        require(currency == _pendingCurrency1, "currency mismatch");
        _pendingEphOut -= amount;
        IERC20(currency).safeTransfer(to, amount);
    }
}
