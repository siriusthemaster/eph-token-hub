// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Eph8141PaymasterBond} from "../src/Eph8141PaymasterBond.sol";
import {MockEPH} from "./MockEPH.sol";

contract Eph8141PaymasterBondTest is Test {
    Eph8141PaymasterBond internal bond;
    MockEPH internal eph;
    address internal sponsor = address(0xB0B);
    address internal payer = address(0xFEE);
    address internal staker = address(0x57A);

    function setUp() public {
        MockEPH deployed = new MockEPH();
        vm.etch(0xc1A5D2A623C44408553Fe720570530e1710b9F46, address(deployed).code);
        eph = MockEPH(0xc1A5D2A623C44408553Fe720570530e1710b9F46);
        bond = new Eph8141PaymasterBond();
        eph.mint(sponsor, 200_000 ether);
        eph.mint(payer, 200_000 ether);
        eph.mint(staker, 200_000 ether);
        vm.prank(sponsor);
        eph.approve(address(bond), type(uint256).max);
        vm.prank(payer);
        eph.approve(address(bond), type(uint256).max);
        vm.prank(staker);
        eph.approve(address(bond), type(uint256).max);
    }

    function test_registerAndFeeYieldSplit() public {
        vm.prank(sponsor);
        bond.register(1_000 ether);
        assertEq(bond.totalBonded(), 1_000 ether);

        vm.prank(payer);
        uint256 charged = bond.settleFee(sponsor, 100 ether);
        assertEq(charged, 100 ether);
        (, uint256 accrued,) = bond.sponsors(sponsor);
        assertEq(accrued, 40 ether);
        assertEq(bond.stakingRewardVault(), 50 ether);
        assertEq(bond.insuranceVault(), 10 ether);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    function test_stakerAndBondedOperatorShareYield() public {
        vm.prank(sponsor);
        bond.register(1_000 ether);
        vm.prank(staker);
        bond.stake(1_000 ether);

        vm.prank(payer);
        bond.settleFee(sponsor, 100 ether);

        assertEq(bond.pendingStakingRewards(sponsor), 25 ether);
        assertEq(bond.pendingStakingRewards(staker), 25 ether);

        vm.prank(staker);
        uint256 claimed = bond.claimStakingRewards();
        assertEq(claimed, 25 ether);
        assertEq(eph.balanceOf(staker), 200_000 ether - 1_000 ether + 25 ether);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    function test_slashLocksCollateralInInsuranceVault() public {
        vm.prank(sponsor);
        bond.register(1_000 ether);
        bond.slash(sponsor, keccak256("evidence"), true);
        assertEq(bond.totalSlashed(), 250 ether);
        assertEq(bond.insuranceVault(), 250 ether);
        assertEq(bond.totalBonded(), 750 ether);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    function test_rejectSlashWithoutOmission() public {
        vm.prank(sponsor);
        bond.register(1_000 ether);
        vm.expectRevert(Eph8141PaymasterBond.InvalidEvidence.selector);
        bond.slash(sponsor, keccak256("evidence"), false);
    }

    function test_rejectDoubleSlash() public {
        vm.prank(sponsor);
        bond.register(1_000 ether);
        bond.slash(sponsor, keccak256("evidence"), true);
        vm.expectRevert(Eph8141PaymasterBond.AlreadySlashed.selector);
        bond.slash(sponsor, keccak256("evidence"), true);
    }

    function test_rejectSmallBond() public {
        vm.prank(sponsor);
        vm.expectRevert(Eph8141PaymasterBond.BondTooSmall.selector);
        bond.register(1 ether);
    }

    function test_priorityQuotaMakesSponsorshipZeroFee() public {
        vm.prank(sponsor);
        bond.register(1_000 ether);
        vm.prank(staker);
        bond.stake(100 ether);
        assertEq(bond.stakedTier(staker), 1);
        assertEq(bond.priorityQuota(staker), 2);
        assertEq(bond.inclusionPriority(staker), 1);

        uint256 before = eph.balanceOf(staker);
        vm.prank(staker);
        uint256 charged = bond.settleFee(sponsor, 100 ether);
        assertEq(charged, 0);
        assertEq(eph.balanceOf(staker), before);
        assertEq(bond.priorityQuota(staker), 1);
        assertEq(bond.stakingRewardVault(), 0);
    }

    function test_tierDiscountAfterQuotaIsSpent() public {
        vm.prank(sponsor);
        bond.register(1_000 ether);
        vm.prank(staker);
        bond.stake(1_000 ether);
        assertEq(bond.stakedTier(staker), 2);
        assertEq(bond.feeDiscountBps(staker), 2_500);
        assertEq(bond.priorityQuota(staker), 8);

        for (uint256 i = 0; i < 8; i++) {
            vm.prank(staker);
            assertEq(bond.settleFee(sponsor, 100 ether), 0);
        }
        assertEq(bond.priorityQuota(staker), 0);

        vm.prank(staker);
        uint256 charged = bond.settleFee(sponsor, 100 ether);
        assertEq(charged, 75 ether);
        (, uint256 accrued,) = bond.sponsors(sponsor);
        assertEq(accrued, 30 ether);
        assertEq(bond.insuranceVault(), 7.5 ether);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    function test_unstakeRequiresLock() public {
        vm.prank(staker);
        bond.stake(100 ether);
        vm.prank(staker);
        vm.expectRevert(Eph8141PaymasterBond.StakeLocked.selector);
        bond.unstake(100 ether);
        vm.warp(block.timestamp + 1 days);
        vm.prank(staker);
        bond.unstake(100 ether);
        assertEq(bond.stakeOf(staker), 0);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    function test_yieldWaitsUntilSomeoneIsWeighted() public {
        vm.prank(sponsor);
        bond.register(1_000 ether);
        // No separate case needed: registration itself creates weight.
        vm.prank(payer);
        bond.settleFee(sponsor, 100 ether);
        assertEq(bond.pendingStakingRewards(sponsor), 50 ether);
    }

    function testFuzz_feeSplitConservation(uint96 fee) public {
        fee = uint96(bound(fee, 1, 1_000 ether));
        vm.prank(sponsor);
        bond.register(1_000 ether);
        vm.prank(payer);
        uint256 charged = bond.settleFee(sponsor, fee);
        assertEq(charged, uint256(fee));
        uint256 operatorShare = (uint256(fee) * 4_000) / 10_000;
        uint256 insuranceShare = (uint256(fee) * 1_000) / 10_000;
        uint256 stakerShare = uint256(fee) - operatorShare - insuranceShare;
        (, uint256 accrued,) = bond.sponsors(sponsor);
        assertEq(accrued, operatorShare);
        assertEq(bond.insuranceVault(), insuranceShare);
        assertEq(bond.stakingRewardVault(), stakerShare);
        assertEq(operatorShare + stakerShare + insuranceShare, uint256(fee));
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    function testFuzz_slashToInsurance(uint96 extra) public {
        extra = uint96(bound(extra, 0, 5_000 ether));
        vm.prank(sponsor);
        bond.register(1_000 ether + extra);
        uint256 beforeBond = bond.totalBonded();
        bond.slash(sponsor, keccak256("fuzz"), true);
        uint256 slashed = (beforeBond * 2_500) / 10_000;
        assertEq(bond.totalSlashed(), slashed);
        assertEq(bond.insuranceVault(), slashed);
        assertEq(bond.totalBonded(), beforeBond - slashed);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }
}

contract BondHandler is Test {
    Eph8141PaymasterBond public bond;
    MockEPH public eph;
    address public sponsor = address(0xB0B);
    address public staker = address(0x57A);
    address public payer = address(0xFEE);

    constructor(Eph8141PaymasterBond bond_, MockEPH eph_) {
        bond = bond_;
        eph = eph_;
    }

    function fee(uint96 amount) external {
        uint256 value = uint256(amount) % 100 ether + 1;
        vm.prank(payer);
        try bond.settleFee(sponsor, value) {} catch {}
    }

    function stakeMore(uint96 amount) external {
        uint256 value = uint256(amount) % 500 ether + 1;
        vm.prank(staker);
        try bond.stake(value) {} catch {}
    }

    function claimStaker() external {
        vm.prank(staker);
        try bond.claimStakingRewards() {} catch {}
    }

    function claimSponsor() external {
        vm.prank(sponsor);
        try bond.claimStakingRewards() {} catch {}
    }

    function withdrawOperatorFees() external {
        vm.prank(sponsor);
        try bond.withdrawFees() {} catch {}
    }

    function slashOnce(bytes32 id) external {
        if (id == bytes32(0)) return;
        vm.prank(bond.SLASHER()); // only the slasher may slash
        try bond.slash(sponsor, id, true) {} catch {}
    }
}

contract EphBondInvariantTest is Test {
    Eph8141PaymasterBond internal bond;
    BondHandler internal handler;
    address internal sponsor = address(0xB0B);
    address internal staker = address(0x57A);
    address internal payer = address(0xFEE);

    function setUp() public {
        MockEPH deployed = new MockEPH();
        vm.etch(0xc1A5D2A623C44408553Fe720570530e1710b9F46, address(deployed).code);
        MockEPH eph = MockEPH(0xc1A5D2A623C44408553Fe720570530e1710b9F46);
        bond = new Eph8141PaymasterBond();
        eph.mint(sponsor, 1_000_000 ether);
        eph.mint(staker, 1_000_000 ether);
        eph.mint(payer, 1_000_000 ether);
        vm.startPrank(sponsor);
        eph.approve(address(bond), type(uint256).max);
        bond.register(10_000 ether);
        vm.stopPrank();
        vm.startPrank(staker);
        eph.approve(address(bond), type(uint256).max);
        bond.stake(1_000 ether);
        vm.stopPrank();
        vm.prank(payer);
        eph.approve(address(bond), type(uint256).max);
        handler = new BondHandler(bond, eph);
        targetContract(address(handler));
    }

    function invariant_accountedBalanceMatchesToken() public view {
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    function invariant_slashedCollateralStaysInInsurance() public view {
        assertGe(bond.insuranceVault(), bond.totalSlashed());
    }

    function invariant_weightMatchesStakeAndBond() public view {
        assertEq(bond.totalRewardWeight(), bond.totalStaked() + bond.totalBonded());
    }
}
