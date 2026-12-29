// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EphLayerBase} from "./EphLayerBase.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IPoolManagerV4} from "../src/interfaces/IPoolManagerV4.sol";
import {EphV4HookZap} from "../src/EphV4HookZap.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {ReentrancyGuard} from "../src/utils/ReentrancyGuard.sol";
import {
    AdversarialPoolManager,
    ReentrantHook,
    RefundReenterer,
    NoReceiveCaller,
    LyingZap,
    ForceEthSenderMock
} from "./mocks/AdversarialV4Mocks.sol";

/// @title EphZapAdversarialTest
/// @notice Adversarial tests for
///         EphV4HookZap and EphFeeRouter on the Uniswap v4 path: hook callback reentrancy,
///         slippage and sandwich bounds, zero liquidity reverts and dust lockup.
///         Local deterministic mocks only, no RPC.
contract EphZapAdversarialTest is EphLayerBase {
    uint256 internal constant RATE = 10_000_000; // $EPH wei per ETH wei before 2% hook fee
    uint256 internal constant ONE = 1 ether;

    AdversarialPoolManager internal pm;
    EphV4HookZap internal zap;
    ReentrantHook internal hook;

    function setUp() public {
        _deployLayer();
        pm = new AdversarialPoolManager(RATE);
        eph.transfer(address(pm), 500_000_000 ether);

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

        hook = new ReentrantHook(zap, router, IPoolManagerV4(address(pm)));
        vm.deal(address(hook), 100 ether);
        pm.setHook(address(hook));
    }

    // ------------------------------------------------------------ helpers

    function _quote(uint256 ethIn, uint256 rate) internal pure returns (uint256) {
        return ((ethIn * 9_800) / 10_000) * rate;
    }

    function _assertNoDust() internal view {
        assertEq(eph.balanceOf(address(zap)), 0, "zap EPH dust");
        assertEq(address(zap).balance, 0, "zap ETH dust");
        assertEq(address(router).balance, router.operatorPoolEth(), "router ETH != operator pool");
        assertEq(eph.balanceOf(address(router)), router.operatorPoolEph(), "router EPH != operator pool");
    }

    function _seedOperatorPool() internal {
        vm.startPrank(payer);
        router.routeEphFees(1_000_000 ether, EphFeeRouter.FeeSource.PIR_QUERY);
        router.routeEthFees{value: 10 ether}(EphFeeRouter.FeeSource.STEALTH_SWEEP);
        vm.stopPrank();
    }

    // ============================================== 1. hook callback reentrancy

    /// V1: a hook running inside swap tries every zap and router entry point.
    function test_V1_HookReentryIntoZapAndRouterIsBlocked() public {
        hook.arm(true);
        vm.prank(alice);
        (uint256 out,) = zap.zapEthAndStake{value: ONE}(EphFeeYieldStakingVault.LockTier.FLEXIBLE, 1, block.timestamp);
        assertEq(out, _quote(ONE, RATE));

        assertEq(hook.errs(0), ReentrancyGuard.ReentrantCall.selector, "zapEthAndStake reentry");
        assertEq(hook.errs(1), ReentrancyGuard.ReentrantCall.selector, "zapEthAndBond reentry");
        assertEq(hook.errs(2), ReentrancyGuard.ReentrantCall.selector, "swapEthForEph reentry");
        assertEq(hook.errs(3), EphV4HookZap.NotPoolManager.selector, "direct unlockCallback");
        assertEq(hook.errs(4), AdversarialPoolManager.AlreadyUnlocked.selector, "nested unlock");
        assertEq(hook.errs(5), ReentrancyGuard.ReentrantCall.selector, "router buyback reentry");
        assertEq(hook.errs(6), bytes4(0), "independent router fee route is allowed");
        assertEq(hook.routedDuringSwap(), 1 ether);
        _assertNoDust();
    }

    /// V1b: same hook during the router buyback path (router and zap both locked).
    function test_V1b_HookReentryDuringRouterBuybackIsBlocked() public {
        hook.arm(true);
        uint256 opBefore = router.operatorPoolEth();
        vm.prank(payer);
        router.routeEthFeesWithBuyback{value: ONE}(EphFeeRouter.FeeSource.PRIVATE_X402, 1, block.timestamp);

        assertEq(hook.errs(2), ReentrancyGuard.ReentrantCall.selector);
        assertEq(hook.errs(5), ReentrancyGuard.ReentrantCall.selector);
        assertEq(hook.errs(6), ReentrancyGuard.ReentrantCall.selector, "router locked during buyback");
        assertEq(router.operatorPoolEth(), opBefore);
        _assertNoDust();
    }

    /// V2: the pool manager calls unlockCallback a second time while the first one runs.
    function test_V2_PoolManagerDoubleCallbackIsRejected() public {
        pm.setMode(AdversarialPoolManager.Mode.REENTER_CALLBACK);
        vm.prank(alice);
        zap.swapEthForEph{value: ONE}(1, block.timestamp, alice);
        assertEq(pm.reenterCallbackError(), EphV4HookZap.UnlockNotInProgress.selector);
        _assertNoDust();
    }

    /// V3: a pool manager that never calls back cannot fake a result.
    function test_V3_MissingCallbackIsRejected() public {
        pm.setMode(AdversarialPoolManager.Mode.SKIP_CALLBACK);
        vm.prank(alice);
        vm.expectRevert(EphV4HookZap.UnlockNotInProgress.selector);
        zap.swapEthForEph{value: ONE}(1, block.timestamp, alice);
    }

    /// V4: refund recipient reenters the zap from receive().
    function test_V4_RefundReceiverReentryIntoZapIsBlocked() public {
        RefundReenterer r = new RefundReenterer(zap, router);
        vm.deal(address(r), 10 ether);
        pm.setMaxEthFill(0.4 ether);
        uint256 out = r.zapStake(ONE, _quote(0.4 ether, RATE));
        assertEq(out, _quote(0.4 ether, RATE));
        assertTrue(r.sawRefund());
        assertEq(r.zapReenterErr(), ReentrancyGuard.ReentrantCall.selector);
        assertEq(address(r).balance, 10 ether - 0.4 ether);
        _assertNoDust();
    }

    /// V5: refund recipient reenters the router from receive() during the buyback refund.
    function test_V5_RefundReceiverReentryIntoRouterIsBlocked() public {
        RefundReenterer r = new RefundReenterer(zap, router);
        vm.deal(address(r), 10 ether);
        pm.setMaxEthFill(0.4 ether);
        r.buyback(ONE, 1);
        assertTrue(r.sawRefund());
        assertEq(r.routerReenterErr(), ReentrancyGuard.ReentrantCall.selector);
        _assertNoDust();
    }

    // ================================================ 2. slippage and sandwich

    /// V6: a front-run that moves the price beyond the caller's tolerance always reverts,
    ///     inside it the caller always gets at least minEphOut.
    function testFuzz_V6_SandwichBoundedByMinEphOut(uint256 ethIn, uint256 slipBps, uint256 attackBps) public {
        ethIn = bound(ethIn, 1e9, 50 ether);
        slipBps = bound(slipBps, 0, 1_000);
        attackBps = bound(attackBps, 0, 5_000);

        uint256 minOut = (_quote(ethIn, RATE) * (10_000 - slipBps)) / 10_000;
        if (minOut == 0) minOut = 1;
        uint256 attacked = (RATE * (10_000 - attackBps)) / 10_000;
        pm.setRate(attacked); // sandwich front-run leg
        uint256 actual = _quote(ethIn, attacked);

        uint256 aliceEphBefore = eph.balanceOf(alice);
        vm.prank(alice);
        if (actual < minOut) {
            vm.expectRevert(abi.encodeWithSelector(EphV4HookZap.InsufficientOutput.selector, actual, minOut));
            zap.swapEthForEph{value: ethIn}(minOut, block.timestamp, alice);
        } else {
            (uint256 out,) = zap.swapEthForEph{value: ethIn}(minOut, block.timestamp, alice);
            assertGe(out, minOut);
            assertEq(eph.balanceOf(alice) - aliceEphBefore, out);
        }
        _assertNoDust();
    }

    /// V7: same bound on the router Path B buyback.
    function testFuzz_V7_RouterBuybackSandwichBounded(uint256 ethIn, uint256 attackBps) public {
        ethIn = bound(ethIn, 1e9, 50 ether);
        attackBps = bound(attackBps, 0, 5_000);
        uint256 minOut = (_quote(ethIn, RATE) * 9_950) / 10_000; // 0.5% tolerance
        uint256 attacked = (RATE * (10_000 - attackBps)) / 10_000;
        pm.setRate(attacked);
        uint256 actual = _quote(ethIn, attacked);

        vm.prank(payer);
        if (actual < minOut) {
            vm.expectRevert(abi.encodeWithSelector(EphV4HookZap.InsufficientOutput.selector, actual, minOut));
            router.routeEthFeesWithBuyback{value: ethIn}(EphFeeRouter.FeeSource.PRIVATE_X402, minOut, block.timestamp);
        } else {
            uint256 got =
                router.routeEthFeesWithBuyback{value: ethIn}(EphFeeRouter.FeeSource.PRIVATE_X402, minOut, block.timestamp);
            assertGe(got, minOut);
        }
        _assertNoDust();
    }

    /// V8: partial fill (thin liquidity) refunds the unspent ETH exactly, through both paths.
    function test_V8_PartialFillRefundsExactly() public {
        pm.setMaxEthFill(0.25 ether);
        uint256 aliceBefore = alice.balance;
        vm.prank(alice);
        (uint256 out,) =
            zap.zapEthAndStake{value: ONE}(EphFeeYieldStakingVault.LockTier.LOCK_90D, _quote(0.25 ether, RATE), block.timestamp);
        assertEq(out, _quote(0.25 ether, RATE));
        assertEq(aliceBefore - alice.balance, 0.25 ether);

        uint256 payerBefore = payer.balance;
        vm.prank(payer);
        router.routeEthFeesWithBuyback{value: ONE}(EphFeeRouter.FeeSource.PRIVATE_X402, 1, block.timestamp);
        assertEq(payerBefore - payer.balance, 0.25 ether);
        _assertNoDust();
    }

    /// V9: deadline boundary. Equal passes, one second past reverts.
    function test_V9_DeadlineBoundary() public {
        vm.prank(alice);
        zap.swapEthForEph{value: ONE}(1, block.timestamp, alice);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(EphV4HookZap.DeadlineExpired.selector, block.timestamp - 1, block.timestamp)
        );
        zap.swapEthForEph{value: ONE}(1, block.timestamp - 1, alice);
    }

    /// V10 (informational): with the MIN_SQRT_PRICE+1 limit the only sandwich bound is the
    ///     caller's minEphOut. A caller passing minEphOut = 1 accepts any price.
    function test_zapAdv_MinOutOfOneAcceptsAnyPrice() public {
        pm.setRate(1); // price pushed down by ~10,000,000x
        vm.prank(alice);
        (uint256 out,) = zap.swapEthForEph{value: ONE}(1, block.timestamp, alice);
        assertEq(out, _quote(ONE, 1));
    }

    // =================================================== 3. zero liquidity / hostile deltas

    function test_zapAdv_ZeroLiquidityReverts() public {
        pm.setMode(AdversarialPoolManager.Mode.ZERO_LIQUIDITY);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(EphV4HookZap.UnexpectedSwapDelta.selector, int128(0), int128(0)));
        zap.zapEthAndStake{value: ONE}(EphFeeYieldStakingVault.LockTier.FLEXIBLE, 1, block.timestamp);

        uint256 payerBefore = payer.balance;
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(EphV4HookZap.UnexpectedSwapDelta.selector, int128(0), int128(0)));
        router.routeEthFeesWithBuyback{value: ONE}(EphFeeRouter.FeeSource.PRIVATE_X402, 1, block.timestamp);
        assertEq(payer.balance, payerBefore);
        _assertNoDust();
    }

    function test_zapAdv_HookEatsAllOutputReverts() public {
        pm.setMode(AdversarialPoolManager.Mode.ETH_ONLY);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(EphV4HookZap.UnexpectedSwapDelta.selector, -int128(int256(ONE)), int128(0))
        );
        zap.swapEthForEph{value: ONE}(1, block.timestamp, alice);
    }

    function test_zapAdv_DustInputRoundingToZeroReverts() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(EphV4HookZap.UnexpectedSwapDelta.selector, int128(-1), int128(0)));
        zap.swapEthForEph{value: 1}(1, block.timestamp, alice);
    }

    function test_zapAdv_OverchargeReverts() public {
        pm.setMode(AdversarialPoolManager.Mode.OVERCHARGE);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(EphV4HookZap.ExcessiveEthOwed.selector, ONE + 1, ONE));
        zap.swapEthForEph{value: ONE}(1, block.timestamp, alice);
    }

    function test_zapAdv_PositiveEthDeltaReverts() public {
        pm.setMode(AdversarialPoolManager.Mode.POSITIVE_ETH);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                EphV4HookZap.UnexpectedSwapDelta.selector, int128(int256(ONE)), int128(int256(_quote(ONE, RATE)))
            )
        );
        zap.swapEthForEph{value: ONE}(1, block.timestamp, alice);
    }

    /// V16: arbitrary packed deltas, including type(int128).min. The zap accepts exactly the
    ///      well formed ones and never pays more than ethIn.
    function testFuzz_V16_ArbitraryDeltaHandling(int128 a0, int128 a1) public {
        pm.setMode(AdversarialPoolManager.Mode.CUSTOM_DELTA);
        pm.setCustomDelta(a0, a1);
        uint256 pmEph = eph.balanceOf(address(pm));
        bool wellFormed = a0 < 0 && a1 > 0 && uint256(-int256(a0)) <= ONE && uint256(int256(a1)) <= pmEph;

        uint256 aliceEth = alice.balance;
        uint256 aliceEph = eph.balanceOf(alice);
        vm.prank(alice);
        try zap.swapEthForEph{value: ONE}(1, block.timestamp, alice) returns (uint256 out, uint256 spent) {
            assertTrue(wellFormed, "accepted a malformed delta");
            assertEq(spent, uint256(-int256(a0)));
            assertEq(out, uint256(int256(a1)));
            assertEq(aliceEth - alice.balance, spent);
            assertEq(eph.balanceOf(alice) - aliceEph, out);
        } catch {
            assertFalse(wellFormed, "rejected a well formed delta");
            assertEq(alice.balance, aliceEth);
        }
        _assertNoDust();
    }

    // ============================================================ 4. dust lockup

    /// V17: normal flows leave zero ETH and zero $EPH in the zap and no unaccounted balance in the router.
    function test_zapAdv_NoResidualAcrossAllPaths() public {
        vm.startPrank(alice);
        zap.zapEthAndStake{value: 0.3 ether}(EphFeeYieldStakingVault.LockTier.LOCK_365D, 1, block.timestamp);
        zap.zapEthAndBond{value: 0.7 ether}(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 1, block.timestamp);
        zap.swapEthForEph{value: 0.123456789 ether}(1, block.timestamp, bob);
        vm.stopPrank();
        vm.prank(payer);
        router.routeEthFeesWithBuyback{value: 0.987654321 ether}(EphFeeRouter.FeeSource.PRIVATE_X402, 1, block.timestamp);
        _assertNoDust();
    }

    /// V18 (informational): donated $EPH and force-sent ETH sit in the zap forever, but they
    ///      never change what any caller receives or pays.
    function test_zapAdv_DonationsAreInertButStuck() public {
        eph.transfer(address(zap), 12_345 ether);
        new ForceEthSenderMock{value: 1 ether}(payable(address(zap)));

        uint256 aliceBefore = alice.balance;
        vm.prank(alice);
        (uint256 out, uint256 spent) = zap.swapEthForEph{value: ONE}(1, block.timestamp, alice);
        assertEq(out, _quote(ONE, RATE));
        assertEq(spent, ONE);
        assertEq(aliceBefore - alice.balance, ONE);
        assertEq(eph.balanceOf(address(zap)), 12_345 ether, "donation untouched");
        assertEq(address(zap).balance, 1 ether, "forced ETH untouched");
    }

    /// V19: a caller that cannot take a refund reverts as a whole; nothing is stranded.
    function test_zapAdv_NonReceivingCallerRevertsAtomically() public {
        NoReceiveCaller nr = new NoReceiveCaller();
        vm.deal(address(nr), 1 ether);
        pm.setMaxEthFill(0.5 ether);
        vm.expectRevert(EphV4HookZap.EthRefundFailed.selector);
        nr.zapStake(zap, ONE, 1);
        assertEq(address(nr).balance, 1 ether);
        _assertNoDust();
    }

    // ========================================================== 5. confirmed bugs (fixed)

    /// if the manager delivers less $EPH than the delta says (short take), the zap
    ///      used to stake the full reported amount and silently fill the gap from any $EPH
    ///      sitting in the zap. The take is now balance-checked.
    function test_zapDelta_ShortTakeIsDetected() public {
        eph.transfer(address(zap), 1 ether); // donation that would cover the gap
        pm.setMode(AdversarialPoolManager.Mode.SHORT_TAKE);
        uint256 expected = _quote(ONE, RATE);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(EphV4HookZap.TakeDeltaMismatch.selector, expected - 1, expected));
        zap.zapEthAndStake{value: ONE}(EphFeeYieldStakingVault.LockTier.FLEXIBLE, 1, block.timestamp);
    }

    /// a faulty buyback zap that over-reports $EPH made the router distribute
    ///      $EPH backing the operator pool. The router now checks its own balance delta.
    function test_zapDelta_RouterRejectsOverReportedEph() public {
        _seedOperatorPool();
        LyingZap liar = new LyingZap(IERC20(address(eph)), RATE);
        eph.transfer(address(liar), 100_000_000 ether);
        liar.setLie(LyingZap.Lie.OVER_REPORT_EPH);
        vm.prank(governance);
        router.setBuybackZap(address(liar));

        // 0.01 ETH: the doubled report (2e23) fits inside the 4e23 $EPH operator pool backing,
        // so before the fix the call succeeded and paid stakers and insurance out of it.
        uint256 v = 0.01 ether;
        vm.prank(payer);
        vm.expectRevert(
            abi.encodeWithSelector(EphFeeRouter.UnexpectedBuybackAmount.selector, v * RATE, 2 * v * RATE)
        );
        router.routeEthFeesWithBuyback{value: v}(EphFeeRouter.FeeSource.PRIVATE_X402, 1, block.timestamp);
        _assertNoDust();
    }

    /// a faulty buyback zap that under-reports ETH spent made the router refund the
    ///      difference out of ETH that backs operatorPoolEth. The router now checks it.
    function test_zapDelta_RouterRejectsUnderReportedEthSpent() public {
        _seedOperatorPool();
        LyingZap liar = new LyingZap(IERC20(address(eph)), RATE);
        eph.transfer(address(liar), 100_000_000 ether);
        liar.setLie(LyingZap.Lie.UNDER_REPORT_ETH);
        vm.prank(governance);
        router.setBuybackZap(address(liar));

        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(EphFeeRouter.EthSpentMismatch.selector, ONE, ONE / 2));
        router.routeEthFeesWithBuyback{value: ONE}(EphFeeRouter.FeeSource.PRIVATE_X402, 1, block.timestamp);
        _assertNoDust();
    }

    /// Control: honest zap through the checked router keeps the operator pool fully backed.
    function test_F0x_HonestBuybackKeepsOperatorPoolBacked() public {
        _seedOperatorPool();
        pm.setMaxEthFill(0.6 ether);
        vm.prank(payer);
        router.routeEthFeesWithBuyback{value: ONE}(EphFeeRouter.FeeSource.PRIVATE_X402, 1, block.timestamp);
        _assertNoDust();
    }
}
