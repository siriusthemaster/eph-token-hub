// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title IPoolManagerV4
/// @notice Minimal Uniswap v4 PoolManager interface for native ETH -> ERC-20 swaps
///         through a fixed PoolKey and hook.
interface IPoolManagerV4 {
    struct PoolKey {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
    }

    struct SwapParams {
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
    }

    function unlock(bytes calldata data) external returns (bytes memory);

    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData)
        external
        returns (int256 delta);

    function settle() external payable returns (uint256 paid);

    function take(address currency, address to, uint256 amount) external;
}

/// @title IUnlockCallbackV4
/// @notice Uniswap v4 unlock callback interface invoked by PoolManager.
interface IUnlockCallbackV4 {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}
