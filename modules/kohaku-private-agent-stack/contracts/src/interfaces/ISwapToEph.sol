// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title ISwapToEph
/// @notice Hook that converts a fee paid in another asset (native ETH or an ERC-20 such as USDC)
///         into $EPH, so agents and end users can pay fees in the asset they already hold while
///         the protocol acquires $EPH under the hood.
/// @dev The hub transfers amountIn of assetIn to the hook before calling (native ETH is sent as
///      msg.value with assetIn == address(0)). The hook must deliver $EPH to msg.sender (the hub).
///      The hub measures the $EPH balance delta itself and enforces minEphOut, so a faulty or
///      malicious hook can only cause a revert, never a mis-accounting.
///      The hook must not trust amountIn: it must measure its own assetIn balance delta (or
///      msg.value) and only pay out against what it actually received. The hub rejects EOAs and
///      EIP-7702 delegated EOAs as assetIn, but an arbitrary ERC-20 can still misreport transfers;
///      a production hook should also allowlist the assets it accepts.
interface ISwapToEph {
    function swapToEph(address assetIn, uint256 amountIn, uint256 minEphOut) external payable returns (uint256 ephOut);
}
