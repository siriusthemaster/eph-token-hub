// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {EphMandateGuardBond as B, IERC20} from "../src/EphMandateGuardBond.sol";
import {MockEPH} from "./MockEPH.sol";

contract GuardBondFixture is Test {
    MockEPH public eph;
    B public guard;

    address internal slasher = address(0x51);
    address internal reserveManager = address(0x52);
    address internal prover = address(0xA1);
    address internal relayer = address(0xA2);
    address internal holder = address(0xB1);
    address internal payer = address(0xC1);
    address internal challenger = address(0xD1);
    address internal mandateOwner = address(0xE1);

    uint256 internal proverPk = 0xA1A1;
    uint256 internal relayerPk = 0xA2A2;

    uint256 internal constant MIN_BOND = 1_000 ether;
    uint256 internal constant FEE = 100 ether;

    function setUp() public virtual {
        eph = new MockEPH();
        guard = new B(IERC20(address(eph)), slasher, reserveManager, MIN_BOND, 7 days, 5_000, FEE, 1 days);
        prover = vm.addr(proverPk);
        relayer = vm.addr(relayerPk);
        address[6] memory users = [prover, relayer, holder, payer, challenger, mandateOwner];
        for (uint256 i = 0; i < users.length; i++) {
            eph.mint(users[i], 1_000_000 ether);
            vm.prank(users[i]);
            eph.approve(address(guard), type(uint256).max);
        }
    }

    function _bond(address who, B.Role role, uint256 amount) internal {
        vm.prank(who);
        guard.bond(role, amount);
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _attest(uint256 pk, address op, B.Role role, bytes32 mandateId, uint64 epoch, bytes32 aspRoot, bytes32 ref)
        internal
        returns (bytes32 id)
    {
        // the operator signs the state version it relied on (the latest one) and the relay time.
        uint64 v = guard.stateVersion(mandateId);
        uint64 t = uint64(block.timestamp);
        bytes32 d = guard.attestationDigest(op, role, mandateId, epoch, aspRoot, ref, v, t);
        id = guard.attestRelay(op, role, mandateId, epoch, aspRoot, ref, v, t, _sign(pk, d));
    }
}

contract GuardBondTest is GuardBondFixture {
    bytes32 internal constant MID = keccak256("mandate-1");
    bytes32 internal constant ASP = keccak256("asp-root-1");

    function test_constructorRejectsBadParams() public {
        vm.expectRevert(B.ZeroAddress.selector);
        new B(IERC20(address(0)), slasher, reserveManager, 1, 1, 1, 1, 1);
        vm.expectRevert(B.BadParameter.selector);
        new B(IERC20(address(eph)), slasher, reserveManager, 1, 1, 0, 1, 1);
    }

    function test_bondAndBelowMinBond() public {
        vm.prank(relayer);
        vm.expectRevert(B.BelowMinBond.selector);
        guard.bond(B.Role.MandateRelayer, MIN_BOND - 1);
        _bond(relayer, B.Role.MandateRelayer, MIN_BOND);
        assertTrue(guard.bondOf(B.Role.MandateRelayer, relayer) == MIN_BOND);
        assertEq(guard.totalBonded(), MIN_BOND);
    }

    function test_unbondDelayEnforced() public {
        _bond(relayer, B.Role.MandateRelayer, MIN_BOND);
        vm.prank(relayer);
        guard.requestUnbond(B.Role.MandateRelayer);
        vm.prank(relayer);
        vm.expectRevert(B.UnbondLocked.selector);
        guard.withdrawUnbond(B.Role.MandateRelayer, relayer);
        vm.warp(block.timestamp + 7 days);
        vm.prank(relayer);
        guard.withdrawUnbond(B.Role.MandateRelayer, relayer);
        assertEq(eph.balanceOf(address(guard)), 0);
    }

    function test_feeSplitIsFortyFiftyTen() public {
        _bond(relayer, B.Role.MandateRelayer, MIN_BOND);
        vm.prank(holder);
        guard.stake(1_000 ether);
        vm.prank(payer);
        guard.payMandateFee(B.Role.MandateRelayer, relayer, payer);
        assertEq(guard.operatorRewards(B.Role.MandateRelayer, relayer), 40 ether);
        assertEq(guard.stakingRewardVault(), 50 ether);
        assertEq(guard.insuranceReserve(), 10 ether);
        assertEq(guard.totalFees(), FEE);
        assertEq(eph.balanceOf(address(guard)), guard.accountedBalance());
    }

    function test_feeSplitSumsExactlyForOddFee() public {
        B g = new B(IERC20(address(eph)), slasher, reserveManager, MIN_BOND, 7 days, 5_000, 101, 1 days);
        vm.prank(relayer);
        eph.approve(address(g), type(uint256).max);
        vm.prank(relayer);
        g.bond(B.Role.MandateRelayer, MIN_BOND);
        vm.prank(holder);
        eph.approve(address(g), type(uint256).max);
        vm.prank(holder);
        g.stake(1 ether);
        vm.prank(payer);
        eph.approve(address(g), type(uint256).max);
        vm.prank(payer);
        g.payMandateFee(B.Role.MandateRelayer, relayer, payer);
        uint256 op = g.operatorRewards(B.Role.MandateRelayer, relayer);
        assertEq(op + g.stakingRewardVault() + g.insuranceReserve(), 101);
        assertEq(eph.balanceOf(address(g)), g.accountedBalance());
    }

    function test_feeRequiresBondedOperator() public {
        vm.prank(payer);
        vm.expectRevert(B.BelowMinBond.selector);
        guard.payMandateFee(B.Role.MandateRelayer, relayer, payer);
    }

    function test_tiers() public {
        assertEq(uint256(guard.tierOf(holder)), uint256(B.Tier.Standard));
        vm.startPrank(holder);
        guard.stake(2_000 ether);
        assertEq(uint256(guard.tierOf(holder)), uint256(B.Tier.Bronze));
        guard.stake(8_000 ether);
        assertEq(uint256(guard.tierOf(holder)), uint256(B.Tier.Silver));
        guard.stake(90_000 ether);
        assertEq(uint256(guard.tierOf(holder)), uint256(B.Tier.Gold));
        vm.stopPrank();
        assertEq(guard.quotaOf(B.Tier.Standard), 0);
        assertEq(guard.quotaOf(B.Tier.Bronze), 50);
        assertEq(guard.quotaOf(B.Tier.Silver), 200);
        assertEq(guard.quotaOf(B.Tier.Gold), 1_000);
    }

    function test_priorityQuotaSkipsFeeThenCharges() public {
        _bond(relayer, B.Role.MandateRelayer, MIN_BOND);
        vm.prank(holder);
        guard.stake(2_000 ether);
        assertEq(guard.quotaRemaining(holder), 50);
        for (uint256 i = 0; i < 50; i++) {
            vm.prank(holder);
            guard.payMandateFee(B.Role.MandateRelayer, relayer, holder);
        }
        assertEq(guard.quotaRemaining(holder), 0);
        assertEq(guard.totalFees(), 0);
        uint256 before = eph.balanceOf(holder);
        vm.prank(holder);
        guard.payMandateFee(B.Role.MandateRelayer, relayer, holder);
        assertEq(before - eph.balanceOf(holder), FEE);
        // next period restores the quota
        vm.warp(block.timestamp + 1 days);
        assertEq(guard.quotaRemaining(holder), 50);
    }

    function test_standardTierHasNoQuota() public {
        _bond(relayer, B.Role.MandateRelayer, MIN_BOND);
        assertEq(guard.quotaRemaining(payer), 0);
        vm.prank(payer);
        guard.payMandateFee(B.Role.MandateRelayer, relayer, payer);
        assertEq(guard.totalFees(), FEE);
    }

    function test_cannotSpendSomeoneElsesQuota() public {
        _bond(relayer, B.Role.MandateRelayer, MIN_BOND);
        vm.prank(holder);
        guard.stake(100_000 ether);
        vm.prank(payer);
        vm.expectRevert(B.NotHolder.selector);
        guard.payMandateFee(B.Role.MandateRelayer, relayer, holder);
    }

    function test_stakersClaimFeeYield() public {
        _bond(relayer, B.Role.MandateRelayer, MIN_BOND);
        vm.prank(holder);
        guard.stake(1_000 ether);
        vm.prank(payer);
        guard.payMandateFee(B.Role.MandateRelayer, relayer, payer);
        // weight = 1000 bond + 1000 stake, holder gets half of 50
        vm.prank(holder);
        uint256 got = guard.claimRewards(holder);
        assertEq(got, 25 ether);
        vm.prank(relayer);
        uint256 opYield = guard.claimRewards(relayer);
        assertEq(opYield, 25 ether);
        vm.prank(relayer);
        uint256 opFee = guard.claimOperatorRewards(B.Role.MandateRelayer, relayer);
        assertEq(opFee, 40 ether);
        assertEq(eph.balanceOf(address(guard)), guard.accountedBalance());
    }

    function test_attestAndChallengeRevokedEpoch() public {
        _bond(relayer, B.Role.MandateRelayer, 10_000 ether);
        vm.prank(mandateOwner);
        guard.publishMandateState(MID, 2, true, ASP);
        bytes32 id = _attest(relayerPk, relayer, B.Role.MandateRelayer, MID, 1, ASP, keccak256("p1"));
        vm.prank(challenger);
        guard.challengeAttestation(id);
        // 50% of 10,000 = 5,000 slashed; half to challenger, half to insurance
        assertEq(guard.bondOf(B.Role.MandateRelayer, relayer), 5_000 ether);
        assertEq(guard.pendingWithdrawal(challenger), 2_500 ether);
        assertEq(guard.insuranceReserve(), 2_500 ether);
    }

    function test_doubleChallengeRejected() public {
        _bond(relayer, B.Role.MandateRelayer, 10_000 ether);
        vm.prank(mandateOwner);
        guard.publishMandateState(MID, 2, true, ASP);
        bytes32 id = _attest(relayerPk, relayer, B.Role.MandateRelayer, MID, 1, ASP, keccak256("p1"));
        vm.startPrank(challenger);
        guard.challengeAttestation(id);
        vm.expectRevert(B.AlreadyChallenged.selector);
        guard.challengeAttestation(id);
        vm.stopPrank();
    }

    function test_challengeStaleEpochAfterRotation() public {
        _bond(prover, B.Role.PolicyProver, 10_000 ether);
        vm.startPrank(mandateOwner);
        guard.publishMandateState(MID, 1, false, ASP);
        guard.publishMandateState(MID, 2, false, ASP);
        vm.stopPrank();
        bytes32 id = _attest(proverPk, prover, B.Role.PolicyProver, MID, 1, ASP, keccak256("p1"));
        vm.prank(challenger);
        guard.challengeAttestation(id);
        assertEq(guard.bondOf(B.Role.PolicyProver, prover), 5_000 ether);
    }

    function test_challengeInvalidAspRoot() public {
        _bond(prover, B.Role.PolicyProver, 10_000 ether);
        vm.prank(mandateOwner);
        guard.publishMandateState(MID, 1, false, ASP);
        bytes32 id = _attest(proverPk, prover, B.Role.PolicyProver, MID, 1, keccak256("stale-asp"), keccak256("p1"));
        vm.prank(challenger);
        guard.challengeAttestation(id);
        assertEq(guard.totalSlashed(), 5_000 ether);
    }

    function test_honestAttestationCannotBeChallenged() public {
        _bond(relayer, B.Role.MandateRelayer, 10_000 ether);
        vm.prank(mandateOwner);
        guard.publishMandateState(MID, 1, false, ASP);
        bytes32 id = _attest(relayerPk, relayer, B.Role.MandateRelayer, MID, 1, ASP, keccak256("p1"));
        vm.prank(challenger);
        vm.expectRevert(B.NoFault.selector);
        guard.challengeAttestation(id);
        assertEq(guard.bondOf(B.Role.MandateRelayer, relayer), 10_000 ether);
    }

    function test_forgedAttestationRejected() public {
        uint64 t = uint64(block.timestamp);
        bytes32 d = guard.attestationDigest(relayer, B.Role.MandateRelayer, MID, 1, ASP, keccak256("p1"), 0, t);
        bytes memory bad = _sign(proverPk, d);
        vm.expectRevert(B.BadSignature.selector);
        guard.attestRelay(relayer, B.Role.MandateRelayer, MID, 1, ASP, keccak256("p1"), 0, t, bad);
    }

    function test_slashHitsUnbondingCollateral() public {
        _bond(relayer, B.Role.MandateRelayer, 10_000 ether);
        vm.prank(relayer);
        guard.requestUnbond(B.Role.MandateRelayer);
        vm.prank(mandateOwner);
        guard.publishMandateState(MID, 1, true, ASP);
        bytes32 id = _attest(relayerPk, relayer, B.Role.MandateRelayer, MID, 1, ASP, keccak256("p1"));
        vm.prank(challenger);
        guard.challengeAttestation(id);
        (uint256 amount,) = guard.unbondOf(B.Role.MandateRelayer, relayer);
        assertEq(amount, 5_000 ether);
    }

    function test_onlyMandateOwnerPublishes() public {
        vm.prank(mandateOwner);
        guard.publishMandateState(MID, 1, false, ASP);
        vm.prank(challenger);
        vm.expectRevert(B.NotMandateOwner.selector);
        guard.publishMandateState(MID, 2, false, ASP);
        vm.prank(mandateOwner);
        vm.expectRevert(B.EpochWentBackwards.selector);
        guard.publishMandateState(MID, 0, false, ASP);
    }

    function test_slasherPathAndAccess() public {
        _bond(relayer, B.Role.MandateRelayer, 10_000 ether);
        vm.expectRevert(B.NotSlasher.selector);
        guard.slashBySlasher(B.Role.MandateRelayer, relayer, challenger, keccak256("x"));
        vm.prank(slasher);
        guard.slashBySlasher(B.Role.MandateRelayer, relayer, challenger, keccak256("x"));
        assertEq(guard.totalSlashed(), 5_000 ether);
    }

    function test_insurancePayout() public {
        _bond(relayer, B.Role.MandateRelayer, 10_000 ether);
        vm.prank(slasher);
        guard.slashBySlasher(B.Role.MandateRelayer, relayer, challenger, keccak256("x"));
        vm.expectRevert(B.NotReserveManager.selector);
        guard.payInsurance(holder, 1 ether);
        vm.prank(reserveManager);
        vm.expectRevert(B.InsufficientReserve.selector);
        guard.payInsurance(holder, 2_501 ether);
        vm.prank(reserveManager);
        guard.payInsurance(holder, 2_500 ether);
        assertEq(eph.balanceOf(holder), 1_000_000 ether + 2_500 ether);
        assertEq(guard.insuranceReserve(), 0);
        assertEq(eph.balanceOf(address(guard)), guard.accountedBalance());
    }

    function test_challengerWithdraws() public {
        _bond(relayer, B.Role.MandateRelayer, 10_000 ether);
        vm.prank(slasher);
        guard.slashBySlasher(B.Role.MandateRelayer, relayer, challenger, keccak256("x"));
        vm.prank(challenger);
        uint256 got = guard.withdraw(challenger);
        assertEq(got, 2_500 ether);
        vm.prank(challenger);
        vm.expectRevert(B.NothingToClaim.selector);
        guard.withdraw(challenger);
    }

    function test_stakeUnbond() public {
        vm.startPrank(holder);
        guard.stake(5_000 ether);
        guard.requestStakeUnbond();
        vm.expectRevert(B.UnbondLocked.selector);
        guard.withdrawStakeUnbond(holder);
        vm.warp(block.timestamp + 7 days);
        guard.withdrawStakeUnbond(holder);
        vm.expectRevert(B.NoUnbond.selector);
        guard.withdrawStakeUnbond(holder);
        vm.stopPrank();
        assertEq(eph.balanceOf(address(guard)), 0);
    }

    function test_supplyIsPreserved() public {
        uint256 supply = eph.totalSupply();
        _bond(relayer, B.Role.MandateRelayer, 10_000 ether);
        vm.prank(holder);
        guard.stake(10_000 ether);
        vm.prank(payer);
        guard.payMandateFee(B.Role.MandateRelayer, relayer, payer);
        vm.prank(slasher);
        guard.slashBySlasher(B.Role.MandateRelayer, relayer, challenger, keccak256("x"));
        assertEq(eph.totalSupply(), supply);
    }
}
