// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "../src/interfaces/IERC20.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphLayerBase} from "./EphLayerBase.sol";

/// @notice Dust, zero-staker epoch, streaming accumulator precision and zero-burn tests
///         for EphFeeRouter and EphFeeYieldStakingVault.
contract EphFeeRoundingTest is EphLayerBase {
    EphFeeYieldStakingVault.LockTier internal constant FLEX = EphFeeYieldStakingVault.LockTier.FLEXIBLE;
    EphFeeYieldStakingVault.LockTier internal constant L90 = EphFeeYieldStakingVault.LockTier.LOCK_90D;
    EphFeeYieldStakingVault.LockTier internal constant L365 = EphFeeYieldStakingVault.LockTier.LOCK_365D;

    function setUp() public {
        _deployLayer();
        eph.transfer(governance, 1_000_000 ether);
        vm.prank(governance);
        eph.approve(address(staking), type(uint256).max);
    }

    function test_routerDustTableSumsToAmountAndInsuranceTakesRemainder() public view {
        for (uint256 a = 1; a <= 64; a++) {
            (uint256 op, uint256 st, uint256 ins) = router.splitOf(a);
            assertEq(op + st + ins, a, "split sums to amount");
            assertEq(op, (a * 4_000) / 10_000);
            assertEq(st, (a * 5_000) / 10_000);
            assertGe(ins, (a * 1_000) / 10_000, "insurance never below exact share");
            assertLe(ins - (a * 1_000) / 10_000, 2, "rounding dust at most 2 wei");
        }
    }

    function test_routerOneWeiEthGoesEntirelyToInsurance() public {
        uint256 insBefore = address(insurance).balance;
        uint256 stkBefore = address(staking).balance;
        vm.prank(payer);
        router.routeEthFees{value: 1}(EphFeeRouter.FeeSource.STEALTH_SWEEP);
        assertEq(router.operatorPoolEth(), 0);
        assertEq(address(staking).balance - stkBefore, 0);
        assertEq(address(insurance).balance - insBefore, 1);
    }

    function test_routerOneWeiEphGoesEntirelyToInsurance() public {
        uint256 insBefore = eph.balanceOf(address(insurance));
        uint256 stkBefore = eph.balanceOf(address(staking));
        vm.prank(payer);
        router.routeEphFees(1, EphFeeRouter.FeeSource.PRIVATE_X402);
        assertEq(router.operatorPoolEph(), 0);
        assertEq(eph.balanceOf(address(staking)) - stkBefore, 0);
        assertEq(eph.balanceOf(address(insurance)) - insBefore, 1);
    }

    function test_routerNineWeiEphExactSplit() public {
        vm.prank(payer);
        router.routeEphFees(9, EphFeeRouter.FeeSource.PRIVATE_X402);
        assertEq(router.operatorPoolEph(), 3);
        assertEq(staking.totalEphRewardsNotified(), 4);
        assertEq(eph.balanceOf(address(insurance)), 2);
    }

    function test_routerZeroAmountIsNoOp() public {
        uint256 opBefore = router.operatorPoolEph();
        vm.prank(payer);
        router.routeEphFees(0, EphFeeRouter.FeeSource.PRIVATE_X402);
        assertEq(router.operatorPoolEph(), opBefore);

        uint256 opEthBefore = router.operatorPoolEth();
        vm.prank(payer);
        router.routeEthFees{value: 0}(EphFeeRouter.FeeSource.STEALTH_SWEEP);
        assertEq(router.operatorPoolEth(), opEthBefore);
    }

    function testFuzz_routerArbitrarySplitConservesEverything(uint16 opBps, uint16 stBps, uint96 amount, bool isEth)
        public
    {
        opBps = uint16(bound(opBps, 0, 10_000));
        stBps = uint16(bound(stBps, 0, 10_000 - opBps));
        uint16 insBps = uint16(10_000 - opBps - stBps);
        vm.assume(amount > 0);

        EphFeeRouter custom = new EphFeeRouter(
            IERC20(address(eph)), address(staking), address(insurance), governance, opBps, stBps, insBps
        );
        (uint256 op, uint256 st, uint256 ins) = custom.splitOf(amount);
        assertEq(op + st + ins, amount);
        uint256 insFloor = (uint256(amount) * insBps) / 10_000;
        assertGe(ins, insFloor);
        assertLe(ins - insFloor, 2);

        if (isEth) {
            vm.deal(payer, uint256(amount));
            uint256 sBefore = address(staking).balance;
            uint256 iBefore = address(insurance).balance;
            vm.prank(payer);
            custom.routeEthFees{value: amount}(EphFeeRouter.FeeSource.STEALTH_SWEEP);
            assertEq(custom.operatorPoolEth(), op);
            assertEq(address(staking).balance - sBefore, st);
            assertEq(address(insurance).balance - iBefore, ins);
        }
    }

    function test_zeroStakerEpochParksAndStreamsWhenStakeArrives() public {
        vm.prank(payer);
        router.routeEphFees(10_000 ether, EphFeeRouter.FeeSource.PRIVATE_X402);
        assertEq(staking.undistributedEph(), 5_000 ether);

        vm.prank(alice);
        staking.stake(10 ether, FLEX);
        // Streaming starts over REWARD_DURATION; instant claim is zero.
        (, uint256 owedAtStart) = staking.earned(alice);
        assertEq(owedAtStart, 0);

        vm.warp(block.timestamp + staking.REWARD_DURATION());
        (, uint256 owedAfterStream) = staking.earned(alice);
        assertApproxEqAbs(owedAfterStream, 5_000 ether, 1e6);
    }

    function test_zeroStakerEpochAfterFullUnstakeParksRemainingStream() public {
        vm.prank(alice);
        uint256 id = staking.stake(10 ether, FLEX);
        vm.prank(governance);
        staking.notifyEphReward(700 ether);

        // Unstake halfway through the 7-day stream
        vm.warp(block.timestamp + staking.REWARD_DURATION() / 2);
        vm.prank(alice);
        staking.unstake(id);

        // Let the rest of the period pass with zero stakers; bob's stake triggers _updateStreams + _restreamIdle
        vm.warp(block.timestamp + staking.REWARD_DURATION());

        // Bob stakes and receives the parked remainder over a new 7-day stream
        vm.prank(bob);
        staking.stake(10 ether, FLEX);
        vm.warp(block.timestamp + staking.REWARD_DURATION());
        (, uint256 bobOwed) = staking.earned(bob);
        assertGt(bobOwed, 300 ether);
        assertLe(staking.totalEphRewardsClaimed() + bobOwed, staking.totalEphRewardsNotified());
    }

    function test_tinyRewardsCarryRemainderOverStream() public {
        vm.prank(alice);
        staking.stake(3 ether, FLEX);

        for (uint256 i = 0; i < 10; i++) {
            vm.prank(governance);
            staking.notifyEphReward(100);
            vm.warp(block.timestamp + staking.REWARD_DURATION());
        }
        (, uint256 owed) = staking.earned(alice);
        assertGt(owed, 0);
        assertLe(owed, 1_000);
    }

    function test_tierWeightRoundingNeverFavoursStaker() public {
        vm.prank(alice);
        staking.stake(3, L90);
        assertEq(staking.weightOf(alice), 4);
        assertLe(staking.weightOf(alice) * 10_000, 3 * 15_000);
    }

    function test_splitStakingGivesNoRoundingAdvantage() public {
        vm.prank(alice);
        staking.stake(10 ether + 7, L90);

        vm.startPrank(bob);
        staking.stake(5 ether + 3, L90);
        staking.stake(5 ether + 4, L90);
        vm.stopPrank();

        assertLe(staking.weightOf(bob), staking.weightOf(alice));
    }

    function test_hugeWeightSmallRewardNoOverflowNoOverCredit() public {
        vm.prank(alice);
        staking.stake(10_000_000 ether, L365);
        vm.prank(governance);
        staking.notifyEphReward(1_000_000);
        vm.warp(block.timestamp + staking.REWARD_DURATION());
        (, uint256 owed) = staking.earned(alice);
        assertLe(owed, 1_000_000);
    }
}
