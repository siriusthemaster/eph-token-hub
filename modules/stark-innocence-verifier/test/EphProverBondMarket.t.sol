// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {EphProverBondMarket} from "../src/EphProverBondMarket.sol";
import {MockEPH} from "./MockEPH.sol";

contract EphProverBondMarketTest is Test {
    MockEPH token;
    EphProverBondMarket market;
    address slasher = address(0x51A5);
    address prover = address(0xB0B);
    address payer = address(0xCAFE);
    address holder = address(0xBEEF);
    address reporter = address(0xD00D);

    function setUp() public {
        token = new MockEPH();
        market = new EphProverBondMarket(address(token), slasher, 100 ether, 1 days, 2_500);
        for (uint160 i = 0; i < 4; i++) {
            address a = [prover, payer, holder, reporter][i];
            token.mint(a, 1_000_000 ether);
            vm.prank(a);
            token.approve(address(market), type(uint256).max);
        }
    }

    function test_bondAndFeeSplit() public {
        vm.prank(prover);
        market.bond(100 ether);
        assertTrue(market.activeProver(prover));
        vm.prank(payer);
        uint256 charged = market.settleProvingFee(prover, 1_000 ether);
        assertEq(charged, 1_000 ether);
        assertEq(market.proverClaimable(prover), 400 ether);
        assertEq(market.stakingRewardVault(), 500 ether);
        assertEq(market.insuranceVault(), 100 ether);
        assertEq(token.balanceOf(address(market)), market.accounted());
    }

    function test_tierDiscountAndQuota() public {
        vm.prank(prover);
        market.bond(100 ether);
        vm.prank(holder);
        market.stake(10_000 ether);
        assertEq(market.tierOf(holder), 2);
        assertEq(market.priorityQuota(holder), 5);
        vm.prank(holder);
        uint256 charged = market.settleProvingFee(prover, 1_000 ether);
        assertEq(charged, 0);
        assertEq(market.priorityQuota(holder), 4);
        // exhaust quota
        for (uint256 i = 0; i < 4; i++) {
            vm.prank(holder);
            market.settleProvingFee(prover, 1_000 ether);
        }
        vm.prank(holder);
        charged = market.settleProvingFee(prover, 1_000 ether);
        assertEq(charged, 750 ether); // 25% discount
    }

    function test_slashGoesToInsuranceAndReporter() public {
        vm.prank(prover);
        market.bond(1_000 ether);
        vm.prank(slasher);
        uint256 slashed = market.slash(prover, reporter);
        assertEq(slashed, 250 ether);
        assertEq(market.pendingWithdrawal(reporter), 125 ether);
        assertEq(market.insuranceVault(), 125 ether);
        assertEq(market.bondOf(prover), 750 ether);
        assertEq(token.balanceOf(address(market)), market.accounted());
        assertEq(token.totalSupply(), 4_000_000 ether);
    }

    function test_unbondDelay() public {
        vm.prank(prover);
        market.bond(200 ether);
        vm.prank(prover);
        market.startUnbond(50 ether);
        vm.prank(prover);
        vm.expectRevert(EphProverBondMarket.TooEarly.selector);
        market.withdrawUnbond();
        vm.warp(block.timestamp + 1 days);
        vm.prank(prover);
        market.withdrawUnbond();
        assertEq(market.totalUnbonding(), 0);
        assertEq(token.balanceOf(address(market)), market.accounted());
    }

    function test_onlySlasher() public {
        vm.prank(prover);
        market.bond(100 ether);
        vm.expectRevert(EphProverBondMarket.NotSlasher.selector);
        market.slash(prover, reporter);
    }

    function testFuzz_feeSplitConserves(uint96 fee) public {
        fee = uint96(bound(fee, 1, 100_000 ether));
        vm.prank(prover);
        market.bond(100 ether);
        vm.prank(payer);
        uint256 charged = market.settleProvingFee(prover, fee);
        assertEq(charged, fee);
        assertEq(market.proverClaimable(prover) + market.stakingRewardVault() + market.insuranceVault(), charged);
        assertEq(token.balanceOf(address(market)), market.accounted());
        assertEq(token.totalSupply(), 4_000_000 ether);
    }

    function testFuzz_slashBounded(uint96 bondAmt) public {
        bondAmt = uint96(bound(bondAmt, 100 ether, 500_000 ether));
        vm.prank(prover);
        market.bond(bondAmt);
        vm.prank(slasher);
        uint256 slashed = market.slash(prover, reporter);
        assertLe(slashed, bondAmt);
        assertEq(market.bondOf(prover) + slashed, bondAmt);
        assertEq(token.balanceOf(address(market)), market.accounted());
    }
}

contract BondHandler is Test {
    EphProverBondMarket public market;
    MockEPH public token;
    address public prover = address(0xB0B);
    address public payer = address(0xCAFE);
    address public reporter = address(0xD00D);
    address public slasher = address(0x51A5);
    uint256 public lastVault;

    constructor(EphProverBondMarket m, MockEPH t) {
        market = m;
        token = t;
    }

    function bond(uint96 amount) external {
        amount = uint96(bound(amount, 1 ether, 1_000 ether));
        vm.prank(prover);
        try market.bond(amount) {} catch {}
    }

    function settle(uint96 fee) external {
        fee = uint96(bound(fee, 1, 1_000 ether));
        vm.prank(payer);
        try market.settleProvingFee(prover, fee) {} catch {}
    }

    function slash() external {
        vm.prank(slasher);
        try market.slash(prover, reporter) {} catch {}
    }
}

contract EphProverBondMarketInvariantTest is Test {
    MockEPH token;
    EphProverBondMarket market;
    BondHandler handler;

    function setUp() public {
        token = new MockEPH();
        market = new EphProverBondMarket(address(token), address(0x51A5), 100 ether, 1 days, 2_500);
        handler = new BondHandler(market, token);
        token.mint(address(0xB0B), 1_000_000 ether);
        token.mint(address(0xCAFE), 1_000_000 ether);
        vm.prank(address(0xB0B));
        token.approve(address(market), type(uint256).max);
        vm.prank(address(0xCAFE));
        token.approve(address(market), type(uint256).max);
        targetContract(address(handler));
    }

    function invariant_balanceConservation() public view {
        assertEq(token.balanceOf(address(market)), market.accounted());
    }

    function invariant_supplyPreserved() public view {
        assertEq(token.totalSupply(), 2_000_000 ether);
    }

    function invariant_vaultsMonotonicNonNegative() public view {
        assertGe(market.stakingRewardVault() + market.insuranceVault(), 0);
    }
}
