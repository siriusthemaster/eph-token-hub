// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "../interfaces/IERC20.sol";

/// @title SafeTransferLib
/// @notice SafeERC20-style helpers that accept tokens returning no value and reject
///         failed transfers. Assumes standard ERC-20 tokens without transfer fees (such as mainnet $EPH).
library SafeTransferLib {
    error TransferFailed();
    error TransferFromFailed();
    error ApproveFailed();
    error BalanceDeltaMismatch(uint256 expected, uint256 received);

    function safeTransfer(IERC20 token, address to, uint256 amount) internal {
        (bool ok, bytes memory data) =
            address(token).call(abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }

    function safeTransferFrom(IERC20 token, address from, address to, uint256 amount) internal {
        (bool ok, bytes memory data) =
            address(token).call(abi.encodeWithSelector(IERC20.transferFrom.selector, from, to, amount));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFromFailed();
    }

    function safeApprove(IERC20 token, address spender, uint256 amount) internal {
        (bool ok, bytes memory data) =
            address(token).call(abi.encodeWithSelector(IERC20.approve.selector, spender, amount));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert ApproveFailed();
    }

    /// @notice Pulls exactly `amount` tokens from `from`. Reverts on a failed transfer and
    ///         when the balance of this contract does not grow by exactly `amount`
    ///         (fee-on-transfer or rebasing tokens).
    /// @dev Slither reentrancy-balance is a false positive here: strict equality on the delta
    ///      fails closed on any reentrant balance change, and every caller is nonReentrant.
    // slither-disable-start reentrancy-balance
    function pullExact(IERC20 token, address from, uint256 amount) internal {
        uint256 before = token.balanceOf(address(this));
        safeTransferFrom(token, from, address(this), amount);
        uint256 received = token.balanceOf(address(this)) - before;
        if (received != amount) revert BalanceDeltaMismatch(amount, received);
    }
    // slither-disable-end reentrancy-balance
}
