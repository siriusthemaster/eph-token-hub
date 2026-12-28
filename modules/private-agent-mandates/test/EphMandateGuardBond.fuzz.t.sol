// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {B, GuardBondFixture} from "./EphMandateGuardBond.t.sol";
import {EphMandateGuardBond} from "../src/EphMandateGuardBond.sol";

contract GuardBondFuzzTest is GuardBondFixture {
    bytes32 internal constant MID = keccak256("mandate-fuzz");
    bytes32 internal constant ASP = keccak256("asp-fuzz");

    function testFuzz_feeSplitConservesAndKeepsRatio(uint256 fee) public {
        fee = bound(fee, 1, 1_000_000 ether);
        EphMandateGuardBond g = new EphMandateGuardBond(
            B_EPH(), slasher, reserveManager, MIN_BOND, 7 days, 5_000, fee, 1 days
        );
        vm.startPrank(relayer);
        eph.approve(address(g), type(uint256).max);
        g.bond(EphMandateGuardBond.Role.MandateRelayer, MIN_BOND);
        vm.stopPrank();
        vm.startPrank(holder);
        eph.approve(address(g), type(uint256).max);
        g.stake(1 ether);
        vm.stopPrank();
        vm.startPrank(payer);
        eph.approve(address(g), type(uint256).max);
        g.payMandateFee(EphMandateGuardBond.Role.MandateRelayer, relayer, payer);
        vm.stopPrank();
        uint256 op = g.operatorRewards(EphMandateGuardBond.Role.MandateRelayer, relayer);
        uint256 st = g.stakingRewardVault();
        uint256 ins = g.insuranceReserve();
        assertEq(op + st + ins, fee);
        assertEq(op, (fee * 4_000) / 10_000);
        assertEq(ins, (fee * 1_000) / 10_000);
        assertGe(st + 1, (fee * 5_000) / 10_000);
        assertEq(eph.balanceOf(address(g)), g.accountedBalance());
    }

    function B_EPH() internal view returns (IERC20Like) {
        return IERC20Like(address(eph));
    }

    function testFuzz_tierThresholds(uint256 amount) public {
        amount = bound(amount, 1, 500_000 ether);
        vm.prank(holder);
        guard.stake(amount);
        uint256 tier = uint256(guard.tierOf(holder));
        if (amount >= 100_000 ether) assertEq(tier, 3);
        else if (amount >= 10_000 ether) assertEq(tier, 2);
        else if (amount >= 2_000 ether) assertEq(tier, 1);
        else assertEq(tier, 0);
    }

    function testFuzz_slashNeverExceedsCollateral(uint256 bondAmount, uint256 slashBps) public {
        bondAmount = bound(bondAmount, MIN_BOND, 500_000 ether);
        slashBps = bound(slashBps, 1, 10_000);
        EphMandateGuardBond g = new EphMandateGuardBond(
            IERC20Like(address(eph)), slasher, reserveManager, MIN_BOND, 7 days, slashBps, FEE, 1 days
        );
        vm.startPrank(relayer);
        eph.approve(address(g), type(uint256).max);
        g.bond(EphMandateGuardBond.Role.MandateRelayer, bondAmount);
        vm.stopPrank();
        vm.prank(slasher);
        g.slashBySlasher(EphMandateGuardBond.Role.MandateRelayer, relayer, challenger, keccak256("x"));
        uint256 slashed = g.totalSlashed();
        assertLe(slashed, bondAmount);
        assertEq(slashed, (bondAmount * slashBps) / 10_000);
        assertEq(g.pendingWithdrawal(challenger) + g.insuranceReserve(), slashed);
        assertEq(eph.balanceOf(address(g)), g.accountedBalance());
        assertEq(eph.totalSupply(), 6 * 1_000_000 ether);
    }

    function testFuzz_honestRelayNeverSlashed(uint64 epoch) public {
        epoch = uint64(bound(epoch, 1, type(uint64).max));
        _bond(relayer, EphMandateGuardBond.Role.MandateRelayer, 10_000 ether);
        vm.prank(mandateOwner);
        guard.publishMandateState(MID, epoch, false, ASP);
        bytes32 id = _attest(relayerPk, relayer, EphMandateGuardBond.Role.MandateRelayer, MID, epoch, ASP, keccak256("p"));
        vm.prank(challenger);
        vm.expectRevert(EphMandateGuardBond.NoFault.selector);
        guard.challengeAttestation(id);
    }

    function testFuzz_wrongAspRootAlwaysSlashable(bytes32 asp) public {
        vm.assume(asp != ASP);
        _bond(prover, EphMandateGuardBond.Role.PolicyProver, 10_000 ether);
        vm.prank(mandateOwner);
        guard.publishMandateState(MID, 1, false, ASP);
        bytes32 id = _attest(proverPk, prover, EphMandateGuardBond.Role.PolicyProver, MID, 1, asp, keccak256("p"));
        vm.prank(challenger);
        guard.challengeAttestation(id);
        assertEq(guard.totalSlashed(), 5_000 ether);
    }

    function testFuzz_quotaNeverExceedsTier(uint256 stakeAmount, uint8 calls) public {
        stakeAmount = bound(stakeAmount, 1, 200_000 ether);
        _bond(relayer, EphMandateGuardBond.Role.MandateRelayer, MIN_BOND);
        vm.prank(holder);
        guard.stake(stakeAmount);
        uint256 quota = guard.quotaOf(guard.tierOf(holder));
        uint256 free;
        for (uint256 i = 0; i < calls; i++) {
            uint256 before = eph.balanceOf(holder);
            vm.prank(holder);
            guard.payMandateFee(EphMandateGuardBond.Role.MandateRelayer, relayer, holder);
            if (eph.balanceOf(holder) == before) free++;
        }
        assertLe(free, quota);
    }
}

import {IERC20 as IERC20Like} from "../src/EphMandateGuardBond.sol";
