// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// Security regression tests for the 5 core economic layer contracts.
// Author: Sirius (@siriusthemaster)
// Each test asserts safe behaviour for a core security invariant. The file only uses the
// pre-fix ABI directly; functions added by the fixes are reached through low-level calls, so
// the same file compiles against the pre-fix sources (3f22742) and every test fails there.

import {EphLayerBase} from "./EphLayerBase.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";

/// @dev ERC-20 that takes a 1% transfer fee (moved to a sink, nothing removed from supply).
contract FeeOnTransferTokenMock {
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    address public constant SINK = address(0xFEE);

    function mint(address to, uint256 a) external {
        totalSupply += a;
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        _move(msg.sender, to, a);
        return true;
    }

    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        _move(f, to, a);
        return true;
    }

    function _move(address f, address to, uint256 a) internal {
        uint256 fee = a / 100;
        balanceOf[f] -= a;
        balanceOf[to] += a - fee;
        balanceOf[SINK] += fee;
    }
}

/// @dev Staker contract without receive(): can only get its rewards out through claimRewardsTo.
contract NoReceiveStakerMock {
    function approve(IERC20 t, address s) external {
        t.approve(s, type(uint256).max);
    }

    function stake(EphFeeYieldStakingVault v, uint256 a) external returns (uint256) {
        return v.stake(a, EphFeeYieldStakingVault.LockTier.LOCK_90D);
    }

    function claimTo(address v, address to) external returns (bool ok) {
        (ok,) = v.call(abi.encodeWithSignature("claimRewardsTo(address)", to));
    }
}

/// @dev Fake insurance sink that re-enters the router's receive() with the ETH it gets.
contract ReenteringSinkMock {
    address payable public router;
    bool public reentered;
    bool public reentryOk;

    function setRouter(address payable r) external {
        router = r;
    }

    receive() external payable {
        if (!reentered && router != address(0)) {
            reentered = true;
            (reentryOk,) = router.call{value: msg.value}("");
            if (!reentryOk) revert("reentry blocked");
        }
    }
}

