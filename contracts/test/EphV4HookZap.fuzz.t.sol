// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EphLayerBase} from "./EphLayerBase.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IPoolManagerV4} from "../src/interfaces/IPoolManagerV4.sol";
import {EphV4HookZap} from "../src/EphV4HookZap.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {MockPoolManagerV4} from "./mocks/MockPoolManagerV4.sol";

contract EphV4HookZapFuzzTest is EphLayerBase {
    MockPoolManagerV4 internal pm;
    EphV4HookZap internal zap;
    EphInsuranceReserveVault internal ins5040;
    EphFeeYieldStakingVault internal stake5040;
    EphFeeRouter internal router5040;

    address internal constant LIVE_HOOK = 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc;

    function setUp() public {
        _deployLayer();
        pm = new MockPoolManagerV4(10_000_000);
        eph.transfer(address(pm), 500_000_000 ether);

        IPoolManagerV4.PoolKey memory key = IPoolManagerV4.PoolKey({
            currency0: address(0),
            currency1: address(eph),
            fee: 0,
            tickSpacing: 60,
            hooks: LIVE_HOOK
        });

        zap = new EphV4HookZap(IPoolManagerV4(address(pm)), IERC20(address(eph)), staking, bonds, key);

        // Fresh 50% operators / 40% stakers / 10% insurance setup
        ins5040 = new EphInsuranceReserveVault(IERC20(address(eph)), governance);
        stake5040 = new EphFeeYieldStakingVault(IERC20(address(eph)), governance);
        router5040 = new EphFeeRouter(
            IERC20(address(eph)),
            address(stake5040),
            address(ins5040),
            governance,
            5_000, // 50% operators
            4_000, // 40% stakers
            1_000  // 10% insurance
        );

        vm.startPrank(governance);
        router.setBuybackZap(address(zap));
        ins5040.setFeeRouter(address(router5040));
        stake5040.setFeeRouter(address(router5040));
        router5040.setBuybackZap(address(zap));
        vm.stopPrank();
    }

    function testFuzz_ZapEthAndStakeConservesAndZeroBurn(uint96 ethInRaw, uint8 tierRaw) public {
        uint256 ethIn = bound(uint256(ethInRaw), 1e12, 10 ether);
        EphFeeYieldStakingVault.LockTier tier = EphFeeYieldStakingVault.LockTier(tierRaw % 3);
        uint256 supplyBefore = eph.totalSupply();

        vm.deal(alice, ethIn);
        vm.prank(alice);
        (uint256 ephOut,) = zap.zapEthAndStake{value: ethIn}(tier, 1, block.timestamp + 10);

        assertGt(ephOut, 0);
        assertEq(staking.totalStakedOf(alice), ephOut);
        assertEq(eph.balanceOf(address(zap)), 0);
        assertEq(address(zap).balance, 0);
        assertEq(eph.totalSupply(), supplyBefore);
        assertEq(eph.balanceOf(address(0xdead)), 0);
    }

    function testFuzz_ZapEthAndBondConservesAndZeroBurn(uint96 ethInRaw, uint8 roleRaw) public {
        uint256 ethIn = bound(uint256(ethInRaw), 1e12, 10 ether);
        EphOperatorBondRegistry.OperatorRole role = EphOperatorBondRegistry.OperatorRole(roleRaw % 5);
        uint256 supplyBefore = eph.totalSupply();

        vm.deal(bob, ethIn);
        vm.prank(bob);
        uint256 ephOut = zap.zapEthAndBond{value: ethIn}(role, 1, block.timestamp + 10);

        assertGt(ephOut, 0);
        assertEq(bonds.activeBondOf(bob, uint8(role)), ephOut);
        assertEq(eph.balanceOf(address(zap)), 0);
        assertEq(eph.totalSupply(), supplyBefore);
        assertEq(eph.balanceOf(address(0xdead)), 0);
    }

    function testFuzz_BuybackAndStakeSplitsExactly504010(uint96 ethInRaw) public {
        uint256 ethIn = bound(uint256(ethInRaw), 1e12, 10 ether);
        uint256 supplyBefore = eph.totalSupply();

        vm.deal(payer, ethIn);
        vm.prank(payer);
        uint256 bought = router5040.routeEthFeesWithBuyback{value: ethIn}(
            EphFeeRouter.FeeSource.PRIVATE_X402,
            1,
            block.timestamp + 10
        );

        uint256 opShare = (bought * 5_000) / 10_000;
        uint256 stakerShare = (bought * 4_000) / 10_000;
        uint256 insShare = bought - opShare - stakerShare;

        assertEq(router5040.operatorPoolEph(), opShare);
        assertEq(eph.balanceOf(address(stake5040)), stakerShare);
        assertEq(eph.balanceOf(address(ins5040)), insShare);
        assertEq(opShare + stakerShare + insShare, bought);
        assertEq(eph.totalSupply(), supplyBefore);
        assertEq(eph.balanceOf(address(0xdead)), 0);
    }

    function testFuzz_SlippageGuardAlwaysEnforced(uint96 ethInRaw, uint64 extraRaw) public {
        uint256 ethIn = bound(uint256(ethInRaw), 1e12, 5 ether);
        uint256 extra = bound(uint256(extraRaw), 1, 1e18);
        uint256 expectedOut = ((ethIn - (ethIn * 200) / 10_000)) * 10_000_000;

        vm.deal(alice, ethIn);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(EphV4HookZap.InsufficientOutput.selector, expectedOut, expectedOut + extra)
        );
        zap.zapEthAndStake{value: ethIn}(
            EphFeeYieldStakingVault.LockTier.FLEXIBLE,
            expectedOut + extra,
            block.timestamp + 10
        );
    }
}
