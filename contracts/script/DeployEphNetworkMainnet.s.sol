// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IPoolManagerV4} from "../src/interfaces/IPoolManagerV4.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphHolderQuotaOracle} from "../src/EphHolderQuotaOracle.sol";
import {EphV4HookZap} from "../src/EphV4HookZap.sol";

/// @title DeployEphNetworkMainnet
/// @notice Pre-mainnet dry-run & verification script for the 6 zero-burn $EPH economic layer contracts
///         against Ethereum mainnet constants ($EPH + live Uniswap v4 PoolManager & 2% hook pool).
/// @dev Strictly for simulation / dry-run until external security audit sign-off (Sayfer).
///      Run simulation (NO broadcast):
///      forge script contracts/script/DeployEphNetworkMainnet.s.sol:DeployEphNetworkMainnet \
///        --fork-url https://eth-mainnet.g.alchemy.com/v2/$ALCHEMY_API_KEY -vv
contract DeployEphNetworkMainnet is Script {
    address public constant MAINNET_EPH = 0xc1A5D2A623C44408553Fe720570530e1710b9F46;
    address public constant MAINNET_POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address public constant MAINNET_HOOK = 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc;
    bytes32 public constant MAINNET_POOL_ID =
        0x5a481d3f91304b0e5b1813983178e65806cbf54832eeba60f13c1d28f019d243;

    uint16 public constant OPERATOR_BPS = 4_000;
    uint16 public constant STAKER_BPS = 5_000;
    uint16 public constant INSURANCE_BPS = 1_000;

    error WrongChain(uint256 chainId);
    error MissingOnChainCode(address target);
    error PoolIdMismatch(bytes32 actual, bytes32 expected);
    error PostDeployCheckFailed(string reason);

    function run() external {
        if (block.chainid != 1) revert WrongChain(block.chainid);
        if (MAINNET_EPH.code.length == 0) revert MissingOnChainCode(MAINNET_EPH);
        if (MAINNET_POOL_MANAGER.code.length == 0) revert MissingOnChainCode(MAINNET_POOL_MANAGER);
        if (MAINNET_HOOK.code.length == 0) revert MissingOnChainCode(MAINNET_HOOK);

        address governance = vm.envOr("EPH_GOVERNANCE", msg.sender);

        IPoolManagerV4.PoolKey memory liveKey = IPoolManagerV4.PoolKey({
            currency0: address(0),
            currency1: MAINNET_EPH,
            fee: 0,
            tickSpacing: 60,
            hooks: MAINNET_HOOK
        });
        bytes32 computedPoolId = keccak256(abi.encode(liveKey));
        if (computedPoolId != MAINNET_POOL_ID) revert PoolIdMismatch(computedPoolId, MAINNET_POOL_ID);

        vm.startBroadcast();

        EphInsuranceReserveVault insurance = new EphInsuranceReserveVault(IERC20(MAINNET_EPH), governance);
        EphFeeYieldStakingVault staking = new EphFeeYieldStakingVault(IERC20(MAINNET_EPH), governance);
        EphOperatorBondRegistry bonds =
            new EphOperatorBondRegistry(IERC20(MAINNET_EPH), address(insurance), governance);
        EphFeeRouter router = new EphFeeRouter(
            IERC20(MAINNET_EPH),
            address(staking),
            address(insurance),
            governance,
            OPERATOR_BPS,
            STAKER_BPS,
            INSURANCE_BPS
        );
        EphHolderQuotaOracle oracle = new EphHolderQuotaOracle(address(staking), address(bonds));
        EphV4HookZap zap = new EphV4HookZap(
            IPoolManagerV4(MAINNET_POOL_MANAGER),
            IERC20(MAINNET_EPH),
            staking,
            bonds,
            liveKey
        );

        // Wire immutable-once links when deployer == governance
        if (governance == msg.sender) {
            insurance.setBondRegistry(address(bonds));
            insurance.setFeeRouter(address(router));
            staking.setFeeRouter(address(router));
            router.setBuybackZap(address(zap));
        }

        vm.stopBroadcast();

        // Post-deploy invariant checks
        if (router.SUPPLY_REDUCTION_BPS() != 0) revert PostDeployCheckFailed("router burn != 0");
        if (zap.SUPPLY_REDUCTION_BPS() != 0) revert PostDeployCheckFailed("zap burn != 0");
        if (zap.poolId() != MAINNET_POOL_ID) revert PostDeployCheckFailed("zap poolId mismatch");
        if (uint256(router.operatorBps()) + router.stakerBps() + router.insuranceBps() != 10_000) {
            revert PostDeployCheckFailed("split != 10000");
        }
        if (governance == msg.sender) {
            if (insurance.bondRegistry() != address(bonds)) revert PostDeployCheckFailed("insurance.bondRegistry");
            if (insurance.feeRouter() != address(router)) revert PostDeployCheckFailed("insurance.feeRouter");
            if (staking.feeRouter() != address(router)) revert PostDeployCheckFailed("staking.feeRouter");
            if (address(router.buybackZap()) != address(zap)) revert PostDeployCheckFailed("router.buybackZap");
        }

        console2.log("=== EPH NETWORK MAINNET DRY-RUN SUMMARY ===");
        console2.log("ChainId:", block.chainid);
        console2.log("Governance:", governance);
        console2.log("EphInsuranceReserveVault:", address(insurance));
        console2.log("EphFeeYieldStakingVault:", address(staking));
        console2.log("EphOperatorBondRegistry:", address(bonds));
        console2.log("EphFeeRouter:", address(router));
        console2.log("EphHolderQuotaOracle:", address(oracle));
        console2.log("EphV4HookZap:", address(zap));
        console2.logBytes32(zap.poolId());
    }
}
