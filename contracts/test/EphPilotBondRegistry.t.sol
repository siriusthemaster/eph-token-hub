// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {MockEPH} from "../src/mocks/MockEPH.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphPilotBondRegistry} from "../src/EphPilotBondRegistry.sol";

/// @title EphPilotBondRegistryTest
/// @notice Cap, allowlist, timelocked governance and delayed slashing for the capped bond pilot.
contract EphPilotBondRegistryTest is Test {
    MockEPH internal eph;
    EphInsuranceReserveVault internal insurance;
    EphPilotBondRegistry internal bonds;
    TimelockController internal timelock;

    address internal safe = address(0x52411Ff527c9d9F8d7EC84Aa553D287328111C09);
    address internal deployer = address(0xDE);
    address internal walletA = address(0xA1);
    address internal walletB = address(0xB2);
    address internal outsider = address(0xBAD);

    uint256 internal constant CAP = 100_000 ether;

    function setUp() public {
        vm.warp(1_800_000_000);
        eph = new MockEPH(1_000_000_000 ether);

        address[] memory proposers = new address[](1);
        proposers[0] = safe;
        address[] memory executors = new address[](1);
        executors[0] = safe;
        vm.prank(deployer);
        timelock = new TimelockController(48 hours, proposers, executors, address(0));

        vm.startPrank(deployer);
        insurance = new EphInsuranceReserveVault(IERC20(address(eph)), deployer);
        address[] memory allow = new address[](2);
        allow[0] = walletA;
        allow[1] = walletB;
        bonds = new EphPilotBondRegistry(IERC20(address(eph)), address(insurance), deployer, safe, allow);
        insurance.setBondRegistry(address(bonds));
        insurance.transferGovernance(address(timelock));
        bonds.transferGovernance(address(timelock));
        vm.stopPrank();

        _timelockCall(address(insurance), abi.encodeCall(EphInsuranceReserveVault.acceptGovernance, ()));
        _timelockCall(address(bonds), abi.encodeCall(EphPilotBondRegistry.acceptGovernance, ()));

        address[3] memory users = [walletA, walletB, outsider];
        for (uint256 i = 0; i < users.length; i++) {
            eph.transfer(users[i], 1_000_000 ether);
            vm.prank(users[i]);
            eph.approve(address(bonds), type(uint256).max);
        }
    }

    /// @dev Safe schedules on the timelock, waits 48h, Safe executes.
    function _timelockCall(address target, bytes memory data) internal {
        vm.prank(safe);
        timelock.schedule(target, 0, data, bytes32(0), bytes32(0), 48 hours);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(safe);
        timelock.execute(target, 0, data, bytes32(0), bytes32(0));
    }

    function _bond(address who, EphPilotBondRegistry.OperatorRole role, uint256 amount) internal {
        vm.prank(who);
        bonds.bond(role, amount);
    }

    // ------------------------------------------------------------ setup

    function test_governanceIsTimelockAndSlasherFollows() public view {
        assertEq(bonds.governance(), address(timelock));
        assertEq(bonds.slasher(), address(timelock));
        assertEq(insurance.governance(), address(timelock));
        assertEq(insurance.guardian(), address(timelock));
        assertEq(bonds.capGuardian(), safe);
        assertEq(timelock.getMinDelay(), 48 hours);
        assertTrue(timelock.hasRole(timelock.PROPOSER_ROLE(), safe));
        assertFalse(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), deployer));
        assertFalse(timelock.hasRole(timelock.PROPOSER_ROLE(), deployer));
        assertEq(bonds.bondCap(), CAP);
        assertTrue(bonds.allowlistEnabled());
        assertEq(bonds.maxSlashBps(), 5_000);
        assertEq(bonds.minBondOf(2), 10_000 ether);
        assertEq(bonds.minBondOf(0), 5_000 ether);
    }

    // -------------------------------------------------------------- cap

    function test_capBlocksBondAbove100k() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 60_000 ether);
        _bond(walletB, EphPilotBondRegistry.OperatorRole.ZK_PROVER_ASP, 40_000 ether);
        assertEq(bonds.totalBonded(), CAP);
        assertEq(bonds.remainingCap(), 0);
        vm.prank(walletA);
        vm.expectRevert(abi.encodeWithSelector(EphPilotBondRegistry.BondCapExceeded.selector, CAP + 1, CAP));
        bonds.bond(EphPilotBondRegistry.OperatorRole.PIR_NODE, 1);
    }

    function test_capCountsUnbondingBonds() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 100_000 ether);
        vm.prank(walletA);
        bonds.requestUnbond(EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 50_000 ether);
        assertEq(bonds.totalBonded(), CAP);
        vm.prank(walletB);
        vm.expectRevert(abi.encodeWithSelector(EphPilotBondRegistry.BondCapExceeded.selector, CAP + 1 ether, CAP));
        bonds.bond(EphPilotBondRegistry.OperatorRole.PIR_NODE, 1 ether);

        vm.warp(block.timestamp + 7 days);
        vm.prank(walletA);
        bonds.completeUnbond(EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702);
        assertEq(bonds.remainingCap(), 50_000 ether);
        _bond(walletB, EphPilotBondRegistry.OperatorRole.PIR_NODE, 50_000 ether);
        assertEq(bonds.totalBonded(), CAP);
    }

    function test_bondForCannotBypassCap() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 100_000 ether);
        vm.prank(walletA);
        vm.expectRevert(abi.encodeWithSelector(EphPilotBondRegistry.BondCapExceeded.selector, CAP + 1 ether, CAP));
        bonds.bondFor(walletB, EphPilotBondRegistry.OperatorRole.PIR_NODE, 1 ether);
    }

    function test_guardianCanOnlyLowerCap() public {
        vm.prank(safe);
        bonds.lowerBondCap(50_000 ether);
        assertEq(bonds.bondCap(), 50_000 ether);

        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(EphPilotBondRegistry.CapNotLower.selector, 50_000 ether, 60_000 ether));
        bonds.lowerBondCap(60_000 ether);

        vm.prank(safe);
        vm.expectRevert(EphPilotBondRegistry.NotGovernance.selector);
        bonds.raiseBondCap(80_000 ether);

        vm.prank(deployer);
        vm.expectRevert(EphPilotBondRegistry.NotCapAdmin.selector);
        bonds.lowerBondCap(10_000 ether);
    }

    function test_capCannotBeLoweredBelowTotalBonded() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 30_000 ether);
        vm.prank(safe);
        vm.expectRevert(
            abi.encodeWithSelector(EphPilotBondRegistry.CapBelowTotalBonded.selector, 20_000 ether, 30_000 ether)
        );
        bonds.lowerBondCap(20_000 ether);
    }

    function test_raiseCapOnlyThroughTimelock() public {
        bytes memory data = abi.encodeCall(EphPilotBondRegistry.raiseBondCap, (150_000 ether));
        vm.prank(safe);
        vm.expectRevert(EphPilotBondRegistry.NotGovernance.selector);
        bonds.raiseBondCap(150_000 ether);

        vm.prank(safe);
        timelock.schedule(address(bonds), 0, data, bytes32(0), bytes32(0), 48 hours);
        vm.warp(block.timestamp + 48 hours - 1);
        vm.prank(safe);
        vm.expectRevert();
        timelock.execute(address(bonds), 0, data, bytes32(0), bytes32(0));
        vm.warp(block.timestamp + 1);
        vm.prank(safe);
        timelock.execute(address(bonds), 0, data, bytes32(0), bytes32(0));
        assertEq(bonds.bondCap(), 150_000 ether);

        vm.prank(address(timelock));
        vm.expectRevert(
            abi.encodeWithSelector(EphPilotBondRegistry.CapNotHigher.selector, 150_000 ether, 150_000 ether)
        );
        bonds.raiseBondCap(150_000 ether);
    }

    // -------------------------------------------------------- allowlist

    function test_allowlistBlocksOutsider() public {
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(EphPilotBondRegistry.NotAllowlisted.selector, outsider));
        bonds.bond(EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 5_000 ether);
    }

    function test_bondForChecksPayerAndOperator() public {
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(EphPilotBondRegistry.NotAllowlisted.selector, outsider));
        bonds.bondFor(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 5_000 ether);

        vm.prank(walletA);
        vm.expectRevert(abi.encodeWithSelector(EphPilotBondRegistry.NotAllowlisted.selector, outsider));
        bonds.bondFor(outsider, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 5_000 ether);

        vm.prank(walletA);
        bonds.bondFor(walletB, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 5_000 ether);
        assertEq(bonds.activeBondOf(walletB, 0), 5_000 ether);
    }

    function test_allowlistChangesOnlyThroughGovernance() public {
        vm.prank(safe);
        vm.expectRevert(EphPilotBondRegistry.NotGovernance.selector);
        bonds.setAllowlisted(outsider, true);

        _timelockCall(address(bonds), abi.encodeCall(EphPilotBondRegistry.setAllowlisted, (outsider, true)));
        assertTrue(bonds.canBond(outsider));
        _bond(outsider, EphPilotBondRegistry.OperatorRole.XMSS_WITNESS, 5_000 ether);

        _timelockCall(address(bonds), abi.encodeCall(EphPilotBondRegistry.setAllowlisted, (outsider, false)));
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(EphPilotBondRegistry.NotAllowlisted.selector, outsider));
        bonds.bond(EphPilotBondRegistry.OperatorRole.XMSS_WITNESS, 1 ether);
    }

    function test_removedWalletCanStillWithdraw() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 5_000 ether);
        _timelockCall(address(bonds), abi.encodeCall(EphPilotBondRegistry.setAllowlisted, (walletA, false)));
        vm.prank(walletA);
        bonds.requestUnbond(EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 5_000 ether);
        vm.warp(block.timestamp + 7 days);
        vm.prank(walletA);
        bonds.completeUnbond(EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702);
        assertEq(bonds.totalBonded(), 0);
    }

    function test_openingAllowlistOnlyThroughGovernance() public {
        vm.prank(safe);
        vm.expectRevert(EphPilotBondRegistry.NotGovernance.selector);
        bonds.setAllowlistEnabled(false);
        _timelockCall(address(bonds), abi.encodeCall(EphPilotBondRegistry.setAllowlistEnabled, (false)));
        _bond(outsider, EphPilotBondRegistry.OperatorRole.PIR_NODE, 5_000 ether);
        assertEq(bonds.totalBonded(), 5_000 ether);
    }

    // --------------------------------------------------------- timelock

    function test_deployerAndSafeCannotSlashOrChangeParamsDirectly() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 5_000 ether);
        address[2] memory callers = [deployer, safe];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.startPrank(callers[i]);
            vm.expectRevert(EphPilotBondRegistry.NotSlasher.selector);
            bonds.requestSlash(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 1_000, bytes32("e"));
            vm.expectRevert(EphPilotBondRegistry.NotGovernance.selector);
            bonds.setMinBond(EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 1 ether);
            vm.expectRevert(EphPilotBondRegistry.NotGovernance.selector);
            bonds.setSlasher(callers[i]);
            vm.stopPrank();
        }
    }

    function test_timelockDelayIsEnforcedForSlashRequest() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 5_000 ether);
        bytes memory data = abi.encodeCall(
            EphPilotBondRegistry.requestSlash,
            (walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 1_000, bytes32("e"))
        );
        vm.prank(deployer);
        vm.expectRevert();
        timelock.schedule(address(bonds), 0, data, bytes32(0), bytes32(0), 48 hours);

        vm.prank(safe);
        vm.expectRevert();
        timelock.schedule(address(bonds), 0, data, bytes32(0), bytes32(0), 47 hours);

        vm.prank(safe);
        timelock.schedule(address(bonds), 0, data, bytes32(0), bytes32(0), 48 hours);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(safe);
        timelock.execute(address(bonds), 0, data, bytes32(0), bytes32(0));
        assertEq(bonds.slashRequestCount(), 1);
        assertEq(bonds.totalSlashed(), 0);
    }

    // ------------------------------------------------------ slash delay

    function _requestSlash(address op, EphPilotBondRegistry.OperatorRole role, uint16 bps) internal returns (uint256) {
        vm.prank(address(timelock));
        return bonds.requestSlash(op, role, bps, keccak256("evidence"));
    }

    function test_slashIsNotInstantAndGoesToInsurance() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 10_000 ether);
        uint256 id = _requestSlash(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 5_000);
        assertEq(bonds.totalBonded(), 10_000 ether);

        vm.prank(address(timelock));
        vm.expectRevert();
        bonds.executeSlash(id);

        vm.warp(block.timestamp + 3 days - 1);
        vm.prank(address(timelock));
        vm.expectRevert();
        bonds.executeSlash(id);

        vm.warp(block.timestamp + 1);
        vm.prank(address(timelock));
        uint256 slashed = bonds.executeSlash(id);
        assertEq(slashed, 5_000 ether);
        assertEq(bonds.totalBonded(), 5_000 ether);
        assertEq(bonds.totalSlashed(), 5_000 ether);
        assertEq(eph.balanceOf(address(insurance)), 5_000 ether);
        assertEq(insurance.totalSlashedEPH(), 5_000 ether);
        assertEq(eph.balanceOf(address(bonds)), 5_000 ether);
        assertEq(eph.totalSupply(), 1_000_000_000 ether);
        assertEq(eph.allowance(address(bonds), address(insurance)), 0);
    }

    function test_maxSlashPerEventIsHalf() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 10_000 ether);
        vm.prank(address(timelock));
        vm.expectRevert(EphPilotBondRegistry.InvalidSlashBps.selector);
        bonds.requestSlash(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 5_001, bytes32("e"));

        _timelockCall(address(bonds), abi.encodeCall(EphPilotBondRegistry.lowerMaxSlashBps, (2_500)));
        assertEq(bonds.maxSlashBps(), 2_500);
        vm.prank(address(timelock));
        vm.expectRevert(EphPilotBondRegistry.InvalidSlashBps.selector);
        bonds.requestSlash(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 2_501, bytes32("e"));
    }

    function test_loweredMaxAppliesToPendingRequest() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 10_000 ether);
        uint256 id = _requestSlash(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 5_000);
        vm.prank(address(timelock));
        bonds.lowerMaxSlashBps(1_000);
        vm.warp(block.timestamp + 3 days);
        vm.prank(address(timelock));
        assertEq(bonds.executeSlash(id), 1_000 ether);
    }

    function test_pendingSlashBlocksWithdrawal() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 10_000 ether);
        vm.prank(walletA);
        bonds.requestUnbond(EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 10_000 ether);
        uint256 id = _requestSlash(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 5_000);
        vm.warp(block.timestamp + 7 days);
        vm.prank(walletA);
        vm.expectRevert(abi.encodeWithSelector(EphPilotBondRegistry.SlashPending.selector, id));
        bonds.completeUnbond(EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702);

        // Slash still reaches the unbonding amount.
        vm.prank(address(timelock));
        assertEq(bonds.executeSlash(id), 5_000 ether);
        vm.prank(walletA);
        assertEq(bonds.completeUnbond(EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702), 5_000 ether);
    }

    function test_operatorChallengeIsRecordedAndGovernanceCanCancel() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 10_000 ether);
        uint256 id = _requestSlash(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 2_500);

        vm.prank(walletB);
        vm.expectRevert(EphPilotBondRegistry.NotOperator.selector);
        bonds.challengeSlash(id, keccak256("response"));
        vm.prank(walletA);
        bonds.challengeSlash(id, keccak256("response"));

        vm.prank(address(timelock));
        bonds.cancelSlash(id);
        vm.warp(block.timestamp + 3 days);
        vm.prank(address(timelock));
        vm.expectRevert(abi.encodeWithSelector(EphPilotBondRegistry.SlashNotPending.selector, id));
        bonds.executeSlash(id);
        assertEq(bonds.totalBonded(), 10_000 ether);
    }

    function test_slasherCannotCancel() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 10_000 ether);
        vm.prank(address(timelock));
        bonds.setSlasher(walletB);
        vm.prank(walletB);
        uint256 id = bonds.requestSlash(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 1_000, bytes32("e"));
        vm.prank(walletB);
        vm.expectRevert(EphPilotBondRegistry.NotGovernance.selector);
        bonds.cancelSlash(id);
    }

    function test_unexecutedSlashExpiresAndUnblocksWithdrawal() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 10_000 ether);
        uint256 id = _requestSlash(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 1_000);
        vm.warp(block.timestamp + 3 days + 7 days + 1);
        vm.prank(address(timelock));
        vm.expectRevert();
        bonds.executeSlash(id);
        bonds.expireSlash(id);
        assertEq(bonds.pendingSlashOf(walletA, 0), 0);

        vm.prank(walletA);
        bonds.requestUnbond(EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 10_000 ether);
        vm.warp(block.timestamp + 7 days);
        vm.prank(walletA);
        bonds.completeUnbond(EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702);
        assertEq(bonds.totalBonded(), 0);
    }

    function test_onePendingSlashPerRole() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 10_000 ether);
        uint256 id = _requestSlash(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 1_000);
        vm.prank(address(timelock));
        vm.expectRevert(abi.encodeWithSelector(EphPilotBondRegistry.SlashAlreadyPending.selector, id));
        bonds.requestSlash(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 1_000, bytes32("e"));
    }

    function test_outsiderCannotExecuteSlash() public {
        _bond(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 10_000 ether);
        uint256 id = _requestSlash(walletA, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 1_000);
        vm.warp(block.timestamp + 3 days);
        vm.prank(outsider);
        vm.expectRevert(EphPilotBondRegistry.NotSlasher.selector);
        bonds.executeSlash(id);
    }

    function testFuzz_slashNeverExceedsHalfAndConservesSupply(uint96 amount, uint16 bps) public {
        amount = uint96(bound(amount, 1 ether, 100_000 ether));
        bps = uint16(bound(bps, 1, 5_000));
        _bond(walletA, EphPilotBondRegistry.OperatorRole.ZK_PROVER_ASP, amount);
        uint256 id = _requestSlash(walletA, EphPilotBondRegistry.OperatorRole.ZK_PROVER_ASP, bps);
        vm.warp(block.timestamp + 3 days);
        vm.prank(address(timelock));
        uint256 slashed = bonds.executeSlash(id);
        assertLe(slashed, uint256(amount) / 2);
        assertEq(eph.balanceOf(address(insurance)), slashed);
        assertEq(eph.balanceOf(address(bonds)) + eph.balanceOf(address(insurance)), amount);
        assertEq(bonds.bondedBalance(), bonds.totalBonded());
        assertEq(eph.totalSupply(), 1_000_000_000 ether);
    }

    function testFuzz_capNeverExceeded(uint96 a, uint96 b) public {
        a = uint96(bound(a, 1, 200_000 ether));
        b = uint96(bound(b, 1, 200_000 ether));
        vm.prank(walletA);
        try bonds.bond(EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, a) {} catch {}
        vm.prank(walletB);
        try bonds.bond(EphPilotBondRegistry.OperatorRole.PIR_NODE, b) {} catch {}
        assertLe(bonds.totalBonded(), bonds.bondCap());
        assertEq(bonds.bondedBalance(), bonds.totalBonded());
    }
}