contract EphSecurityRegressionTest is EphLayerBase {
    address internal attacker = address(0xBAD);
    address internal dave = address(0xDA);
    address internal newGov = address(0x6E6);

    function setUp() public {
        _deployLayer();
        eph.transfer(attacker, 50_000_000 ether);
        vm.deal(attacker, 1 ether);
        vm.prank(attacker);
        eph.approve(address(staking), type(uint256).max);
    }

    function _call(address who, address target, bytes memory data) internal returns (bool ok) {
        vm.prank(who);
        (ok,) = target.call(data);
    }

    function _tryClaim(address who) internal returns (uint256 eth, uint256 ephAmt) {
        vm.prank(who);
        try staking.claimRewards() returns (uint256 a, uint256 b) {
            return (a, b);
        } catch {
            return (0, 0);
        }
    }

    // -------------------------------------------------------------------------
    /// A one-block FLEXIBLE stake around an ETH fee notification earns nothing; the locker gets it all.
    function test_security_streaming_jitStakeAroundEthFeeEarnsNothing() public {
        vm.prank(alice);
        staking.stake(10_000 ether, EphFeeYieldStakingVault.LockTier.LOCK_365D);
        vm.prank(attacker);
        uint256 pid = staking.stake(1_000_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        vm.prank(payer);
        router.routeEthFees{value: 10 ether}(EphFeeRouter.FeeSource.STEALTH_SWEEP);

        uint256 before = attacker.balance;
        _tryClaim(attacker);
        vm.prank(attacker);
        staking.unstake(pid);
        assertEq(attacker.balance - before, 0, "JIT staker must earn nothing in the same block");

        vm.warp(block.timestamp + 7 days);
        (uint256 aliceEth,) = staking.earned(alice);
        assertApproxEqAbs(aliceEth, 5 ether, 1e6, "the locker receives the whole stream");
    }

    /// Same for the $EPH path that a v4 fee hook uses.
    function test_security_streaming_jitStakeAroundEphHookFeeEarnsNothing() public {
        vm.prank(alice);
        staking.stake(10_000 ether, EphFeeYieldStakingVault.LockTier.LOCK_365D);
        vm.prank(bob);
        uint256 pos = staking.stake(1_000_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        vm.prank(payer);
        router.routeEphFees(10_000 ether, EphFeeRouter.FeeSource.STEALTH_SWEEP); // 5,000 to stakers
        (, uint256 bobEph) = _tryClaim(bob);
        vm.prank(bob);
        staking.unstake(pos);
        assertEq(bobEph, 0, "JIT staker took a share of a lump-sum hook fee");
        vm.warp(block.timestamp + 7 days);
        (, uint256 aliceEph) = staking.earned(alice);
        assertApproxEqAbs(aliceEph, 5_000 ether, 1e6);
    }

    /// Time-weighted fairness: an attacker that stays 1 hour of the 7 day stream gets about 1/168
    /// of its weight share, never the lump sum.
    function test_security_streaming_shortStakeEarnsOnlyItsTimeSlice() public {
        vm.prank(alice);
        staking.stake(10_000 ether, EphFeeYieldStakingVault.LockTier.LOCK_365D); // weight 20,000
        vm.prank(attacker);
        staking.stake(1_000_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE); // weight 1,000,000
        vm.prank(payer);
        router.routeEthFees{value: 10 ether}(EphFeeRouter.FeeSource.STEALTH_SWEEP);
        vm.warp(block.timestamp + 1 hours);
        (uint256 got,) = _tryClaim(attacker);
        // 5 ETH * (1/168) * (1,000,000 / 1,020,000) = 0.02918 ETH
        assertLt(got, 0.03 ether);
        assertGt(got, 0.029 ether);
    }

    // -------------------------------------------------------------------------
    /// The backlog accumulated with no stakers is not captured by a 1 wei first staker in one block.
    function test_security_backlog_firstStakerDoesNotCaptureBacklog() public {
        vm.prank(payer);
        router.routeEthFees{value: 10 ether}(EphFeeRouter.FeeSource.PIR_QUERY);
        uint256 before = attacker.balance;
        vm.prank(attacker);
        uint256 pid = staking.stake(1, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        _tryClaim(attacker);
        vm.prank(attacker);
        staking.unstake(pid);
        assertEq(attacker.balance - before, 0, "1 wei first staker took the backlog");
        // the backlog is still owed to future stakers, not lost
        assertEq(staking.reservedEthRewards(), 5 ether);
        vm.prank(alice);
        staking.stake(1_000 ether, EphFeeYieldStakingVault.LockTier.LOCK_90D);
        vm.warp(block.timestamp + 7 days);
        (uint256 aliceEth,) = staking.earned(alice);
        assertApproxEqAbs(aliceEth, 5 ether, 1e6);
    }

    // -------------------------------------------------------------------------
    /// A FLEXIBLE stake gives no tier in the block it is made, so one balance cannot be
    /// flash-staked or recycled across addresses; locked stake counts at once.
    function test_security_warmup_noFlashTierFromFlexibleStake() public {
        vm.startPrank(attacker);
        uint256 pid = staking.stake(100_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        (uint256 netFee,, uint8 tier) = oracle.quoteFee(attacker, 1 ether);
        staking.unstake(pid);
        vm.stopPrank();
        assertEq(tier, 0, "flash FLEXIBLE stake gave a tier");
        assertEq(netFee, 1 ether);

        vm.prank(alice);
        staking.stake(100_000 ether, EphFeeYieldStakingVault.LockTier.LOCK_90D);
        assertEq(oracle.tierOf(alice), 3, "locked stake counts at once");
    }

    /// FLEXIBLE stake counts after the 7 day warm-up and stops counting when withdrawn.
    function test_security_warmup_flexibleCountsAfterWarmup() public {
        vm.prank(bob);
        uint256 pid = staking.stake(10_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        assertEq(oracle.tierOf(bob), 0);
        vm.warp(block.timestamp + 7 days);
        assertEq(oracle.tierOf(bob), 2);
        vm.prank(bob);
        staking.unstake(pid);
        assertEq(oracle.tierOf(bob), 0);
    }

    // -------------------------------------------------------------------------
    /// After a governance handover the old key can no longer slash, take the operator pool,
    /// or queue insurance claims.
    function test_security_governance_oldGovernanceLosesDerivedRoles() public {
        vm.prank(bob);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 10_000 ether);
        vm.prank(payer);
        router.routeEphFees(100_000 ether, EphFeeRouter.FeeSource.PRIVATE_X402);

        vm.startPrank(governance);
        router.transferGovernance(newGov);
        insurance.transferGovernance(newGov);
        bonds.transferGovernance(newGov);
        vm.stopPrank();
        // two-step: the new key accepts (no-op call on pre-fix code)
        _call(newGov, address(router), abi.encodeWithSignature("acceptGovernance()"));
        _call(newGov, address(insurance), abi.encodeWithSignature("acceptGovernance()"));
        _call(newGov, address(bonds), abi.encodeWithSignature("acceptGovernance()"));
        assertEq(router.governance(), newGov);
        assertEq(bonds.governance(), newGov);
        assertEq(insurance.governance(), newGov);

        assertFalse(
            _call(
                governance,
                address(bonds),
                abi.encodeCall(bonds.slashOperator, (bob, EphOperatorBondRegistry.OperatorRole.PIR_NODE, 10_000, bytes32("old")))
            ),
            "old key still slashes"
        );
        assertFalse(
            _call(governance, address(router), abi.encodeCall(router.withdrawOperatorPool, ())), "old key still drains pool"
        );
        assertFalse(
            _call(governance, address(insurance), abi.encodeCall(insurance.queueClaim, (governance, 1 ether, false, bytes32("old")))),
            "old key still queues claims"
        );
        assertEq(bonds.slasher(), newGov);
        assertEq(insurance.guardian(), newGov);
        assertEq(router.operatorPoolRecipient(), newGov);
    }

    /// A typo cannot brick governance: the pending key must accept, until then the current key rules.
    function test_security_governance_transferNeedsAcceptance() public {
        vm.prank(governance);
        staking.transferGovernance(address(0xDEAD0001));
        assertEq(staking.governance(), governance, "one-step transfer moved governance to an unchecked key");
    }

    // -------------------------------------------------------------------------
    /// Many claims executed back to back after one delay cannot move more than 10% per window.
    function test_security_windowCap_guardianCannotDrainReserveWithManyClaims() public {
        vm.prank(payer);
        router.routeEphFees(1_000_000 ether, EphFeeRouter.FeeSource.INNOCENCE_PROOF); // 100k to insurance
        address rogue = address(0x6A2D);
        vm.prank(governance);
        insurance.setGuardian(rogue);

        uint256 start = eph.balanceOf(address(insurance));
        uint256 bal = start;
        uint256[] memory ids = new uint256[](40);
        vm.startPrank(rogue);
        for (uint256 i = 0; i < 40; i++) {
            uint256 amt = bal / 10;
            ids[i] = insurance.queueClaim(rogue, amt, false, bytes32(i));
            bal -= amt;
        }
        vm.warp(block.timestamp + 2 days);
        for (uint256 i = 0; i < 40; i++) {
            try insurance.executeClaim(ids[i]) {} catch {}
        }
        vm.stopPrank();
        assertLe(eph.balanceOf(rogue) * 10_000 / start, 1_000, "more than 10% left the reserve in one window");
    }

    // -------------------------------------------------------------------------
    /// pullExact rejects a fee-on-transfer token, so the registry can never book more than it holds.
    function test_regression_L01_feeOnTransferPullReverts() public {
        FeeOnTransferTokenMock fot = new FeeOnTransferTokenMock();
        EphInsuranceReserveVault ins2 = new EphInsuranceReserveVault(IERC20(address(fot)), governance);
        EphOperatorBondRegistry reg2 = new EphOperatorBondRegistry(IERC20(address(fot)), address(ins2), governance);
        fot.mint(alice, 1_000 ether);
        vm.startPrank(alice);
        fot.approve(address(reg2), type(uint256).max);
        vm.expectRevert();
        reg2.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 1_000 ether);
        vm.stopPrank();
        assertEq(reg2.totalBonded(), fot.balanceOf(address(reg2)));
    }

    // -------------------------------------------------------------------------
    /// Direct $EPH donations can be swept to the insurance reserve; principal and rewards cannot.
    function test_regression_L02_donationSweptToInsuranceNotPrincipal() public {
        vm.prank(alice);
        staking.stake(1_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        vm.prank(payer);
        router.routeEphFees(1_000 ether, EphFeeRouter.FeeSource.PIR_QUERY);
        eph.transfer(address(staking), 7 ether); // donation / mistaken transfer

        uint256 insBefore = eph.balanceOf(address(insurance));
        bool ok = _call(governance, address(staking), abi.encodeWithSignature("sweepExcess(address)", address(insurance)));
        assertTrue(ok, "no sweep path");
        assertEq(eph.balanceOf(address(insurance)) - insBefore, 7 ether, "only the donation moves");
        assertEq(eph.balanceOf(address(staking)), staking.totalStaked() + staking.reservedEphRewards());
        // a second sweep has nothing to move
        assertFalse(_call(governance, address(staking), abi.encodeWithSignature("sweepExcess(address)", address(insurance))));
    }

    // -------------------------------------------------------------------------
    /// A weight that does not fit uint128 is rejected instead of truncated.
    function test_regression_L03_weightOverflowRejected() public {
        uint256 amt = uint256(type(uint128).max) / 2 + 1;
        eph.mint(dave, amt);
        vm.startPrank(dave);
        eph.approve(address(staking), type(uint256).max);
        vm.expectRevert(EphFeeYieldStakingVault.AmountTooLarge.selector);
        staking.stake(amt, EphFeeYieldStakingVault.LockTier.LOCK_365D);
        vm.stopPrank();
        assertEq(staking.totalWeight(), 0);
    }

    // -------------------------------------------------------------------------
    /// A redeployed router can be wired into both vaults after a delay, and hooked fees through it work.
    function test_regression_L04_routerCanBeRotatedWithDelay() public {
        EphFeeRouter routerB =
            new EphFeeRouter(IERC20(address(eph)), address(staking), address(insurance), governance, 4_000, 5_000, 1_000);
        assertTrue(_call(governance, address(staking), abi.encodeWithSignature("proposeFeeRouter(address)", address(routerB))));
        assertTrue(_call(governance, address(insurance), abi.encodeWithSignature("proposeFeeRouter(address)", address(routerB))));
        assertFalse(_call(governance, address(staking), abi.encodeWithSignature("acceptFeeRouter()")), "no delay");
        vm.warp(block.timestamp + 2 days);
        assertTrue(_call(governance, address(staking), abi.encodeWithSignature("acceptFeeRouter()")));
        assertTrue(_call(governance, address(insurance), abi.encodeWithSignature("acceptFeeRouter()")));
        assertEq(staking.feeRouter(), address(routerB));
        assertEq(insurance.feeRouter(), address(routerB));

        vm.startPrank(payer);
        eph.approve(address(routerB), type(uint256).max);
        routerB.routeEphFees(1_000 ether, EphFeeRouter.FeeSource.STEALTH_SWEEP);
        vm.stopPrank();
        assertEq(routerB.totalEphRouted(), 1_000 ether);
    }

    // -------------------------------------------------------------------------
    /// Pending unbond no longer counts toward the holder tier.
    function test_regression_I01_pendingUnbondDoesNotCount() public {
        vm.startPrank(bob);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 100_000 ether);
        assertEq(oracle.tierOf(bob), 3, "active bond counts");
        bonds.requestUnbond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 100_000 ether);
        vm.stopPrank();
        assertEq(oracle.tierOf(bob), 0, "exiting operator kept the tier");
    }

    // -------------------------------------------------------------------------
    /// A staker contract without receive() can still claim, to another address.
    function test_regression_I02_claimToOtherAddress() public {
        NoReceiveStakerMock c = new NoReceiveStakerMock();
        eph.transfer(address(c), 1_000 ether);
        c.approve(IERC20(address(eph)), address(staking));
        c.stake(staking, 1_000 ether);
        vm.prank(payer);
        router.routeEthFees{value: 1 ether}(EphFeeRouter.FeeSource.PIR_QUERY);
        vm.warp(block.timestamp + 7 days);
        address to = address(0x70);
        assertTrue(c.claimTo(address(staking), to), "no claim path for a contract without receive");
        assertApproxEqAbs(to.balance, 0.5 ether, 1e6);
    }

    // -------------------------------------------------------------------------
    /// receive() is guarded: a callee that re-enters receive() during routing reverts the route.
    function test_regression_I03_receiveIsNonReentrant() public {
        ReenteringSinkMock sink = new ReenteringSinkMock();
        EphFeeRouter r = new EphFeeRouter(IERC20(address(eph)), address(staking), address(sink), governance, 4_000, 5_000, 1_000);
        sink.setRouter(payable(address(r)));
        // staking vault does not accept routes from r, which is irrelevant for the ETH path
        vm.prank(payer);
        (bool ok,) = address(r).call{value: 1 ether}("");
        assertFalse(ok, "nested receive() route succeeded");
    }

    // -------------------------------------------------------------------------
    /// A zero fee from a hook is a no-op, not a revert of the user's swap.
    function test_regression_R01_zeroFeeIsNoop() public {
        vm.prank(payer);
        router.routeEphFees(0, EphFeeRouter.FeeSource.STEALTH_SWEEP);
        vm.prank(payer);
        router.routeEthFees{value: 0}(EphFeeRouter.FeeSource.STEALTH_SWEEP);
        assertEq(router.totalEphRouted(), 0);
        assertEq(router.totalEthRouted(), 0);
    }

    // -------------------------------------------------------------------------
    /// Swap hook fees have their own FeeSource (value 4).
    function test_regression_I06_swapHookFeeSource() public {
        bool ok = _call(payer, address(router), abi.encodeWithSignature("routeEphFees(uint256,uint8)", 100 ether, uint8(4)));
        assertTrue(ok, "no SWAP_HOOK source");
    }

    // ------------------------------------------------------------- zero burn
    /// None of the fixes removes $EPH from supply.
    function test_regression_zeroBurnPreserved() public {
        uint256 supply = eph.totalSupply();
        vm.prank(alice);
        staking.stake(1_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        vm.prank(payer);
        router.routeEphFees(10_000 ether, EphFeeRouter.FeeSource.PIR_QUERY);
        eph.transfer(address(staking), 1 ether);
        _call(governance, address(staking), abi.encodeWithSignature("sweepExcess(address)", address(insurance)));
        vm.warp(block.timestamp + 8 days);
        _tryClaim(alice);
        assertEq(eph.totalSupply(), supply);
        assertEq(eph.balanceOf(address(0)), 0);
        assertEq(eph.balanceOf(address(0xdEaD)), 0);
    }
}
