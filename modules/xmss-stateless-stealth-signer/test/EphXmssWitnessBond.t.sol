// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {EphXmssWitnessBond} from "../src/EphXmssWitnessBond.sol";
import {MockEPH} from "./MockEPH.sol";

contract EphXmssWitnessBondTest is Test {
    MockEPH token;
    EphXmssWitnessBond bond;

    uint256 constant W1_PK = 0xA11CE;
    uint256 constant W2_PK = 0xB0B;
    address w1;
    address w2;
    address holder = address(0xBEEF);
    address reporter = address(0xD00D);

    function setUp() public {
        token = new MockEPH();
        bond = new EphXmssWitnessBond(address(token), 1_000 ether, 7 days, 10_000);
        w1 = vm.addr(W1_PK);
        w2 = vm.addr(W2_PK);
        for (uint256 i = 0; i < 4; i++) {
            address a = [w1, w2, holder, reporter][i];
            token.mint(a, 1_000_000 ether);
            vm.prank(a);
            token.approve(address(bond), type(uint256).max);
        }
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _bondWitness(address w, uint256 amount) internal {
        vm.prank(w);
        bond.bond(amount);
    }

    function test_constructorStoresTokenAndRejectsZero() public {
        assertEq(address(bond.token()), address(token));
        vm.expectRevert(EphXmssWitnessBond.ZeroAddress.selector);
        new EphXmssWitnessBond(address(0), 1, 1, 1);
    }

    function test_feeSplit_40_50_10() public {
        _bondWitness(w1, 5_000 ether);
        vm.prank(holder);
        uint256 charged = bond.payAttestationFee(1_000 ether);
        assertEq(charged, 1_000 ether);
        assertEq(bond.activeWitnessPool(), 400 ether);
        assertEq(bond.stakingRewardVault(), 500 ether);
        assertEq(bond.insuranceVault(), 100 ether);
        assertEq(bond.activeWitnessPool() + bond.stakingRewardVault() + bond.insuranceVault(), charged);
        assertEq(token.balanceOf(address(bond)), bond.accounted());
    }

    function test_tiersPriorityAndRebates() public {
        _bondWitness(w1, 5_000 ether);
        vm.startPrank(holder);
        bond.stake(2_000 ether);
        assertEq(bond.tierOf(holder), 1);
        assertEq(bond.rebateBps(holder), 1_000);
        assertEq(bond.priorityQuota(holder), 2);
        bond.stake(8_000 ether);
        assertEq(bond.tierOf(holder), 2);
        assertEq(bond.priorityQuota(holder), 5);
        bond.stake(90_000 ether);
        assertEq(bond.tierOf(holder), 3);
        assertEq(bond.rebateBps(holder), 5_000);
        assertEq(bond.priorityQuota(holder), 10);

        for (uint256 i = 0; i < 10; i++) {
            assertEq(bond.payAttestationFee(100 ether), 0);
        }
        assertEq(bond.priorityQuota(holder), 0);
        // tier 3 rebate 50%
        assertEq(bond.payAttestationFee(100 ether), 50 ether);
        vm.stopPrank();
    }

    function test_witnessShareDistributionAndClaim() public {
        _bondWitness(w1, 5_000 ether);
        _bondWitness(w2, 5_000 ether);
        vm.prank(holder);
        bond.payAttestationFee(1_000 ether);
        address[] memory ws = new address[](2);
        ws[0] = w1;
        ws[1] = w2;
        bond.distributeWitnessPool(ws);
        assertEq(bond.witnessClaimable(w1), 200 ether);
        vm.prank(w1);
        bond.claimWitnessShare();
        assertEq(token.balanceOf(w1), 1_000_000 ether - 5_000 ether + 200 ether);
        assertEq(token.balanceOf(address(bond)), bond.accounted());
    }

    function test_attestAndSlashEquivocation_50_50() public {
        _bondWitness(w1, 10_000 ether);
        bytes32 keyId = keccak256("key");
        bytes32 dA = keccak256("digest A");
        bytes32 dB = keccak256("digest B");
        bytes memory sA = _sign(W1_PK, bond.attestationDigest(keyId, 0, 7, dA));
        bytes memory sB = _sign(W1_PK, bond.attestationDigest(keyId, 0, 7, dB));
        vm.prank(w1);
        bond.attestLeaf(keyId, 0, 7, dA, sA);
        (bytes32 stored,,,) = bond.attestationOf(keyId, 0, 7, w1);
        assertEq(stored, dA);

        uint256 supplyBefore = token.totalSupply();
        vm.prank(reporter);
        uint256 slashed = bond.slashEquivocation(w1, keyId, 0, 7, dA, sA, dB, sB);
        assertEq(slashed, 10_000 ether);
        assertEq(bond.bondOf(w1), 0);
        assertEq(bond.pendingWithdrawal(reporter), 5_000 ether);
        assertEq(bond.insuranceVault(), 5_000 ether);
        assertTrue(bond.slashedWitness(w1));
        assertFalse(bond.activeWitness(w1));
        assertEq(token.totalSupply(), supplyBefore);

        vm.prank(reporter);
        bond.withdrawPending();
        assertEq(token.balanceOf(address(bond)), bond.accounted());
        assertEq(token.totalSupply(), supplyBefore);
    }

    function test_slashRejectsSameDigestAndForeignSigner() public {
        _bondWitness(w1, 10_000 ether);
        bytes32 keyId = keccak256("key");
        bytes32 dA = keccak256("A");
        bytes32 dB = keccak256("B");
        bytes memory sA = _sign(W1_PK, bond.attestationDigest(keyId, 0, 1, dA));
        bytes memory sB2 = _sign(W2_PK, bond.attestationDigest(keyId, 0, 1, dB));
        vm.expectRevert(EphXmssWitnessBond.NoConflict.selector);
        bond.slashEquivocation(w1, keyId, 0, 1, dA, sA, dA, sA);
        vm.expectRevert(EphXmssWitnessBond.BadSignature.selector);
        bond.slashEquivocation(w1, keyId, 0, 1, dA, sA, dB, sB2);
    }

    function test_slashCoversUnbondingCollateral() public {
        _bondWitness(w1, 10_000 ether);
        vm.prank(w1);
        bond.startUnbond(10_000 ether);
        assertEq(bond.bondOf(w1), 0);
        bytes32 keyId = keccak256("key");
        bytes32 dA = keccak256("A");
        bytes32 dB = keccak256("B");
        bytes memory sA = _sign(W1_PK, bond.attestationDigest(keyId, 1, 3, dA));
        bytes memory sB = _sign(W1_PK, bond.attestationDigest(keyId, 1, 3, dB));
        bond.slashEquivocation(w1, keyId, 1, 3, dA, sA, dB, sB);
        (uint256 amt,) = bond.unbondOf(w1);
        assertEq(amt, 0);
        assertEq(bond.totalSlashed(), 10_000 ether);
        assertEq(token.balanceOf(address(bond)), bond.accounted());
    }

    function test_unbondDelayEnforced() public {
        _bondWitness(w1, 2_000 ether);
        vm.startPrank(w1);
        bond.startUnbond(2_000 ether);
        vm.expectRevert(EphXmssWitnessBond.TooEarly.selector);
        bond.withdrawUnbond();
        vm.warp(block.timestamp + 7 days);
        bond.withdrawUnbond();
        vm.stopPrank();
        assertEq(token.balanceOf(w1), 1_000_000 ether);
    }

    function test_stakerYieldClaim() public {
        _bondWitness(w1, 5_000 ether);
        vm.prank(reporter);
        bond.payAttestationFee(1_000 ether);
        vm.startPrank(holder);
        bond.stake(10_000 ether);
        uint256 y = bond.claimStakerYield();
        vm.stopPrank();
        assertEq(y, 500 ether);
        assertEq(token.balanceOf(address(bond)), bond.accounted());
    }

    // ---------------- fuzz ----------------

    function testFuzz_feeSplitConserves(uint96 fee) public {
        fee = uint96(bound(fee, 1, 500_000 ether));
        _bondWitness(w1, 5_000 ether);
        vm.prank(holder);
        uint256 charged = bond.payAttestationFee(fee);
        assertEq(charged, fee);
        assertEq(bond.activeWitnessPool() + bond.stakingRewardVault() + bond.insuranceVault(), charged);
        assertEq(bond.activeWitnessPool(), (uint256(fee) * 4_000) / 10_000);
        assertEq(bond.insuranceVault(), (uint256(fee) * 1_000) / 10_000);
        assertEq(token.balanceOf(address(bond)), bond.accounted());
    }

    function testFuzz_slashingConservesAndKeepsSupply(uint96 amount, uint16 slashBps) public {
        amount = uint96(bound(amount, 1_000 ether, 500_000 ether));
        slashBps = uint16(bound(slashBps, 1, 10_000));
        EphXmssWitnessBond b = new EphXmssWitnessBond(address(token), 1_000 ether, 1 days, slashBps);
        vm.prank(w1);
        token.approve(address(b), type(uint256).max);
        vm.prank(w1);
        b.bond(amount);
        bytes32 keyId = keccak256("k");
        bytes32 dA = keccak256("A");
        bytes32 dB = keccak256("B");
        bytes memory sA = _sign(W1_PK, b.attestationDigest(keyId, 0, 9, dA));
        bytes memory sB = _sign(W1_PK, b.attestationDigest(keyId, 0, 9, dB));
        uint256 supply = token.totalSupply();
        vm.prank(reporter);
        uint256 slashed = b.slashEquivocation(w1, keyId, 0, 9, dA, sA, dB, sB);
        assertEq(b.totalSlashedToReporters() + b.totalSlashedToInsurance(), slashed);
        assertEq(b.bondOf(w1) + slashed, amount);
        assertEq(token.balanceOf(address(b)), b.accounted());
        assertEq(token.totalSupply(), supply);
    }

    function testFuzz_tierMonotonic(uint96 a, uint96 b) public {
        a = uint96(bound(a, 1, 200_000 ether));
        b = uint96(bound(b, 1, 200_000 ether));
        vm.startPrank(holder);
        bond.stake(a);
        uint256 t1 = bond.tierOf(holder);
        bond.stake(b);
        uint256 t2 = bond.tierOf(holder);
        vm.stopPrank();
        assertGe(t2, t1);
    }
}

contract WitnessHandler is Test {
    EphXmssWitnessBond public bond;
    MockEPH public token;
    address[3] public actors;
    uint256[3] public pks;
    uint256 public immutable supply;

    constructor(EphXmssWitnessBond bond_, MockEPH token_, address[3] memory actors_, uint256[3] memory pks_) {
        bond = bond_;
        token = token_;
        actors = actors_;
        pks = pks_;
        supply = token_.totalSupply();
    }

    function _a(uint256 i) internal view returns (address) {
        return actors[i % 3];
    }

    function bondWitness(uint256 who, uint96 amount) external {
        amount = uint96(bound(amount, 1, 50_000 ether));
        address a = _a(who);
        if (bond.slashedWitness(a)) return;
        vm.prank(a);
        try bond.bond(amount) {} catch {}
    }

    function stake(uint256 who, uint96 amount) external {
        amount = uint96(bound(amount, 1, 150_000 ether));
        vm.prank(_a(who));
        try bond.stake(amount) {} catch {}
    }

    function payFee(uint256 who, uint96 fee) external {
        fee = uint96(bound(fee, 1, 10_000 ether));
        vm.prank(_a(who));
        try bond.payAttestationFee(fee) {} catch {}
    }

    function startUnbond(uint256 who, uint96 amount) external {
        amount = uint96(bound(amount, 1, 50_000 ether));
        vm.prank(_a(who));
        try bond.startUnbond(amount) {} catch {}
    }

    function withdrawUnbond(uint256 who) external {
        vm.warp(block.timestamp + 8 days);
        vm.prank(_a(who));
        try bond.withdrawUnbond() {} catch {}
    }

    function distribute(uint256 who) external {
        address[] memory ws = new address[](1);
        ws[0] = _a(who);
        try bond.distributeWitnessPool(ws) {} catch {}
    }

    function claimWitness(uint256 who) external {
        vm.prank(_a(who));
        try bond.claimWitnessShare() {} catch {}
    }

    function claimYield(uint256 who) external {
        vm.prank(_a(who));
        try bond.claimStakerYield() {} catch {}
    }

    function equivocate(uint256 who, uint64 leaf, address reporter) external {
        uint256 i = who % 3;
        address w = actors[i];
        bytes32 keyId = keccak256("inv-key");
        bytes32 dA = keccak256(abi.encode("A", leaf));
        bytes32 dB = keccak256(abi.encode("B", leaf));
        (uint8 v1, bytes32 r1, bytes32 s1) = vm.sign(pks[i], bond.attestationDigest(keyId, 0, leaf, dA));
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(pks[i], bond.attestationDigest(keyId, 0, leaf, dB));
        vm.prank(reporter == address(0) ? address(0xD00D1) : reporter);
        try bond.slashEquivocation(w, keyId, 0, leaf, dA, abi.encodePacked(r1, s1, v1), dB, abi.encodePacked(r2, s2, v2)) {}
        catch {}
    }

    function withdrawPending(address who) external {
        vm.prank(who);
        try bond.withdrawPending() {} catch {}
    }
}

contract EphXmssWitnessBondInvariantTest is StdInvariant, Test {
    MockEPH token;
    EphXmssWitnessBond bond;
    WitnessHandler handler;
    uint256 supply;

    function setUp() public {
        token = new MockEPH();
        bond = new EphXmssWitnessBond(address(token), 1_000 ether, 7 days, 5_000);
        uint256[3] memory pks = [uint256(0xA11CE), uint256(0xB0B), uint256(0xCA11)];
        address[3] memory actors;
        for (uint256 i = 0; i < 3; i++) {
            actors[i] = vm.addr(pks[i]);
            token.mint(actors[i], 1_000_000 ether);
            vm.prank(actors[i]);
            token.approve(address(bond), type(uint256).max);
        }
        supply = token.totalSupply();
        handler = new WitnessHandler(bond, token, actors, pks);
        targetContract(address(handler));
    }

    /// Token balance held by the bond contract equals the sum of all internal buckets.
    function invariant_balanceConservation() public view {
        assertEq(token.balanceOf(address(bond)), bond.accounted());
    }

    /// Total supply never changes: no balance is ever removed from circulation by the bond contract.
    function invariant_totalSupplyConstant() public view {
        assertEq(token.totalSupply(), supply);
    }

    /// Every slashed unit is credited to a reporter or to insurance.
    function invariant_slashingConservation() public view {
        assertEq(bond.totalSlashedToReporters() + bond.totalSlashedToInsurance(), bond.totalSlashed());
    }

    /// Fee buckets never exceed fees settled.
    function invariant_feeBucketsBounded() public view {
        assertLe(
            bond.activeWitnessPool() + bond.totalWitnessClaimable() + bond.stakingRewardVault(),
            bond.totalFeesSettled() + bond.insuranceVault()
        );
    }
}
