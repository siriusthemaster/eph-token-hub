// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {EphMandateGuardBond as B, IERC20} from "../../src/EphMandateGuardBond.sol";
import {MockEPH} from "../MockEPH.sol";
import {GuardBondFixture} from "../EphMandateGuardBond.t.sol";

contract GuardHandler is GuardBondFixture {
    uint256 public ghostIn;
    uint256 public ghostOut;
    bytes32[] public ids;
    uint256 public refCounter;

    address[3] internal actors;

    constructor() {
        super.setUp();
        actors = [holder, payer, challenger];
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function stake(uint256 seed, uint256 amount) external {
        address a = _actor(seed);
        amount = bound(amount, 1, 150_000 ether);
        { (uint256 ua,) = guard.stakeUnbondOf(a); if (ua != 0) return; }
        vm.prank(a);
        try guard.stake(amount) {
            ghostIn += amount;
        } catch {}
    }

    function bondRelayer(uint256 amount) external {
        amount = bound(amount, MIN_BOND, 50_000 ether);
        { (uint256 ub,) = guard.unbondOf(B.Role.MandateRelayer, relayer); if (ub != 0) return; }
        vm.prank(relayer);
        try guard.bond(B.Role.MandateRelayer, amount) {
            ghostIn += amount;
        } catch {}
    }

    function payFee(uint256 seed) external {
        address a = _actor(seed);
        if (guard.bondOf(B.Role.MandateRelayer, relayer) < MIN_BOND) return;
        uint256 before = eph.balanceOf(a);
        vm.prank(a);
        try guard.payMandateFee(B.Role.MandateRelayer, relayer, a) {
            ghostIn += before - eph.balanceOf(a);
        } catch {}
    }

    function claim(uint256 seed) external {
        address a = _actor(seed);
        vm.prank(a);
        try guard.claimRewards(a) returns (uint256 got) {
            ghostOut += got;
        } catch {}
        vm.prank(relayer);
        try guard.claimRewards(relayer) returns (uint256 got2) {
            ghostOut += got2;
        } catch {}
        vm.prank(relayer);
        try guard.claimOperatorRewards(B.Role.MandateRelayer, relayer) returns (uint256 got3) {
            ghostOut += got3;
        } catch {}
    }

    function publishAndAttest(bool revoked, bytes32 asp) external {
        vm.prank(mandateOwner);
        try guard.publishMandateState(keccak256("m"), 1, revoked, ASP_ROOT) {} catch {}
        refCounter++;
        uint64 sv = guard.stateVersion(keccak256("m"));
        uint64 t = uint64(block.timestamp);
        bytes32 d = guard.attestationDigest(
            relayer, B.Role.MandateRelayer, keccak256("m"), 1, asp, bytes32(refCounter), sv, t
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(relayerPk, d);
        try guard.attestRelay(
            relayer, B.Role.MandateRelayer, keccak256("m"), 1, asp, bytes32(refCounter), sv, t, abi.encodePacked(r, s, v)
        ) returns (bytes32 id) {
            ids.push(id);
        } catch {}
    }

    bytes32 internal constant ASP_ROOT = keccak256("asp");

    function challenge(uint256 seed) external {
        if (ids.length == 0) return;
        vm.prank(challenger);
        try guard.challengeAttestation(ids[seed % ids.length]) {} catch {}
    }

    function withdrawPending() external {
        vm.prank(challenger);
        try guard.withdraw(challenger) returns (uint256 got) {
            ghostOut += got;
        } catch {}
    }

    function unbondStake(uint256 seed) external {
        address a = _actor(seed);
        vm.prank(a);
        try guard.requestStakeUnbond() {} catch {}
    }

    function withdrawStake(uint256 seed) external {
        address a = _actor(seed);
        vm.warp(block.timestamp + 7 days);
        vm.prank(a);
        try guard.withdrawStakeUnbond(a) {
            // amount withdrawn equals the recorded unbond; read balance delta instead
        } catch {}
    }

    function payInsurance(uint256 amount) external {
        uint256 reserve = guard.insuranceReserve();
        if (reserve == 0) return;
        amount = bound(amount, 1, reserve);
        vm.prank(reserveManager);
        try guard.payInsurance(holder, amount) {
            ghostOut += amount;
        } catch {}
    }

    function idCount() external view returns (uint256) {
        return ids.length;
    }
}

contract GuardInvariantTest is StdInvariant, Test {
    GuardHandler internal h;
    B internal guard;
    MockEPH internal eph;
    uint256 internal supply;

    function setUp() public {
        h = new GuardHandler();
        guard = h.guard();
        eph = h.eph();
        supply = eph.totalSupply();
        targetContract(address(h));
        bytes4[] memory s = new bytes4[](11);
        s[0] = GuardHandler.stake.selector;
        s[1] = GuardHandler.bondRelayer.selector;
        s[2] = GuardHandler.payFee.selector;
        s[3] = GuardHandler.claim.selector;
        s[4] = GuardHandler.publishAndAttest.selector;
        s[5] = GuardHandler.challenge.selector;
        s[6] = GuardHandler.withdrawPending.selector;
        s[7] = GuardHandler.unbondStake.selector;
        s[8] = GuardHandler.withdrawStake.selector;
        s[9] = GuardHandler.payInsurance.selector;
        s[10] = GuardHandler.idCount.selector;
        targetSelector(FuzzSelector({addr: address(h), selectors: s}));
    }

    /// the contract balance always equals the sum of all internal accounts
    function invariant_balanceEqualsAccounting() public view {
        assertEq(eph.balanceOf(address(guard)), guard.accountedBalance());
    }

    /// no operation changes total supply
    function invariant_supplyPreserved() public view {
        assertEq(eph.totalSupply(), supply);
    }

    /// fee split constants add to 100%
    function invariant_feeSplitIsWhole() public view {
        assertEq(guard.OPERATOR_FEE_BPS() + guard.STAKER_FEE_BPS() + guard.INSURANCE_FEE_BPS(), 10_000);
    }
}
