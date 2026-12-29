// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EphLayerBase} from "./EphLayerBase.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IPoolManagerV4} from "../src/interfaces/IPoolManagerV4.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphV4HookZap} from "../src/EphV4HookZap.sol";
import {MockPoolManagerV4} from "./mocks/MockPoolManagerV4.sol";

/// @notice Boundary and edge-case tests across staking, bonds, insurance reserve and zap.
contract EphEdgeCasesTest is EphLayerBase {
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

    function test_donationBeforeFirstStakeDoesNotInflateOrCapture() public {
        uint256 supplyBefore = eph.totalSupply();
        vm.prank(payer);
        eph.transfer(address(staking), 50_000 ether);

        vm.prank(alice);
        uint256 id = staking.stake(10 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        vm.warp(block.timestamp + staking.REWARD_DURATION());
        (uint256 ethOwed, uint256 ephOwed) = staking.earned(alice);
        assertEq(ethOwed, 0);
        assertEq(ephOwed, 0);

        vm.prank(alice);
        assertEq(staking.unstake(id), 10 ether);
        assertEq(eph.totalSupply(), supplyBefore);
    }

    function test_maxUintAmountsRevertWithoutStateChange() public {
        vm.prank(alice);
        vm.expectRevert();
        staking.stake(type(uint256).max, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        vm.prank(alice);
        vm.expectRevert(EphFeeYieldStakingVault.AmountTooLarge.selector);
        staking.stake(uint256(type(uint128).max) + 1, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        assertEq(staking.totalStaked(), 0);

        vm.prank(alice);
        vm.expectRevert();
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, type(uint256).max);
        assertEq(bonds.totalBonded(), 0);
    }

    function test_repeatedSlashNeverExceedsPostedAndEndsEmpty() public {
        vm.prank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 10_000 ether);

        uint256 totalSlashed;
        for (uint256 i = 0; i < 4; i++) {
            vm.prank(governance);
            uint256 s = bonds.slashOperator(
                alice, EphOperatorBondRegistry.OperatorRole.PIR_NODE, 10_000, keccak256(abi.encode(i))
            );
            totalSlashed += s;
            if (bonds.totalBondedOf(alice) == 0) break;
        }
        assertEq(totalSlashed, 10_000 ether);
        assertEq(bonds.totalBondedOf(alice), 0);
        assertEq(bonds.totalBonded(), 0);
    }

    function test_slashDuringUnbondingTakesPendingAndClearsTimestampOnFullSlash() public {
        vm.prank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 5_000 ether);
        vm.prank(alice);
        bonds.requestUnbond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 5_000 ether);

        vm.prank(governance);
        uint256 s = bonds.slashOperator(
            alice, EphOperatorBondRegistry.OperatorRole.PIR_NODE, 10_000, keccak256("unbond-slash")
        );
        assertEq(s, 5_000 ether);
        assertEq(bonds.unbondingOf(alice, uint8(EphOperatorBondRegistry.OperatorRole.PIR_NODE)), 0);
        assertEq(bonds.unbondAvailableAt(alice, uint8(EphOperatorBondRegistry.OperatorRole.PIR_NODE)), 0);
    }

    function test_unstakeDuringLockRevertsThenSucceedsAtUnlock() public {
        vm.prank(alice);
        uint256 id = staking.stake(100 ether, EphFeeYieldStakingVault.LockTier.LOCK_90D);
        uint64 expectedUnlock = uint64(block.timestamp) + staking.LOCK_90D_DURATION();

        vm.warp(expectedUnlock - 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(EphFeeYieldStakingVault.LockNotExpired.selector, expectedUnlock));
        staking.unstake(id);

        vm.warp(expectedUnlock);
        vm.prank(alice);
        assertEq(staking.unstake(id), 100 ether);
    }

    function test_unbondCooldownBlocksEarlyComplete() public {
        vm.prank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 5_000 ether);
        vm.prank(alice);
        bonds.requestUnbond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 5_000 ether);

        vm.warp(block.timestamp + bonds.UNBONDING_PERIOD() - 1);
        vm.prank(alice);
        vm.expectRevert();
        bonds.completeUnbond(EphOperatorBondRegistry.OperatorRole.PIR_NODE);

        vm.warp(block.timestamp + 1);
        vm.prank(alice);
        assertEq(bonds.completeUnbond(EphOperatorBondRegistry.OperatorRole.PIR_NODE), 5_000 ether);
    }

    function test_reserveClaimCapsAndTimelock() public {
        vm.prank(payer);
        router.routeEphFees(100_000 ether, EphFeeRouter.FeeSource.PRIVATE_X402);
        uint256 cap = insurance.claimCap(false);
        assertEq(cap, 1_000 ether); // 10% of 10,000 EPH

        vm.prank(governance);
        uint256 overId = insurance.queueClaim(bob, cap + 1, false, keccak256("over-cap"));

        vm.prank(governance);
        uint256 cid = insurance.queueClaim(bob, cap, false, keccak256("at-cap"));

        uint256 readyAt = block.timestamp + insurance.CLAIM_DELAY();
        vm.warp(readyAt - 1);
        vm.prank(governance);
        vm.expectRevert();
        insurance.executeClaim(cid);

        vm.warp(readyAt);
        vm.prank(governance);
        vm.expectRevert();
        insurance.executeClaim(overId);

        vm.prank(governance);
        insurance.executeClaim(cid);
        assertEq(insurance.claimCap(false), 0);
    }

    function test_zapSwapRecipientDistinctFromPayer() public {
        uint256 bobBefore = eph.balanceOf(bob);
        vm.prank(payer);
        (uint256 out,) = zap.swapEthForEph{value: 0.5 ether}(1, block.timestamp + 60, bob);
        assertEq(eph.balanceOf(bob) - bobBefore, out);
        assertEq(eph.balanceOf(address(zap)), 0);
        assertEq(address(zap).balance, 0);
    }
}
