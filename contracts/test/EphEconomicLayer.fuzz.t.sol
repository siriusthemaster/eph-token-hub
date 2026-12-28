// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EphLayerBase} from "./EphLayerBase.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";

contract EphEconomicLayerFuzzTest is EphLayerBase {
    function setUp() public {
        _deployLayer();
    }

    function testFuzz_TierAndDiscountMonotonic(uint256 a, uint256 b) public view {
        a = bound(a, 0, 1_000_000 ether);
        b = bound(b, 0, 1_000_000 ether);
        if (a > b) (a, b) = (b, a);
        uint8 ta = oracle.tierForAmount(a);
        uint8 tb = oracle.tierForAmount(b);
        assertLe(ta, tb);
        assertLe(oracle.discountBpsForTier(ta), oracle.discountBpsForTier(tb));
        assertLe(oracle.pirQuotaForTier(ta), oracle.pirQuotaForTier(tb));
        assertLe(oracle.priorityLaneForTier(ta), oracle.priorityLaneForTier(tb));
    }

    function testFuzz_QuoteFeeNeverExceedsBase(address user, uint256 baseFee) public view {
        baseFee = bound(baseFee, 0, type(uint128).max);
        (uint256 net,,) = oracle.quoteFee(user, baseFee);
        assertLe(net, baseFee);
    }

    function testFuzz_SplitConservesAndZeroSupplyReduction(uint256 amount) public view {
        amount = bound(amount, 0, type(uint128).max);
        (uint256 op, uint256 st, uint256 ins) = router.splitOf(amount);
        assertEq(op + st + ins, amount);
        assertEq(router.SUPPLY_REDUCTION_BPS(), 0);
        assertEq(uint256(router.operatorBps()) + router.stakerBps() + router.insuranceBps(), 10_000);
    }

    function testFuzz_StakeUnstakeReturnsPrincipal(uint256 amount, uint8 tierRaw) public {
        amount = bound(amount, 1, 1_000_000 ether);
        EphFeeYieldStakingVault.LockTier tier = EphFeeYieldStakingVault.LockTier(tierRaw % 3);
        uint256 before = eph.balanceOf(alice);
        vm.prank(alice);
        uint256 id = staking.stake(amount, tier);
        assertEq(before - eph.balanceOf(alice), amount);
        vm.warp(block.timestamp + 365 days);
        vm.prank(alice);
        staking.unstake(id);
        assertEq(eph.balanceOf(alice), before);
        assertEq(staking.totalStaked(), 0);
    }

    function testFuzz_LockEnforced(uint256 elapsed, uint8 tierRaw) public {
        EphFeeYieldStakingVault.LockTier tier = EphFeeYieldStakingVault.LockTier((tierRaw % 2) + 1);
        uint64 duration = staking.tierDuration(tier);
        elapsed = bound(elapsed, 0, duration - 1);
        vm.prank(alice);
        staking.stake(100 ether, tier);
        vm.warp(block.timestamp + elapsed);
        vm.prank(alice);
        vm.expectRevert();
        staking.unstake(0);
    }

    function testFuzz_SlashSendsAllToInsurance(uint256 bondAmount, uint16 bps) public {
        bondAmount = bound(bondAmount, 1 ether, 1_000_000 ether);
        bps = uint16(bound(bps, 1, 10_000));
        vm.prank(alice);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.RELAYER_8141_7702, bondAmount);
        uint256 supply = eph.totalSupply();
        uint256 insBefore = eph.balanceOf(address(insurance));
        vm.prank(governance);
        uint256 slashed = bonds.slashOperator(alice, EphOperatorBondRegistry.OperatorRole.RELAYER_8141_7702, bps, bytes32("f"));
        assertEq(slashed, (bondAmount * bps) / 10_000);
        assertEq(eph.balanceOf(address(insurance)) - insBefore, slashed);
        assertEq(insurance.totalSlashedEPH(), slashed);
        assertEq(bonds.totalBonded(), bondAmount - slashed);
        assertEq(eph.totalSupply(), supply);
        assertEq(eph.balanceOf(address(0)), 0);
        assertEq(eph.balanceOf(address(0xdEaD)), 0);
    }

    function testFuzz_RewardsNeverExceedNotified(uint256 a, uint256 b, uint256 feeEph, uint256 feeEth) public {
        a = bound(a, 1 ether, 1_000_000 ether);
        b = bound(b, 1 ether, 1_000_000 ether);
        feeEph = bound(feeEph, 1, 1_000_000 ether);
        feeEth = bound(feeEth, 1, 100 ether);
        vm.prank(alice);
        staking.stake(a, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        vm.prank(bob);
        staking.stake(b, EphFeeYieldStakingVault.LockTier.LOCK_365D);
        vm.startPrank(payer);
        router.routeEphFees(feeEph, EphFeeRouter.FeeSource.PRIVATE_X402);
        router.routeEthFees{value: feeEth}(EphFeeRouter.FeeSource.PIR_QUERY);
        vm.stopPrank();
        (uint256 ae, uint256 ap) = staking.earned(alice);
        (uint256 be, uint256 bp) = staking.earned(bob);
        assertLe(ap + bp, staking.totalEphRewardsNotified());
        assertLe(ae + be, staking.totalEthRewardsNotified());
    }

    function testFuzz_RouteEphConserves(uint256 fee) public {
        fee = bound(fee, 1, 1_000_000 ether);
        vm.prank(alice);
        staking.stake(1_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        uint256 supply = eph.totalSupply();
        vm.prank(payer);
        router.routeEphFees(fee, EphFeeRouter.FeeSource.STEALTH_SWEEP);
        uint256 held = eph.balanceOf(address(router)) + eph.balanceOf(address(staking)) + eph.balanceOf(address(insurance));
        assertEq(held, fee + 1_000 ether);
        assertEq(eph.totalSupply(), supply);
    }
}
