// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EphLayerBase} from "./EphLayerBase.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";

contract EphEconomicLayerUnitTest is EphLayerBase {
    function setUp() public {
        _deployLayer();
    }

    // ------------------------------------------------------------- staking

    function test_StakeFlexibleAndWeights() public {
        vm.prank(alice);
        uint256 id0 = staking.stake(1_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        vm.prank(alice);
        uint256 id1 = staking.stake(1_000 ether, EphFeeYieldStakingVault.LockTier.LOCK_90D);
        vm.prank(alice);
        uint256 id2 = staking.stake(1_000 ether, EphFeeYieldStakingVault.LockTier.LOCK_365D);
        (, uint256 w0,,,,) = staking.positionAt(alice, id0);
        (, uint256 w1,, uint64 unlock1,,) = staking.positionAt(alice, id1);
        (, uint256 w2,, uint64 unlock2,,) = staking.positionAt(alice, id2);
        assertEq(w0, 1_000 ether);
        assertEq(w1, 1_500 ether);
        assertEq(w2, 2_000 ether);
        assertEq(unlock1, block.timestamp + 90 days);
        assertEq(unlock2, block.timestamp + 365 days);
        assertEq(staking.totalStakedOf(alice), 3_000 ether);
        assertEq(staking.totalWeight(), 4_500 ether);
    }

    function test_StakeZeroReverts() public {
        vm.prank(alice);
        vm.expectRevert(EphFeeYieldStakingVault.ZeroAmount.selector);
        staking.stake(0, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
    }

    function test_UnstakeBeforeLockReverts() public {
        vm.prank(alice);
        staking.stake(1_000 ether, EphFeeYieldStakingVault.LockTier.LOCK_90D);
        vm.prank(alice);
        vm.expectRevert();
        staking.unstake(0);
        vm.warp(block.timestamp + 90 days);
        vm.prank(alice);
        uint256 amount = staking.unstake(0);
        assertEq(amount, 1_000 ether);
        assertEq(staking.totalStakedOf(alice), 0);
    }

    function test_UnstakeTwiceReverts() public {
        vm.prank(alice);
        staking.stake(10 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        vm.startPrank(alice);
        staking.unstake(0);
        vm.expectRevert(EphFeeYieldStakingVault.PositionClosed.selector);
        staking.unstake(0);
        vm.stopPrank();
    }

    function test_DualRewardsSplitByWeight() public {
        vm.prank(alice);
        staking.stake(1_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE); // weight 1000
        vm.prank(bob);
        staking.stake(1_000 ether, EphFeeYieldStakingVault.LockTier.LOCK_365D); // weight 2000

        vm.prank(payer);
        eph.approve(address(router), type(uint256).max);
        vm.prank(payer);
        router.routeEphFees(3_000 ether, EphFeeRouter.FeeSource.PIR_QUERY); // 50% = 1500 to stakers
        vm.prank(payer);
        router.routeEthFees{value: 3 ether}(EphFeeRouter.FeeSource.STEALTH_SWEEP); // 1.5 ETH to stakers
        (uint256 aEth0, uint256 aEph0) = staking.earned(alice);
        assertEq(aEth0 + aEph0, 0, "nothing is paid in the notify block");
        vm.warp(block.timestamp + staking.REWARD_DURATION()); // rewards stream over 7 days

        (uint256 aEth, uint256 aEph) = staking.earned(alice);
        (uint256 bEth, uint256 bEph) = staking.earned(bob);
        assertApproxEqAbs(aEph, 500 ether, 1e6);
        assertApproxEqAbs(bEph, 1_000 ether, 1e6);
        assertApproxEqAbs(aEth, 0.5 ether, 1e6);
        assertApproxEqAbs(bEth, 1 ether, 1e6);

        uint256 ephBefore = eph.balanceOf(alice);
        uint256 ethBefore = alice.balance;
        vm.prank(alice);
        staking.claimRewards();
        assertApproxEqAbs(eph.balanceOf(alice) - ephBefore, 500 ether, 1e6);
        assertApproxEqAbs(alice.balance - ethBefore, 0.5 ether, 1e6);
        (aEth, aEph) = staking.earned(alice);
        assertEq(aEth, 0);
        assertEq(aEph, 0);
    }

    function test_ClaimNothingReverts() public {
        vm.prank(alice);
        vm.expectRevert(EphFeeYieldStakingVault.ZeroAmount.selector);
        staking.claimRewards();
    }

    /// rewards that arrive before any stake are streamed to the stakers that then stay,
    /// not paid in one block to whoever stakes first.
    function test_RewardsBeforeAnyStakeGoToFirstStaker() public {
        vm.prank(governance);
        staking.notifyEthReward{value: 1 ether}();
        assertEq(staking.undistributedEth(), 1 ether);
        vm.prank(alice);
        staking.stake(100 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        assertEq(staking.undistributedEth(), 0);
        (uint256 ethReward,) = staking.earned(alice);
        assertEq(ethReward, 0);
        vm.warp(block.timestamp + staking.REWARD_DURATION()); // rewards stream over 7 days
        (ethReward,) = staking.earned(alice);
        assertApproxEqAbs(ethReward, 1 ether, 1e6);
    }

    function test_NotifyEphRewardOnlyRouterOrGovernance() public {
        vm.prank(alice);
        vm.expectRevert(EphFeeYieldStakingVault.NotRewardNotifier.selector);
        staking.notifyEphReward(1 ether);
    }

    // --------------------------------------------------------------- bonds

    function test_BondActivatesOperatorAtMinimum() public {
        vm.prank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 4_999 ether);
        assertFalse(bonds.isActiveOperator(alice, EphOperatorBondRegistry.OperatorRole.PIR_NODE));
        vm.prank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 1 ether);
        assertTrue(bonds.isActiveOperator(alice, EphOperatorBondRegistry.OperatorRole.PIR_NODE));
        assertEq(bonds.totalBondedOf(alice), 5_000 ether);
    }

    function test_DefaultMinimumBonds() public view {
        assertEq(bonds.minBondOf(0), 5_000 ether);
        assertEq(bonds.minBondOf(1), 5_000 ether);
        assertEq(bonds.minBondOf(2), 10_000 ether);
        assertEq(bonds.minBondOf(3), 5_000 ether);
        assertEq(bonds.minBondOf(4), 5_000 ether);
    }

    function test_UnbondSevenDayPeriod() public {
        vm.startPrank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.XMSS_WITNESS, 5_000 ether);
        bonds.requestUnbond(EphOperatorBondRegistry.OperatorRole.XMSS_WITNESS, 5_000 ether);
        assertFalse(bonds.isActiveOperator(alice, EphOperatorBondRegistry.OperatorRole.XMSS_WITNESS));
        vm.expectRevert();
        bonds.completeUnbond(EphOperatorBondRegistry.OperatorRole.XMSS_WITNESS);
        vm.stopPrank();
        vm.warp(block.timestamp + 7 days);
        uint256 before = eph.balanceOf(alice);
        vm.prank(alice);
        bonds.completeUnbond(EphOperatorBondRegistry.OperatorRole.XMSS_WITNESS);
        assertEq(eph.balanceOf(alice) - before, 5_000 ether);
        assertEq(bonds.totalBondedOf(alice), 0);
    }

    function test_SlashRoutesFullAmountToInsurance() public {
        vm.prank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.ZK_PROVER_ASP, 10_000 ether);
        uint256 supplyBefore = eph.totalSupply();
        vm.prank(governance);
        uint256 slashed = bonds.slashOperator(alice, EphOperatorBondRegistry.OperatorRole.ZK_PROVER_ASP, 2_500, keccak256("evidence"));
        assertEq(slashed, 2_500 ether);
        assertEq(insurance.totalSlashedEPH(), 2_500 ether);
        assertEq(eph.balanceOf(address(insurance)), 2_500 ether);
        assertEq(bonds.activeBondOf(alice, 2), 7_500 ether);
        assertFalse(bonds.isActiveOperator(alice, EphOperatorBondRegistry.OperatorRole.ZK_PROVER_ASP));
        assertEq(eph.totalSupply(), supplyBefore);
    }

    function test_SlashHitsPendingUnbond() public {
        vm.startPrank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 5_000 ether);
        bonds.requestUnbond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 5_000 ether);
        vm.stopPrank();
        vm.prank(governance);
        bonds.slashOperator(alice, EphOperatorBondRegistry.OperatorRole.PIR_NODE, 10_000, bytes32("x"));
        assertEq(bonds.unbondingOf(alice, 1), 0);
        assertEq(insurance.totalSlashedEPH(), 5_000 ether);
    }

    function test_SlashOnlySlasher() public {
        vm.prank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 5_000 ether);
        vm.prank(bob);
        vm.expectRevert(EphOperatorBondRegistry.NotSlasher.selector);
        bonds.slashOperator(alice, EphOperatorBondRegistry.OperatorRole.PIR_NODE, 100, bytes32(0));
    }

    function test_DepositSlashedOnlyRegistry() public {
        vm.prank(alice);
        vm.expectRevert(EphInsuranceReserveVault.NotBondRegistry.selector);
        insurance.depositSlashed(1 ether, bytes32(0));
    }

    // -------------------------------------------------------------- router

    function test_RouterSplitEph405010() public {
        vm.prank(alice);
        staking.stake(1_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        vm.prank(payer);
        router.routeEphFees(10_000 ether, EphFeeRouter.FeeSource.INNOCENCE_PROOF);
        assertEq(router.operatorPoolEph(), 4_000 ether);
        vm.warp(block.timestamp + staking.REWARD_DURATION()); // rewards stream over 7 days
        (, uint256 ephReward) = staking.earned(alice);
        assertApproxEqAbs(ephReward, 5_000 ether, 1e6);
        assertEq(insurance.totalFeeReserveEPH(), 1_000 ether);
        assertEq(router.SUPPLY_REDUCTION_BPS(), 0);
    }

    function test_RouterSplitEth() public {
        vm.prank(alice);
        staking.stake(1_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        vm.prank(payer);
        router.routeEthFees{value: 10 ether}(EphFeeRouter.FeeSource.STEALTH_SWEEP);
        assertEq(router.operatorPoolEth(), 4 ether);
        vm.warp(block.timestamp + staking.REWARD_DURATION()); // rewards stream over 7 days
        (uint256 ethReward,) = staking.earned(alice);
        assertApproxEqAbs(ethReward, 5 ether, 1e6);
        assertEq(address(insurance).balance, 1 ether);
        assertEq(insurance.totalEthReserve(), 1 ether);
    }

    function test_RouterRejectsBadSplit() public {
        vm.expectRevert(abi.encodeWithSelector(EphFeeRouter.SplitMustEqualDenominator.selector, 9_999));
        new EphFeeRouter(IERC20(address(eph)), address(staking), address(insurance), governance, 4_000, 5_000, 999);
    }

    function test_RouterDustGoesToInsurance() public view {
        (uint256 op, uint256 st, uint256 ins) = router.splitOf(7);
        assertEq(op + st + ins, 7);
        assertEq(op, 2);
        assertEq(st, 3);
        assertEq(ins, 2);
    }

    // -------------------------------------------------------------- oracle

    function test_TiersAndDiscounts() public {
        (uint256 net, uint16 d, uint8 t) = oracle.quoteFee(alice, 1 ether);
        assertEq(t, 0);
        assertEq(d, 0);
        assertEq(net, 1 ether);

        vm.prank(alice);
        staking.stake(2_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        (net, d, t) = oracle.quoteFee(alice, 1 ether);
        assertEq(t, 0, "FLEXIBLE stake has a 7 day tier warm-up");
        vm.warp(block.timestamp + staking.TIER_WARMUP());
        (net, d, t) = oracle.quoteFee(alice, 1 ether);
        assertEq(t, 1);
        assertEq(d, 2_500);
        assertEq(net, 0.75 ether);

        vm.prank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 8_000 ether);
        (net, d, t) = oracle.quoteFee(alice, 1 ether);
        assertEq(t, 2);
        assertEq(d, 6_000);
        assertEq(net, 0.4 ether);

        vm.prank(alice);
        staking.stake(90_000 ether, EphFeeYieldStakingVault.LockTier.LOCK_365D);
        (net, d, t) = oracle.quoteFee(alice, 1 ether);
        assertEq(t, 3);
        assertEq(d, 10_000);
        assertEq(net, 0);

        (uint8 tier, uint256 pir, uint16 disc, uint8 lane, uint256 score) = oracle.getQuota(alice);
        assertEq(tier, 3);
        assertEq(pir, 50_000);
        assertEq(disc, 10_000);
        assertEq(lane, 3);
        assertEq(score, 100_000 ether);
    }

    function test_QuotaDefaults() public view {
        (uint8 tier, uint256 pir,, uint8 lane,) = oracle.getQuota(bob);
        assertEq(tier, 0);
        assertEq(pir, 50);
        assertEq(lane, 0);
    }

    // ----------------------------------------------------------- insurance

    function test_ClaimTimelockAndCap() public {
        vm.prank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 100_000 ether);
        vm.prank(governance);
        bonds.slashOperator(alice, EphOperatorBondRegistry.OperatorRole.PIR_NODE, 10_000, bytes32("grief"));
        // vault holds 100,000 EPH, cap is 10%
        vm.prank(governance);
        uint256 big = insurance.queueClaim(carol, 10_001 ether, false, bytes32("c1"));
        vm.prank(governance);
        uint256 ok = insurance.queueClaim(carol, 10_000 ether, false, bytes32("c2"));

        vm.prank(governance);
        vm.expectRevert();
        insurance.executeClaim(ok);

        vm.warp(block.timestamp + 2 days);
        vm.prank(governance);
        vm.expectRevert();
        insurance.executeClaim(big);

        vm.prank(governance);
        insurance.executeClaim(ok);
        assertEq(eph.balanceOf(carol), 10_010_000 ether);
        assertEq(insurance.totalClaimsPaid(), 10_000 ether);
    }

    function test_ClaimOnlyGuardian() public {
        vm.prank(alice);
        vm.expectRevert(EphInsuranceReserveVault.NotGuardianOrGovernance.selector);
        insurance.queueClaim(alice, 1, false, bytes32(0));
    }

    function test_CancelledClaimCannotExecute() public {
        vm.prank(governance);
        uint256 id = insurance.queueClaim(carol, 1 ether, false, bytes32(0));
        vm.prank(governance);
        insurance.cancelClaim(id);
        vm.warp(block.timestamp + 3 days);
        vm.prank(governance);
        vm.expectRevert(EphInsuranceReserveVault.ClaimClosed.selector);
        insurance.executeClaim(id);
    }

    function test_ZeroSupplyReductionAddressesEmpty() public view {
        assertEq(eph.balanceOf(address(0)), 0);
        assertEq(eph.balanceOf(address(0xdEaD)), 0);
    }
}
