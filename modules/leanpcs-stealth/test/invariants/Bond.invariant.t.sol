// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {EphLeanPcsAggregatorBond} from "../../src/EphLeanPcsAggregatorBond.sol";
import {MockEPH} from "../MockEPH.sol";

contract BondHandler is Test {
    EphLeanPcsAggregatorBond public immutable BOND;
    MockEPH public immutable EPH;

    address[3] internal ops = [address(0xA66), address(0xBA7), address(0xC88)];
    address[4] internal users;

    uint256 public ghostSupply;
    uint256 public successfulFees;
    uint256 public successfulSlashes;

    constructor(EphLeanPcsAggregatorBond b, MockEPH e) {
        BOND = b;
        EPH = e;
        users = [address(0x1001), address(0x1002), address(0x1003), address(0x1004)];
        for (uint256 i = 0; i < ops.length; i++) {
            e.mint(ops[i], 1_000_000 ether);
            vm.prank(ops[i]);
            e.approve(address(b), type(uint256).max);
        }
        for (uint256 i = 0; i < users.length; i++) {
            e.mint(users[i], 200_000 ether);
            vm.prank(users[i]);
            e.approve(address(b), type(uint256).max);
        }
        ghostSupply = e.totalSupply();
    }

    function register(uint8 opSeed, uint96 amount, bool batcher) external {
        address op = ops[opSeed % ops.length];
        amount = uint96(bound(amount, 1_000 ether, 50_000 ether));
        vm.prank(op);
        try BOND.registerOperator(
            batcher ? EphLeanPcsAggregatorBond.Role.GasNoteBatcher : EphLeanPcsAggregatorBond.Role.Aggregator, amount
        ) {} catch {}
    }

    function stake(uint8 userSeed, uint96 amount) external {
        address u = users[userSeed % users.length];
        amount = uint96(bound(amount, 1, 150_000 ether));
        vm.prank(u);
        try BOND.stake(amount) {} catch {}
    }

    function unstake(uint8 userSeed, uint96 amount) external {
        address u = users[userSeed % users.length];
        amount = uint96(bound(amount, 1, 150_000 ether));
        vm.warp(block.timestamp + 1 days);
        vm.prank(u);
        try BOND.unstake(amount) {} catch {}
    }

    function refresh(uint8 userSeed) external {
        BOND.refreshQuota(users[userSeed % users.length]);
    }

    function routeFee(uint8 opSeed, uint8 userSeed, uint96 fee) external {
        address op = ops[opSeed % ops.length];
        address u = users[userSeed % users.length];
        fee = uint96(bound(fee, 1, 1_000 ether));
        vm.prank(u);
        try BOND.routeFee(op, fee) {
            successfulFees += 1;
        } catch {}
    }

    function slash(uint8 opSeed, bytes32 evidence) external {
        if (evidence == bytes32(0)) evidence = bytes32(uint256(1));
        vm.prank(BOND.SLASHER()); // only the slasher may slash
        try BOND.slash(ops[opSeed % ops.length], evidence, true) {
            successfulSlashes += 1;
        } catch {}
    }

    function unbond(uint8 opSeed, bool complete) external {
        address op = ops[opSeed % ops.length];
        vm.prank(op);
        if (!complete) {
            try BOND.startUnbond() {} catch {}
        } else {
            vm.warp(block.timestamp + 3 days);
            try BOND.completeUnbond() {} catch {}
        }
    }

    function claim(uint8 who) external {
        address a = who % 2 == 0 ? users[who % users.length] : ops[who % ops.length];
        vm.prank(a);
        try BOND.claimStakingRewards() {} catch {}
        vm.prank(a);
        try BOND.withdrawOperatorFees() {} catch {}
    }

    function compensate(uint8 userSeed, uint96 amount) external {
        amount = uint96(bound(amount, 1, 10_000 ether));
        try BOND.compensateFromReserve(users[userSeed % users.length], amount) {} catch {}
    }
}

contract BondInvariantTest is StdInvariant, Test {
    EphLeanPcsAggregatorBond internal bond;
    MockEPH internal eph;
    BondHandler internal handler;

    function setUp() public {
        MockEPH deployed = new MockEPH();
        vm.etch(0xc1A5D2A623C44408553Fe720570530e1710b9F46, address(deployed).code);
        eph = MockEPH(0xc1A5D2A623C44408553Fe720570530e1710b9F46);
        bond = new EphLeanPcsAggregatorBond();
        handler = new BondHandler(bond, eph);
        targetContract(address(handler));
    }

    /// @notice Every $EPH held by the bond contract belongs to exactly one accounted bucket.
    function invariant_bucketAccounting() public view {
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }

    /// @notice Total supply never changes: slashing and fees move tokens, never remove them.
    function invariant_supplyPreserved() public view {
        assertEq(eph.totalSupply(), handler.ghostSupply());
    }

    /// @notice Insurance reserve never exceeds slashed collateral plus routed fees.
    function invariant_reserveBounded() public view {
        assertLe(bond.insuranceReserve() + bond.totalCompensated(), bond.totalSlashed() + bond.totalFeesRouted());
    }
}

contract BondHandlerSanityTest is Test {
    function test_handlerReachesFeesAndSlashes() public {
        MockEPH deployed = new MockEPH();
        vm.etch(0xc1A5D2A623C44408553Fe720570530e1710b9F46, address(deployed).code);
        MockEPH eph = MockEPH(0xc1A5D2A623C44408553Fe720570530e1710b9F46);
        EphLeanPcsAggregatorBond bond = new EphLeanPcsAggregatorBond();
        BondHandler h = new BondHandler(bond, eph);
        h.register(0, 5_000 ether, false);
        h.stake(0, 20_000 ether);
        h.routeFee(0, 1, 100 ether);
        h.slash(0, keccak256("x"));
        h.compensate(1, 10 ether);
        assertEq(h.successfulFees(), 1);
        assertEq(h.successfulSlashes(), 1);
        assertEq(bond.contractBalance(), bond.accountedBalance());
    }
}
