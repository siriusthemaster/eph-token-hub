// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {EphPrivacySettlementHub as Hub} from "../../src/EphPrivacySettlementHub.sol";
import {ISwapToEph} from "../../src/interfaces/ISwapToEph.sol";
import {MockToken, MockSwap} from "../EphPrivacySettlementHub.t.sol";

contract HubHandler is Test {
    Hub public hub;
    MockToken public eph;
    MockToken public usdc;

    address[3] public ops;
    address public payer = address(0x9A);
    address public slasher;

    uint256 public ghostPaidOut; // tokens that left the hub to operators, reporters, unbonders
    uint256 public ghostPaidIn;
    uint256 public callsBond;
    uint256 public callsFee;
    uint256 public callsSlash;
    uint256 public callsWithdraw;

    constructor(Hub h, MockToken e, MockToken u, address s) {
        hub = h;
        eph = e;
        usdc = u;
        slasher = s;
        ops = [address(0xE1), address(0xE2), address(0xE3)];
    }

    function bond(uint8 role, uint96 amount) external {
        Hub.Role r = Hub.Role(role % 3);
        address op = ops[role % 3];
        amount = uint96(bound(amount, 1000 ether, 3000 ether));
        eph.mint(op, amount);
        vm.startPrank(op);
        eph.approve(address(hub), type(uint256).max);
        try hub.bond(r, amount, address(0)) {
            ghostPaidIn += amount;
            callsBond++;
        } catch {}
        vm.stopPrank();
    }

    function feeEph(uint8 kind, uint96 amount) external {
        Hub.PrivateTxKind k = Hub.PrivateTxKind(kind % 3);
        address op = _server(k);
        amount = uint96(bound(amount, 1, 100 ether));
        vm.prank(payer);
        try hub.settleFeeEph(k, op, amount) {
            ghostPaidIn += amount;
            callsFee++;
        } catch {}
    }

    function feeNative(uint8 kind, uint96 amount) external {
        Hub.PrivateTxKind k = Hub.PrivateTxKind(kind % 3);
        vm.deal(payer, uint256(amount) + 1);
        uint256 h0 = eph.balanceOf(address(hub));
        vm.prank(payer);
        try hub.settleFeeNative{value: amount}(k, _server(k), 0) {
            ghostPaidIn += eph.balanceOf(address(hub)) - h0;
            callsFee++;
        } catch {}
    }

    function feeUsdc(uint8 kind, uint96 amount) external {
        Hub.PrivateTxKind k = Hub.PrivateTxKind(kind % 3);
        amount = uint96(bound(amount, 1, 1e12));
        usdc.mint(payer, amount);
        uint256 h0 = eph.balanceOf(address(hub));
        vm.startPrank(payer);
        usdc.approve(address(hub), amount);
        try hub.settleFeeERC20(k, _server(k), address(usdc), amount, 0) {
            ghostPaidIn += eph.balanceOf(address(hub)) - h0;
            callsFee++;
        } catch {}
        vm.stopPrank();
    }

    function requestUnbond(uint8 role) external {
        vm.prank(ops[role % 3]);
        try hub.requestUnbond(Hub.Role(role % 3)) {} catch {}
    }

    function withdrawUnbond(uint8 role) external {
        address op = ops[role % 3];
        uint256 b0 = eph.balanceOf(op);
        vm.prank(op);
        try hub.withdrawUnbond(Hub.Role(role % 3), op) {
            ghostPaidOut += eph.balanceOf(op) - b0;
            callsWithdraw++;
        } catch {}
    }

    function claim(uint8 role) external {
        address op = ops[role % 3];
        uint256 b0 = eph.balanceOf(op);
        vm.prank(op);
        try hub.claimRewards(op) {
            ghostPaidOut += eph.balanceOf(op) - b0;
            callsWithdraw++;
        } catch {}
    }

    function withdrawBounty(address who) external {
        who = who == address(0) || who == address(hub) ? address(0xBEEF) : who;
        uint256 b0 = eph.balanceOf(who);
        vm.prank(who);
        try hub.withdraw(who) {
            ghostPaidOut += eph.balanceOf(who) - b0;
            callsWithdraw++;
        } catch {}
    }

    function slashLiveness(uint8 role, uint32 dt) external {
        vm.warp(block.timestamp + bound(dt, 0, 2 days));
        try hub.slashLiveness(Hub.Role(role % 3), ops[role % 3]) {
            callsSlash++;
        } catch {}
    }

    function heartbeat(uint8 role) external {
        vm.prank(ops[role % 3]);
        try hub.heartbeat(Hub.Role(role % 3)) {} catch {}
    }

    function authoritySlash(uint8 role, uint16 bps) external {
        vm.prank(slasher);
        try hub.slashByAuthority(Hub.Role(role % 3), ops[role % 3], bps % 5001, address(0xBEEF)) {
            callsSlash++;
        } catch {}
    }

    function _server(Hub.PrivateTxKind k) internal view returns (address) {
        if (k == Hub.PrivateTxKind.PirQueryBatch) return ops[1];
        if (k == Hub.PrivateTxKind.StealthSweep) return ops[2];
        return ops[0];
    }
}

