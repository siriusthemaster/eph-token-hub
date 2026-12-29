// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EphLayerBase} from "./EphLayerBase.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IPoolManagerV4} from "../src/interfaces/IPoolManagerV4.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphHolderQuotaOracle} from "../src/EphHolderQuotaOracle.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphV4HookZap} from "../src/EphV4HookZap.sol";
import {MockPoolManagerV4} from "./mocks/MockPoolManagerV4.sol";

/// @title EphHardeningTest
/// @notice Regression tests for every Pass 1 audit finding and Pass 2 hardening fix.
contract EphHardeningTest is EphLayerBase {
    MockPoolManagerV4 internal pm;
    EphV4HookZap internal zap;

    function setUp() public {
        _deployLayer();
        pm = new MockPoolManagerV4(1_000_000);
        eph.transfer(address(pm), 100_000_000 ether);
        IPoolManagerV4.PoolKey memory key = IPoolManagerV4.PoolKey({
            currency0: address(0),
            currency1: address(eph),
            fee: 0,
            tickSpacing: 60,
            hooks: 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc
        });
        zap = new EphV4HookZap(IPoolManagerV4(address(pm)), IERC20(address(eph)), staking, bonds, key);
        vm.prank(governance);
        router.setBuybackZap(address(zap));
    }

    function test_DustStakeCannotCaptureUndistributedRewards() public {
        // 5 ETH arrives before any stake
        vm.prank(governance);
        staking.notifyEthReward{value: 5 ether}();
        assertEq(staking.undistributedEth(), 5 ether);

        // Attacker stakes 1 wei in FLEXIBLE tier to try flash-capturing 5 ETH
        vm.prank(alice);
        uint256 dustPos = staking.stake(1, EphFeeYieldStakingVault.LockTier.FLEXIBLE);

        // Rewards MUST remain undistributed (totalWeight == 1 < MIN_UNDISTRIBUTED_RELEASE_WEIGHT)
        assertEq(staking.undistributedEth(), 5 ether);
        (uint256 attackerEth,) = staking.earned(alice);
        assertEq(attackerEth, 0);

        // Attacker unstakes dust -> still 0 rewards
        vm.prank(alice);
        staking.unstake(dustPos);
        assertEq(staking.undistributedEth(), 5 ether);

        // Legitimate staker stakes 100 EPH -> starts 7-day linear stream cleanly
        vm.prank(bob);
        staking.stake(100 ether, EphFeeYieldStakingVault.LockTier.LOCK_90D);
        assertEq(staking.undistributedEth(), 0);
        (uint256 bobEth0,) = staking.earned(bob);
        assertEq(bobEth0, 0);
        vm.warp(block.timestamp + staking.REWARD_DURATION());
        (uint256 bobEth,) = staking.earned(bob);
        assertApproxEqAbs(bobEth, 5 ether, 1e6);
    }

    function test_FullSlashOfPendingUnbondClearsAvailableAtAndAllowsRebond() public {
        EphOperatorBondRegistry.OperatorRole role = EphOperatorBondRegistry.OperatorRole.RELAYER_8141_7702;
        vm.startPrank(alice);
        bonds.bond(role, 10_000 ether);
        bonds.requestUnbond(role, 10_000 ether);
        vm.stopPrank();

        assertGt(bonds.unbondAvailableAt(alice, uint8(role)), 0);

        vm.prank(governance);
        bonds.slashOperator(alice, role, 10_000, bytes32("evidence"));

        assertEq(bonds.unbondingOf(alice, uint8(role)), 0);
        assertEq(bonds.unbondAvailableAt(alice, uint8(role)), 0);

        // Operator can cleanly re-bond after full slash
        vm.prank(alice);
        bonds.bond(role, 5_000 ether);
        assertTrue(bonds.isActiveOperator(alice, role));
    }

    function test_SlashRejectsZeroAddressOperator() public {
        vm.prank(governance);
        vm.expectRevert(EphOperatorBondRegistry.ZeroAddress.selector);
        bonds.slashOperator(address(0), EphOperatorBondRegistry.OperatorRole.PIR_NODE, 5_000, bytes32("z"));
    }

    function test_FeeRouterReceiveRoutesEthAndBuybackRejectsZeroMinOut() public {
        vm.prank(alice);
        staking.stake(100 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);

        // Plain ETH transfer to router routes via receive() -> _routeEthNonReentrant
        vm.deal(payer, 10 ether);
        vm.prank(payer);
        (bool ok,) = address(router).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(router.totalEthRouted(), 1 ether);

        // Buyback with minEphOut == 0 reverts with ZeroMinOut
        vm.prank(payer);
        vm.expectRevert(EphFeeRouter.ZeroMinOut.selector);
        router.routeEthFeesWithBuyback{value: 0.1 ether}(
            EphFeeRouter.FeeSource.PRIVATE_X402, 0, block.timestamp + 60
        );
    }

    function test_V4HookZapRejectsSpoofedUnlockCallbackFromPoolManager() public {
        // Even if called directly by PoolManager without an active _swapEthToEph, it MUST revert
        vm.prank(address(pm));
        vm.expectRevert(EphV4HookZap.UnlockNotInProgress.selector);
        zap.unlockCallback(abi.encode(uint256(1 ether), uint256(1)));
    }

    function test_InsuranceVaultRejectsZeroValueReceive() public {
        vm.prank(alice);
        vm.expectRevert(EphInsuranceReserveVault.ZeroAmount.selector);
        (bool ok,) = address(insurance).call{value: 0}("");
        ok;
    }

    function test_QuotaOracleTier3ZeroNetFeeAtMaxUint256AndZeroAddressRevert() public {
        vm.expectRevert(EphHolderQuotaOracle.ZeroAddress.selector);
        new EphHolderQuotaOracle(address(0), address(bonds));

        vm.prank(alice);
        staking.stake(100_000 ether, EphFeeYieldStakingVault.LockTier.LOCK_365D);

        (uint256 netFee, uint16 discountBps, uint8 tier) = oracle.quoteFee(alice, type(uint256).max);
        assertEq(tier, 3);
        assertEq(discountBps, 10_000);
        assertEq(netFee, 0);
    }

    function test_ApprovalsAlwaysResetToZeroAfterRoutingSlashingAndZap() public {
        vm.prank(alice);
        staking.stake(1_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);

        // Route EPH fees
        vm.prank(payer);
        router.routeEphFees(1_000 ether, EphFeeRouter.FeeSource.PRIVATE_X402);
        assertEq(eph.allowance(address(router), address(staking)), 0);
        assertEq(eph.allowance(address(router), address(insurance)), 0);

        // Bond + slash
        vm.prank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 5_000 ether);
        vm.prank(governance);
        bonds.slashOperator(alice, EphOperatorBondRegistry.OperatorRole.PIR_NODE, 2_500, bytes32("s"));
        assertEq(eph.allowance(address(bonds), address(insurance)), 0);

        // Zap stake + bond
        vm.deal(bob, 2 ether);
        vm.startPrank(bob);
        zap.zapEthAndStake{value: 0.5 ether}(EphFeeYieldStakingVault.LockTier.LOCK_90D, 1, block.timestamp + 60);
        zap.zapEthAndBond{value: 0.5 ether}(EphOperatorBondRegistry.OperatorRole.XMSS_WITNESS, 1, block.timestamp + 60);
        vm.stopPrank();
        assertEq(eph.allowance(address(zap), address(staking)), 0);
        assertEq(eph.allowance(address(zap), address(bonds)), 0);
    }
}
