// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {EphLeanPcsAggregatorBond} from "../src/EphLeanPcsAggregatorBond.sol";
import {MockEPH} from "./MockEPH.sol";

contract EphLeanPcsAggregatorBondTest is Test {
    EphLeanPcsAggregatorBond internal bond;
    MockEPH internal eph;
    address internal aggregator = address(0xA66);
    address internal batcher = address(0xBA7);
    address internal payer = address(0xFEE);
    address internal staker = address(0x57A);
    address internal holder = address(0x40D);
    address internal user = address(0x05E);

    function setUp() public {
        MockEPH deployed = new MockEPH();
        vm.etch(0xc1A5D2A623C44408553Fe720570530e1710b9F46, address(deployed).code);
        eph = MockEPH(0xc1A5D2A623C44408553Fe720570530e1710b9F46);
        bond = new EphLeanPcsAggregatorBond();
        address[5] memory users = [aggregator, batcher, payer, staker, user];
        for (uint256 i = 0; i < users.length; i++) {
            eph.mint(users[i], i < 2 ? 600_000 ether : 1_500 ether);
            vm.prank(users[i]);
            eph.approve(address(bond), type(uint256).max);
        }
    }

    /// @dev tiers count stake, bond and unbonding bond only, so holders stake to reach a tier.
    function _mintAndStake(address who, uint256 amount) internal {
        eph.mint(who, amount);
        vm.startPrank(who);
        eph.approve(address(bond), type(uint256).max);
        bond.stake(amount);
        vm.stopPrank();
    }

    function _register(address op, EphLeanPcsAggregatorBond.Role role, uint256 amount) internal {
        vm.prank(op);
        bond.registerOperator(role, amount);
    }

    function test_registerAggregatorAndBatcher() public {
        _register(aggregator, EphLeanPcsAggregatorBond.Role.Aggregator, 1_000 ether);
        _register(batcher, EphLeanPcsAggregatorBond.Role.GasNoteBatcher, 2_000 ether);
        (uint256 b1,,, , EphLeanPcsAggregatorBond.Role r1, bool a1) = bond.operators(aggregator);
        (uint256 b2,,, , EphLeanPcsAggregatorBond.Role r2, bool a2) = bond.operators(batcher);
        assertEq(b1, 1_000 ether);
        assertEq(uint8(r1), uint8(EphLeanPcsAggregatorBond.Role.Aggregator));
        assertTrue(a1);
        assertEq(b2, 2_000 ether);
        assertEq(uint8(r2), uint8(EphLeanPcsAggregatorBond.Role.GasNoteBatcher));
        assertTrue(a2);
        assertEq(bond.totalBonded(), 3_000 ether);
    }

    function test_rejectSmallBondAndNoRole() public {
        vm.prank(aggregator);
        vm.expectRevert(EphLeanPcsAggregatorBond.BondTooSmall.selector);
        bond.registerOperator(EphLeanPcsAggregatorBond.Role.Aggregator, 1 ether);
        vm.prank(aggregator);
        vm.expectRevert(EphLeanPcsAggregatorBond.BadRole.selector);
        bond.registerOperator(EphLeanPcsAggregatorBond.Role.None, 1_000 ether);
    }

    function test_feeSplitIs40Stakers50Operator10Reserve() public {
        _register(aggregator, EphLeanPcsAggregatorBond.Role.Aggregator, 1_000 ether);
        vm.prank(payer);
        uint256 charged = bond.routeFee(aggregator, 100 ether);
        assertEq(charged, 100 ether);
        (, uint256 accrued,,,,) = bond.operators(aggregator);
        assertEq(accrued, 50 ether);
        assertEq(bond.stakingRewardVault(), 40 ether);
        assertEq(bond.insuranceReserve(), 10 ether);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    function test_stakersAndBondedOperatorsShareYield() public {
        _register(aggregator, EphLeanPcsAggregatorBond.Role.Aggregator, 1_000 ether);
        vm.prank(staker);
        bond.stake(1_000 ether);
        vm.prank(payer);
        bond.routeFee(aggregator, 100 ether);
        assertEq(bond.pendingStakingRewards(aggregator), 20 ether);
        assertEq(bond.pendingStakingRewards(staker), 20 ether);
        vm.prank(staker);
        assertEq(bond.claimStakingRewards(), 20 ether);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    function test_slashMovesCollateralToInsuranceReserve() public {
        _register(aggregator, EphLeanPcsAggregatorBond.Role.Aggregator, 1_000 ether);
        bond.slash(aggregator, keccak256("bad-aggregate"), true);
        assertEq(bond.totalSlashed(), 250 ether);
        assertEq(bond.insuranceReserve(), 250 ether);
        assertEq(bond.totalBonded(), 750 ether);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    function test_unbondingBondRemainsSlashable() public {
        _register(batcher, EphLeanPcsAggregatorBond.Role.GasNoteBatcher, 1_000 ether);
        vm.prank(batcher);
        bond.startUnbond();
        bond.slash(batcher, keccak256("mismatch"), true);
        assertEq(bond.totalUnbonding(), 750 ether);
        vm.warp(block.timestamp + 3 days);
        uint256 before = eph.balanceOf(batcher);
        vm.prank(batcher);
        bond.completeUnbond();
        assertEq(eph.balanceOf(batcher) - before, 750 ether);
    }

    function test_rejectSlashWithoutProofAndDoubleSlash() public {
        _register(aggregator, EphLeanPcsAggregatorBond.Role.Aggregator, 1_000 ether);
        vm.expectRevert(EphLeanPcsAggregatorBond.InvalidEvidence.selector);
        bond.slash(aggregator, keccak256("e"), false);
        bond.slash(aggregator, keccak256("e"), true);
        vm.expectRevert(EphLeanPcsAggregatorBond.AlreadySlashed.selector);
        bond.slash(aggregator, keccak256("e"), true);
    }

    function test_quotaOracleFourTiers() public view {
        assertEq(bond.priorityTier(user), 0);
        assertEq(bond.quotaForTier(0), 0);
    }

    function test_holderTiersAt0_2k_10k_100k() public {
        address a = address(0xA1);
        address b = address(0xB2);
        address c = address(0xC3);
        address d = address(0xD4);
        _mintAndStake(b, 2_000 ether);
        _mintAndStake(c, 10_000 ether);
        _mintAndStake(d, 100_000 ether);
        // a live wallet balance does not count
        eph.mint(a, 100_000 ether);
        assertEq(bond.priorityTier(a), 0);
        assertEq(bond.priorityTier(b), 1);
        assertEq(bond.priorityTier(c), 2);
        assertEq(bond.priorityTier(d), 3);
        (uint8 tier, uint256 quota, uint256 discount) = bond.quotaOracle(c);
        assertEq(tier, 2);
        // per-period quota: available at once, no refresh needed, and no refill
        assertEq(quota, 64);
        assertEq(discount, 2_500);
        assertEq(bond.refreshQuota(c), 64);
        (, quota,) = bond.quotaOracle(c);
        assertEq(quota, 64);
    }

    function test_priorityQuotaMakesAggregationFree() public {
        _register(aggregator, EphLeanPcsAggregatorBond.Role.Aggregator, 1_000 ether);
        _mintAndStake(user, 2_000 ether);
        assertEq(bond.priorityQuota(user), 8);
        uint256 before = eph.balanceOf(user);
        vm.prank(user);
        uint256 charged = bond.routeFee(aggregator, 100 ether);
        assertEq(charged, 0);
        assertEq(eph.balanceOf(user), before);
        assertEq(bond.priorityQuota(user), 7);
    }

    function test_tierDiscountAfterQuotaSpent() public {
        _register(aggregator, EphLeanPcsAggregatorBond.Role.Aggregator, 1_000 ether);
        _mintAndStake(user, 10_000 ether);
        for (uint256 i = 0; i < 64; i++) {
            vm.prank(user);
            bond.routeFee(aggregator, 100 ether);
        }
        assertEq(bond.priorityQuota(user), 0);
        vm.prank(user);
        uint256 charged = bond.routeFee(aggregator, 100 ether);
        assertEq(charged, 75 ether);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    function test_insuranceCompensationOnlyAdmin() public {
        _register(aggregator, EphLeanPcsAggregatorBond.Role.Aggregator, 1_000 ether);
        bond.slash(aggregator, keccak256("e"), true);
        vm.prank(payer);
        vm.expectRevert(EphLeanPcsAggregatorBond.NotReserveAdmin.selector);
        bond.compensateFromReserve(payer, 1 ether);
        uint256 before = eph.balanceOf(user);
        bond.compensateFromReserve(user, 100 ether);
        assertEq(eph.balanceOf(user) - before, 100 ether);
        assertEq(bond.insuranceReserve(), 150 ether);
        vm.expectRevert(EphLeanPcsAggregatorBond.CompensationExceedsReserve.selector);
        bond.compensateFromReserve(user, 151 ether);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    function test_operatorWithdrawsFeeShare() public {
        _register(aggregator, EphLeanPcsAggregatorBond.Role.Aggregator, 1_000 ether);
        vm.prank(payer);
        bond.routeFee(aggregator, 100 ether);
        uint256 before = eph.balanceOf(aggregator);
        vm.prank(aggregator);
        bond.withdrawOperatorFees();
        assertEq(eph.balanceOf(aggregator) - before, 50 ether);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    function test_unstakeRespectsLock() public {
        vm.prank(staker);
        bond.stake(500 ether);
        vm.prank(staker);
        vm.expectRevert(EphLeanPcsAggregatorBond.StakeLocked.selector);
        bond.unstake(100 ether);
        vm.warp(block.timestamp + 1 days);
        vm.prank(staker);
        bond.unstake(100 ether);
        assertEq(bond.stakeOf(staker), 400 ether);
    }

    function test_supplyIsPreserved() public {
        uint256 supply = eph.totalSupply();
        _register(aggregator, EphLeanPcsAggregatorBond.Role.Aggregator, 1_000 ether);
        vm.prank(staker);
        bond.stake(1_000 ether);
        vm.prank(payer);
        bond.routeFee(aggregator, 100 ether);
        bond.slash(aggregator, keccak256("e"), true);
        bond.compensateFromReserve(user, 10 ether);
        assertEq(eph.totalSupply(), supply);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    // ---------------- fuzz ----------------

    function testFuzz_feeSplitConservesAndKeepsRatio(uint96 fee) public {
        fee = uint96(bound(fee, 1, 1_500 ether));
        _register(aggregator, EphLeanPcsAggregatorBond.Role.Aggregator, 1_000 ether);
        vm.prank(payer);
        uint256 charged = bond.routeFee(aggregator, fee);
        (, uint256 accrued,,,,) = bond.operators(aggregator);
        uint256 stakers = bond.stakingRewardVault();
        uint256 reserve = bond.insuranceReserve();
        assertEq(charged, fee);
        assertEq(accrued + stakers + reserve, charged);
        assertEq(stakers, (uint256(charged) * 4_000) / 10_000);
        assertEq(reserve, (uint256(charged) * 1_000) / 10_000);
        assertGe(accrued, (uint256(charged) * 5_000) / 10_000);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    function testFuzz_tierThresholds(uint96 holding) public {
        holding = uint96(bound(holding, 0, 1_000_000 ether));
        address who = address(0x1234);
        if (holding != 0) _mintAndStake(who, holding);
        uint8 tier = bond.priorityTier(who);
        if (holding >= 100_000 ether) assertEq(tier, 3);
        else if (holding >= 10_000 ether) assertEq(tier, 2);
        else if (holding >= 2_000 ether) assertEq(tier, 1);
        else assertEq(tier, 0);
    }

    function testFuzz_slashNeverExceedsBond(uint96 amount, uint8 rounds) public {
        amount = uint96(bound(amount, 1_000 ether, 500_000 ether));
        rounds = uint8(bound(rounds, 1, 10));
        _register(aggregator, EphLeanPcsAggregatorBond.Role.Aggregator, amount);
        for (uint256 i = 0; i < rounds; i++) {
            bond.slash(aggregator, keccak256(abi.encode("ev", i)), true);
        }
        (uint256 remaining,,,,,) = bond.operators(aggregator);
        assertLe(remaining, amount);
        assertEq(bond.totalSlashed(), bond.insuranceReserve());
        assertEq(bond.contractBalance(), bond.accountedBalance());
        assertEq(eph.totalSupply(), 1_204_500 ether);
    }
}
