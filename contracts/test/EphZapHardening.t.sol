// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EphLayerBase} from "./EphLayerBase.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IPoolManagerV4} from "../src/interfaces/IPoolManagerV4.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphV4HookZap} from "../src/EphV4HookZap.sol";
import {MockPoolManagerV4} from "./mocks/MockPoolManagerV4.sol";

contract ForceEthSender {
    constructor(address payable target) payable {
        selfdestruct(target);
    }
}

/// @notice Additional zap hardening tests for deadline boundaries, minEphOut boundaries,
///         native refunds, and forced ETH/EPH isolation.
contract EphZapHardeningTest is EphLayerBase {
    MockPoolManagerV4 internal pm;
    EphV4HookZap internal zap;

    function setUp() public {
        _deployLayer();
        pm = new MockPoolManagerV4(10_000_000);
        eph.transfer(address(pm), 500_000_000 ether);
        IPoolManagerV4.PoolKey memory key = IPoolManagerV4.PoolKey({
            currency0: address(0),
            currency1: address(eph),
            fee: 0,
            tickSpacing: 60,
            hooks: 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc
        });
        zap = new EphV4HookZap(IPoolManagerV4(address(pm)), IERC20(address(eph)), staking, bonds, key);
    }

    function test_DeadlinePlusOneSecondReverts_NoStateChange() public {
        uint256 dl = block.timestamp;
        vm.warp(dl + 1);
        uint256 payerEthBefore = payer.balance;

        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(EphV4HookZap.DeadlineExpired.selector, dl, dl + 1));
        zap.zapEthAndStake{value: 1 ether}(EphFeeYieldStakingVault.LockTier.FLEXIBLE, 1, dl);

        assertEq(payer.balance, payerEthBefore);
        assertEq(zap.totalEthZapped(), 0);
        assertEq(staking.totalStaked(), 0);
    }

    function test_DeadlineZeroRevertsAndMaxPasses() public {
        vm.warp(1_700_000_000);
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(EphV4HookZap.DeadlineExpired.selector, 0, block.timestamp));
        zap.swapEthForEph{value: 0.1 ether}(1, 0, payer);

        vm.prank(payer);
        (uint256 out,) = zap.swapEthForEph{value: 0.1 ether}(1, type(uint256).max, payer);
        assertGt(out, 0);
    }

    function test_MinOutBoundaryExactPassesAndPlusOneReverts() public {
        uint256 expectedOut = (1 ether * 9_800 / 10_000) * 10_000_000;

        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(EphV4HookZap.InsufficientOutput.selector, expectedOut, expectedOut + 1));
        zap.zapEthAndStake{value: 1 ether}(EphFeeYieldStakingVault.LockTier.FLEXIBLE, expectedOut + 1, block.timestamp + 60);

        vm.prank(payer);
        (uint256 out,) = zap.zapEthAndStake{value: 1 ether}(
            EphFeeYieldStakingVault.LockTier.FLEXIBLE, expectedOut, block.timestamp + 60
        );
        assertEq(out, expectedOut);
    }

    function test_MinOutMaxUintReverts_PayerKeepsEverything() public {
        uint256 ethBefore = payer.balance;
        vm.prank(payer);
        vm.expectRevert();
        zap.swapEthForEph{value: 1 ether}(type(uint256).max, block.timestamp + 60, bob);
        assertEq(payer.balance, ethBefore);
        assertEq(eph.balanceOf(bob), 10_000_000 ether);
    }

    function test_PlainEthTransferToZapIsRejected() public {
        vm.prank(payer);
        (bool ok,) = address(zap).call{value: 0.1 ether}("");
        assertFalse(ok);
        assertEq(address(zap).balance, 0);
    }

    function test_ForcedEthIsNeverSweptNorRefunded() public {
        new ForceEthSender{value: 0.25 ether}(payable(address(zap)));
        assertEq(address(zap).balance, 0.25 ether);

        uint256 payerBefore = payer.balance;
        vm.prank(payer);
        zap.swapEthForEph{value: 1 ether}(1, block.timestamp + 60, bob);
        assertEq(payerBefore - payer.balance, 1 ether);
        assertEq(address(zap).balance, 0.25 ether);
    }

    function test_ForcedEphDoesNotCountTowardMinOut() public {
        vm.prank(payer);
        eph.transfer(address(zap), 50_000 ether);

        uint256 expectedOut = (0.1 ether * 9_800 / 10_000) * 10_000_000;
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(EphV4HookZap.InsufficientOutput.selector, expectedOut, expectedOut + 1));
        zap.swapEthForEph{value: 0.1 ether}(expectedOut + 1, block.timestamp + 60, bob);

        // Forced EPH stays untouched even after a valid swap
        vm.prank(payer);
        zap.swapEthForEph{value: 0.1 ether}(expectedOut, block.timestamp + 60, bob);
        assertEq(eph.balanceOf(address(zap)), 50_000 ether);
    }

    function testFuzz_NativeExactSpendAndZeroLeftover(uint96 ethIn, uint8 actionIdx) public {
        ethIn = uint96(bound(ethIn, 1e12, 5 ether));
        uint256 act = actionIdx % 3;
        vm.deal(payer, uint256(ethIn));
        uint256 ethBefore = payer.balance;

        vm.prank(payer);
        if (act == 0) {
            zap.swapEthForEph{value: ethIn}(1, block.timestamp + 60, bob);
        } else if (act == 1) {
            zap.zapEthAndStake{value: ethIn}(EphFeeYieldStakingVault.LockTier.FLEXIBLE, 1, block.timestamp + 60);
        } else {
            zap.zapEthAndBond{value: ethIn}(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 1, block.timestamp + 60);
        }

        assertEq(ethBefore - payer.balance, ethIn);
        assertEq(address(zap).balance, 0);
        assertEq(eph.balanceOf(address(zap)), 0);
    }
}