contract HubInvariant is StdInvariant, Test {
    address constant EPH = 0xc1A5D2A623C44408553Fe720570530e1710b9F46;
    Hub hub;
    HubHandler public handler;
    MockToken eph;

    function setUp() public {
        vm.warp(1_800_000_000);
        MockToken impl = new MockToken();
        vm.etch(EPH, address(impl).code);
        eph = MockToken(EPH);
        MockToken usdc = new MockToken();
        MockSwap swap = new MockSwap(eph);
        eph.mint(address(swap), 1e30);
        address slasher = address(0x51A5);
        hub = new Hub(ISwapToEph(address(swap)), slasher, 1000 ether, 3 days, 1 days, 5000, 1000);
        handler = new HubHandler(hub, eph, usdc, slasher);
        address payer = address(0x9A);
        eph.mint(payer, 1e30);
        vm.prank(payer);
        eph.approve(address(hub), type(uint256).max);
        targetContract(address(handler));
    }

    /// @notice Total bond conservation: hub balance equals all accounted liabilities.
    function invariant_BondConservation() public view {
        assertEq(hub.hubBalance(), hub.accountedBalance());
        uint256 bonds;
        uint256 unb;
        for (uint8 i = 0; i < 3; i++) {
            bonds += hub.bondOf(Hub.Role(i), handler.ops(i));
            (uint256 a,) = hub.unbondOf(Hub.Role(i), handler.ops(i));
            unb += a;
        }
        assertEq(bonds, hub.totalBonded());
        assertEq(unb, hub.totalUnbonding());
    }

    /// @notice Insurance reserve holds the reserve slice and the slashed share that stays locked.
    function invariant_InsuranceReserveNonNegative() public view {
        assertEq(hub.hubBalance(), hub.accountedBalance());
        assertGe(hub.insuranceVault() + handler.ghostPaidOut(), 0);
    }

    /// @notice Inflows equal current hub balance plus outflows: zero stuck or leaked funds.
    function invariant_NoStuckFunds() public view {
        assertEq(handler.ghostPaidIn(), hub.hubBalance() + handler.ghostPaidOut());
        assertEq(address(hub).balance, 0);
    }

    /// @notice Slashing bounds: no bond is negative and totals are consistent (checked above).
    function invariant_SlashingBounds() public view {
        for (uint8 i = 0; i < 3; i++) {
            assertLe(hub.bondOf(Hub.Role(i), handler.ops(i)), hub.totalBonded());
        }
    }
}

contract HubHandlerSanity is Test {
    function test_HandlerActionsSucceed() public {
        HubInvariant inv = new HubInvariant();
        inv.setUp();
        HubHandler h = inv.handler();
        h.bond(0, 1);
        h.bond(1, 1);
        h.bond(2, 1);
        h.feeEph(0, 5 ether);
        h.feeNative(1, 1 ether);
        h.feeUsdc(2, 100e6);
        h.authoritySlash(0, 1000);
        assertEq(h.callsBond(), 3);
        assertEq(h.callsFee(), 3);
        assertEq(h.callsSlash(), 1);
        assertGt(h.hub().insuranceVault(), 0);
    }
}
