// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {EphLayerBase} from "./EphLayerBase.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IPoolManagerV4} from "../src/interfaces/IPoolManagerV4.sol";
import {EphV4HookZap} from "../src/EphV4HookZap.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {MockPoolManagerV4} from "./mocks/MockPoolManagerV4.sol";

contract EphV4ZapHandler is Test {
    EphV4HookZap public zap;
    EphFeeRouter public router;
    EphFeeYieldStakingVault public staking;
    EphOperatorBondRegistry public bonds;

    address[] public actors;
    uint256 public ghostEthZapped;
    uint256 public ghostEphBought;

    constructor(
        EphV4HookZap zap_,
        EphFeeRouter router_,
        EphFeeYieldStakingVault staking_,
        EphOperatorBondRegistry bonds_,
        address[] memory actors_
    ) {
        zap = zap_;
        router = router_;
        staking = staking_;
        bonds = bonds_;
        actors = actors_;
    }

    function zapStake(uint256 actorSeed, uint96 ethRaw, uint8 tierRaw) external {
        address actor = actors[actorSeed % actors.length];
        uint256 ethIn = bound(uint256(ethRaw), 1e13, 0.5 ether);
        EphFeeYieldStakingVault.LockTier tier = EphFeeYieldStakingVault.LockTier(tierRaw % 3);
        vm.deal(actor, actor.balance + ethIn);
        vm.prank(actor);
        (uint256 ephOut,) = zap.zapEthAndStake{value: ethIn}(tier, 1, block.timestamp + 60);
        ghostEthZapped += ethIn;
        ghostEphBought += ephOut;
    }

    function zapBond(uint256 actorSeed, uint96 ethRaw, uint8 roleRaw) external {
        address actor = actors[actorSeed % actors.length];
        uint256 ethIn = bound(uint256(ethRaw), 1e13, 0.5 ether);
        EphOperatorBondRegistry.OperatorRole role = EphOperatorBondRegistry.OperatorRole(roleRaw % 5);
        if (bonds.unbondingOf(actor, uint8(role)) != 0) return;
        vm.deal(actor, actor.balance + ethIn);
        vm.prank(actor);
        uint256 ephOut = zap.zapEthAndBond{value: ethIn}(role, 1, block.timestamp + 60);
        ghostEthZapped += ethIn;
        ghostEphBought += ephOut;
    }

    function buybackFees(uint256 actorSeed, uint96 ethRaw, uint8 srcRaw) external {
        address actor = actors[actorSeed % actors.length];
        uint256 ethIn = bound(uint256(ethRaw), 1e13, 0.5 ether);
        EphFeeRouter.FeeSource src = EphFeeRouter.FeeSource(srcRaw % 4);
        vm.deal(actor, actor.balance + ethIn);
        vm.prank(actor);
        uint256 ephOut = router.routeEthFeesWithBuyback{value: ethIn}(src, 1, block.timestamp + 60);
        ghostEthZapped += ethIn;
        ghostEphBought += ephOut;
    }

    function warp(uint32 deltaRaw) external {
        uint256 delta = bound(uint256(deltaRaw), 1 hours, 15 days);
        vm.warp(block.timestamp + delta);
    }
}

contract EphV4HookZapInvariantTest is StdInvariant, EphLayerBase {
    MockPoolManagerV4 internal pm;
    EphV4HookZap internal zap;
    EphV4ZapHandler internal handler;
    uint256 internal initialSupply;

    function setUp() public {
        _deployLayer();
        initialSupply = eph.totalSupply();
        pm = new MockPoolManagerV4(1_000_000);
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

        address[] memory actors = new address[](3);
        actors[0] = alice;
        actors[1] = bob;
        actors[2] = carol;
        handler = new EphV4ZapHandler(zap, router, staking, bonds, actors);
        targetContract(address(handler));
    }

    function invariant_ZapHoldsZeroResidualBalances() public view {
        assertEq(eph.balanceOf(address(zap)), 0);
        assertEq(address(zap).balance, 0);
    }

    function invariant_TotalSupplyConstantAndZeroBurn() public view {
        assertEq(eph.totalSupply(), initialSupply);
        assertEq(eph.balanceOf(address(0xdead)), 0);
        assertEq(eph.balanceOf(address(0)), 0);
    }

    function invariant_ZapAccountingMatchesGhost() public view {
        assertEq(zap.totalEthZapped(), handler.ghostEthZapped());
        assertEq(zap.totalEphAcquired(), handler.ghostEphBought());
    }

    function invariant_VaultBalancesCoverAccounting() public view {
        assertGe(eph.balanceOf(address(staking)), staking.totalStaked());
        assertEq(eph.balanceOf(address(bonds)), bonds.totalBonded());
        assertEq(eph.balanceOf(address(router)), router.operatorPoolEph());
    }

    function invariant_ZeroResidualApprovals() public view {
        assertEq(eph.allowance(address(zap), address(staking)), 0);
        assertEq(eph.allowance(address(zap), address(bonds)), 0);
        assertEq(eph.allowance(address(router), address(staking)), 0);
        assertEq(eph.allowance(address(router), address(insurance)), 0);
    }
}
