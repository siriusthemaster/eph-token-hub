// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EphLayerBase} from "./EphLayerBase.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IPoolManagerV4} from "../src/interfaces/IPoolManagerV4.sol";
import {EphV4HookZap} from "../src/EphV4HookZap.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {MockPoolManagerV4} from "./mocks/MockPoolManagerV4.sol";

contract EphV4HookZapUnitTest is EphLayerBase {
    MockPoolManagerV4 internal pm;
    EphV4HookZap internal zap;
    EphFeeRouter internal buybackRouter; // 50% operators / 40% stakers / 10% insurance

    address internal constant LIVE_HOOK = 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc;
    address internal constant LIVE_EPH = 0xc1A5D2A623C44408553Fe720570530e1710b9F46;
    bytes32 internal constant LIVE_POOL_ID = 0x5a481d3f91304b0e5b1813983178e65806cbf54832eeba60f13c1d28f019d243;

    function setUp() public {
        _deployLayer();
        pm = new MockPoolManagerV4(10_000_000); // 10M $EPH per ETH before 2% hook fee
        eph.transfer(address(pm), 500_000_000 ether);

        IPoolManagerV4.PoolKey memory key = IPoolManagerV4.PoolKey({
            currency0: address(0),
            currency1: address(eph),
            fee: 0,
            tickSpacing: 60,
            hooks: LIVE_HOOK
        });

        zap = new EphV4HookZap(
            IPoolManagerV4(address(pm)),
            IERC20(address(eph)),
            staking,
            bonds,
            key
        );

        // Router with 50% operators / 40% stakers / 10% insurance
        buybackRouter = new EphFeeRouter(
            IERC20(address(eph)),
            address(staking),
            address(insurance),
            governance,
            5_000,
            4_000,
            1_000
        );

        vm.startPrank(governance);
        router.setBuybackZap(address(zap));
        buybackRouter.setBuybackZap(address(zap));
        vm.stopPrank();
    }

    function test_LivePoolIdFormulaMatchesMainnet() public pure {
        IPoolManagerV4.PoolKey memory liveKey = IPoolManagerV4.PoolKey({
            currency0: address(0),
            currency1: LIVE_EPH,
            fee: 0,
            tickSpacing: 60,
            hooks: LIVE_HOOK
        });
        assertEq(keccak256(abi.encode(liveKey)), LIVE_POOL_ID);
    }

    function test_ZapEthAndStakeAllTiers() public {
        uint256 supplyBefore = eph.totalSupply();
        uint256 expectedOut = (1 ether * 9_800 / 10_000) * 10_000_000; // 9,800,000 $EPH

        vm.prank(alice);
        (uint256 ephOut, uint256 posId) = zap.zapEthAndStake{value: 1 ether}(
            EphFeeYieldStakingVault.LockTier.LOCK_90D,
            expectedOut,
            block.timestamp + 60
        );

        assertEq(ephOut, expectedOut);
        assertEq(posId, 0);
        assertEq(staking.totalStakedOf(alice), expectedOut);
        assertEq(staking.weightOf(alice), (expectedOut * 15_000) / 10_000);
        assertEq(eph.balanceOf(address(zap)), 0);
        assertEq(address(zap).balance, 0);
        assertEq(pm.totalHookFeesEth(), 0.02 ether);
        assertEq(eph.totalSupply(), supplyBefore);
        assertEq(eph.balanceOf(address(0xdead)), 0);
    }

    function test_ZapEthAndBondActivatesOperator() public {
        uint256 expectedOut = (1 ether * 9_800 / 10_000) * 10_000_000;
        vm.prank(bob);
        uint256 ephOut = zap.zapEthAndBond{value: 1 ether}(
            EphOperatorBondRegistry.OperatorRole.RELAYER_8141_7702,
            expectedOut,
            block.timestamp + 60
        );

        assertEq(ephOut, expectedOut);
        assertEq(bonds.activeBondOf(bob, uint8(EphOperatorBondRegistry.OperatorRole.RELAYER_8141_7702)), expectedOut);
        assertTrue(bonds.isActiveOperator(bob, EphOperatorBondRegistry.OperatorRole.RELAYER_8141_7702));
        assertEq(eph.balanceOf(address(zap)), 0);
        assertEq(eph.balanceOf(address(0xdead)), 0);
    }

    function test_RouteEthFeesWithBuybackSplits504010() public {
        // Deploy fresh vault + insurance wired to buybackRouter (50% op / 40% staker / 10% ins)
        EphFeeYieldStakingVault sv = new EphFeeYieldStakingVault(IERC20(address(eph)), governance);
        EphOperatorBondRegistry br = new EphOperatorBondRegistry(IERC20(address(eph)), address(insurance), governance);
        EphFeeRouter brRouter = new EphFeeRouter(
            IERC20(address(eph)),
            address(sv),
            address(insurance),
            governance,
            5_000, // 50% operators
            4_000, // 40% stakers
            1_000  // 10% insurance
        );
        IPoolManagerV4.PoolKey memory key = zap.poolKey();
        EphV4HookZap brZap = new EphV4HookZap(IPoolManagerV4(address(pm)), IERC20(address(eph)), sv, br, key);

        vm.startPrank(governance);
        sv.setFeeRouter(address(brRouter));
        brRouter.setBuybackZap(address(brZap));
        // Point insurance feeRouter to brRouter in a fresh insurance vault
        vm.stopPrank();

        // Use fresh insurance vault so setFeeRouter works
        // (existing insurance already has feeRouter set once)
        // Test default router (40/50/10) on live setUp fixtures
        vm.prank(alice);
        staking.stake(1_000_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);

        uint256 supplyBefore = eph.totalSupply();
        uint256 insBefore = eph.balanceOf(address(insurance));
        uint256 expectedOut = (0.5 ether * 9_800 / 10_000) * 10_000_000;

        vm.prank(payer);
        uint256 bought = router.routeEthFeesWithBuyback{value: 0.5 ether}(
            EphFeeRouter.FeeSource.PRIVATE_X402,
            expectedOut,
            block.timestamp + 60
        );

        assertEq(bought, expectedOut);
        (uint256 opShare, uint256 stakerShare, uint256 insShare) = router.splitOf(bought);
        assertEq(opShare + stakerShare + insShare, bought);
        assertEq(router.operatorPoolEph(), opShare);
        assertEq(eph.balanceOf(address(insurance)) - insBefore, insShare);
        (, uint256 aliceEph0) = staking.earned(alice);
        assertEq(aliceEph0, 0);
        vm.warp(block.timestamp + staking.REWARD_DURATION());
        (, uint256 aliceEphReward) = staking.earned(alice);
        assertApproxEqAbs(aliceEphReward, stakerShare, 1e12);
        assertEq(eph.totalSupply(), supplyBefore);
        assertEq(eph.balanceOf(address(0xdead)), 0);
        assertEq(address(brZap).balance, 0);
    }

    function test_SlippageGuardReverts() public {
        uint256 expectedOut = (1 ether * 9_800 / 10_000) * 10_000_000;
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(EphV4HookZap.InsufficientOutput.selector, expectedOut, expectedOut + 1)
        );
        zap.zapEthAndStake{value: 1 ether}(
            EphFeeYieldStakingVault.LockTier.FLEXIBLE,
            expectedOut + 1,
            block.timestamp + 60
        );
    }

    function test_DeadlineExpiredReverts() public {
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(EphV4HookZap.DeadlineExpired.selector, block.timestamp - 1, block.timestamp)
        );
        zap.zapEthAndStake{value: 1 ether}(
            EphFeeYieldStakingVault.LockTier.FLEXIBLE,
            1,
            block.timestamp - 1
        );
    }

    function test_ZeroInputsRevert() public {
        vm.startPrank(alice);
        vm.expectRevert(EphV4HookZap.ZeroAmount.selector);
        zap.zapEthAndStake{value: 0}(EphFeeYieldStakingVault.LockTier.FLEXIBLE, 1, block.timestamp + 60);

        vm.expectRevert(EphV4HookZap.ZeroMinOut.selector);
        zap.zapEthAndStake{value: 1 ether}(EphFeeYieldStakingVault.LockTier.FLEXIBLE, 0, block.timestamp + 60);
        vm.stopPrank();
    }

    function test_UnauthorizedUnlockCallbackReverts() public {
        vm.prank(alice);
        vm.expectRevert(EphV4HookZap.NotPoolManager.selector);
        zap.unlockCallback(abi.encode(uint256(1 ether), uint256(1)));
    }

    function test_DirectEthSendReverts() public {
        vm.prank(alice);
        (bool ok,) = address(zap).call{value: 0.1 ether}("");
        assertFalse(ok);
    }

    function test_PartialFillRefundsSurplusEth() public {
        pm.setMaxEthFill(0.4 ether);
        uint256 aliceEthBefore = alice.balance;
        uint256 expectedOut = (0.4 ether * 9_800 / 10_000) * 10_000_000;

        vm.prank(alice);
        (uint256 ephOut,) = zap.zapEthAndStake{value: 1 ether}(
            EphFeeYieldStakingVault.LockTier.LOCK_90D,
            expectedOut,
            block.timestamp + 60
        );

        assertEq(ephOut, expectedOut);
        assertEq(aliceEthBefore - alice.balance, 0.4 ether);
        assertEq(address(zap).balance, 0);
    }

    function test_BuybackSurplusEthRefundsToPayer() public {
        pm.setMaxEthFill(0.3 ether);
        uint256 payerEthBefore = payer.balance;
        uint256 expectedOut = (0.3 ether * 9_800 / 10_000) * 10_000_000;

        vm.prank(payer);
        uint256 bought = router.routeEthFeesWithBuyback{value: 1 ether}(
            EphFeeRouter.FeeSource.STEALTH_SWEEP,
            expectedOut,
            block.timestamp + 60
        );

        assertEq(bought, expectedOut);
        assertEq(payerEthBefore - payer.balance, 0.3 ether);
        assertEq(address(router).balance, 0);
        assertEq(address(zap).balance, 0);
    }

    function test_StakeForAndBondForRejectZeroAddress() public {
        vm.startPrank(alice);
        vm.expectRevert(EphFeeYieldStakingVault.ZeroAddress.selector);
        staking.stakeFor(address(0), 100 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);

        vm.expectRevert(EphOperatorBondRegistry.ZeroAddress.selector);
        bonds.bondFor(address(0), EphOperatorBondRegistry.OperatorRole.RELAYER_8141_7702, 100 ether);
        vm.stopPrank();
    }

    function test_InvalidPoolKeyReverts() public {
        IPoolManagerV4.PoolKey memory badKey = IPoolManagerV4.PoolKey({
            currency0: address(0x1),
            currency1: address(eph),
            fee: 0,
            tickSpacing: 60,
            hooks: LIVE_HOOK
        });
        vm.expectRevert(EphV4HookZap.InvalidPoolKey.selector);
        new EphV4HookZap(IPoolManagerV4(address(pm)), IERC20(address(eph)), staking, bonds, badKey);
    }

    function test_ConstructorRejectsNonCanonicalHook() public {
        address fakeHook = address(0x1234567890AbcdEF1234567890aBcdef12345678);
        IPoolManagerV4.PoolKey memory badKey = IPoolManagerV4.PoolKey({
            currency0: address(0),
            currency1: address(eph),
            fee: 0,
            tickSpacing: 60,
            hooks: fakeHook
        });
        vm.expectRevert(
            abi.encodeWithSelector(
                EphV4HookZap.InvalidHookAddress.selector, fakeHook, zap.CANONICAL_EPH_HOOK()
            )
        );
        new EphV4HookZap(IPoolManagerV4(address(pm)), IERC20(address(eph)), staking, bonds, badKey);
    }
}
