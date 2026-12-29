// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EphLayerBase} from "./EphLayerBase.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IPoolManagerV4} from "../src/interfaces/IPoolManagerV4.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphV4HookZap} from "../src/EphV4HookZap.sol";
import {MockPoolManagerV4} from "./mocks/MockPoolManagerV4.sol";

/// @notice Focused hot-path gas benchmark tests for core economic layer and v4 hook zap.
contract EphGasTest is EphLayerBase {
    MockPoolManagerV4 internal pm;
    EphV4HookZap internal zap;

    function setUp() public {
        _deployLayer();
        pm = new MockPoolManagerV4(10_000_000);
        eph.transfer(address(pm), 500_000_000 ether);
        IPoolManagerV4.PoolKey memory key = IPoolManagerV4.PoolKey({
            currency0: address(0),
            currency1: address(eph),
            fee: 0,
            tickSpacing: 60,
            hooks: 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc
        });
        zap = new EphV4HookZap(IPoolManagerV4(address(pm)), IERC20(address(eph)), staking, bonds, key);
    }

    function test_gas_stake() public {
        vm.prank(alice);
        staking.stake(10_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
    }

    function test_gas_unstake() public {
        vm.startPrank(alice);
        uint256 id = staking.stake(10_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        staking.unstake(id);
        vm.stopPrank();
    }

    function test_gas_bond() public {
        vm.prank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 5_000 ether);
    }

    function test_gas_slash() public {
        vm.prank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 5_000 ether);
        vm.prank(governance);
        bonds.slashOperator(alice, EphOperatorBondRegistry.OperatorRole.PIR_NODE, 2_500, keccak256("evidence"));
    }

    function test_gas_feeDistribution() public {
        vm.prank(alice);
        staking.stake(10_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        vm.prank(payer);
        router.routeEphFees(1_000 ether, EphFeeRouter.FeeSource.PRIVATE_X402);
    }

    function test_gas_zapEthToEph() public {
        vm.prank(payer);
        zap.swapEthForEph{value: 1 ether}(1, block.timestamp + 60, payer);
    }

    function test_gas_zapEthToStake() public {
        vm.prank(payer);
        zap.zapEthAndStake{value: 1 ether}(EphFeeYieldStakingVault.LockTier.FLEXIBLE, 1, block.timestamp + 60);
    }

    function test_gas_zapEthToBond() public {
        vm.prank(payer);
        zap.zapEthAndBond{value: 1 ether}(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 1, block.timestamp + 60);
    }
}
