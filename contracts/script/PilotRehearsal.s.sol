// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphPilotBondRegistry} from "../src/EphPilotBondRegistry.sol";

interface IMockMint {
    function mint(address to, uint256 amount) external;
}

/// @title PilotRehearsal
/// @notice Runs the capped bond pilot flow against already deployed pilot contracts:
///         mint mock EPH (Sepolia/Anvil only), allowlist the test wallet through the timelock,
///         bond, request slash through the timelock, execute after the 3 day notice.
/// @dev Steps (PILOT_STEP):
///      accept    - timelock accepts governance on registry and insurance (after 48h)
///      allowlist - timelock allowlists PILOT_TEST_WALLET (after 48h)
///      bond      - test wallet approves and bonds PILOT_BOND_AMOUNT (default 5,000)
///      slash     - timelock requests a 50% slash of the test wallet relayer bond (after 48h)
///      execute   - timelock executes the slash (after the 3 day notice)
///      schedule  - only schedules the timelock operation for accept/allowlist/slash
///      perform   - only executes a previously scheduled operation
///      On Anvil the waits are done with evm_increaseTime. On Sepolia they are real waits,
///      unless PILOT_SKIP_TIMELOCK_WAIT=true is used only on a local chain.
///      Broadcasting a timelock call needs the Safe signer. For a Sepolia rehearsal where the
///      Safe does not exist, deploy with PILOT_SAFE=<throwaway address> and set PILOT_TIMELOCK_KEY
///      by using --account of that throwaway. This script uses msg.sender from --account.
contract PilotRehearsal is Script {
    error WrongChain(uint256 chainId);
    error UnknownStep(string step);

    function run() external {
        uint256 cid = block.chainid;
        if (cid != 11155111 && cid != 31337) revert WrongChain(cid);
        string memory step = vm.envString("PILOT_STEP");
        address registry = vm.envAddress("PILOT_REGISTRY");
        address insurance = vm.envAddress("PILOT_INSURANCE");
        address timelock = vm.envAddress("PILOT_TIMELOCK");
        address token = vm.envAddress("PILOT_TOKEN");
        address wallet = vm.envOr("PILOT_TEST_WALLET", msg.sender);
        uint256 amount = vm.envOr("PILOT_BOND_AMOUNT", uint256(5_000 ether));

        if (_eq(step, "mint")) {
            vm.startBroadcast();
            IMockMint(token).mint(wallet, 1_000_000 ether);
            vm.stopBroadcast();
        } else if (_eq(step, "accept")) {
            _viaTimelock(timelock, registry, abi.encodeCall(EphPilotBondRegistry.acceptGovernance, ()));
            _viaTimelock(timelock, insurance, abi.encodeCall(EphInsuranceReserveVault.acceptGovernance, ()));
        } else if (_eq(step, "allowlist")) {
            _viaTimelock(timelock, registry, abi.encodeCall(EphPilotBondRegistry.setAllowlisted, (wallet, true)));
        } else if (_eq(step, "bond")) {
            vm.startBroadcast();
            IERC20(token).approve(registry, amount);
            EphPilotBondRegistry(registry).bond(EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, amount);
            vm.stopBroadcast();
        } else if (_eq(step, "slash")) {
            _viaTimelock(
                timelock,
                registry,
                abi.encodeCall(
                    EphPilotBondRegistry.requestSlash,
                    (wallet, EphPilotBondRegistry.OperatorRole.RELAYER_8141_7702, 5_000, keccak256("pilot-rehearsal"))
                )
            );
        } else if (_eq(step, "execute")) {
            uint256 id = vm.envUint("PILOT_SLASH_ID");
            _viaTimelock(timelock, registry, abi.encodeCall(EphPilotBondRegistry.executeSlash, (id)));
        } else {
            revert UnknownStep(step);
        }

        EphPilotBondRegistry reg = EphPilotBondRegistry(registry);
        console2.log("step", step);
        console2.log("registry governance", reg.governance());
        console2.log("registry slasher", reg.slasher());
        console2.log("bondCap", reg.bondCap() / 1 ether);
        console2.log("totalBonded", reg.totalBonded() / 1 ether);
        console2.log("totalSlashed", reg.totalSlashed() / 1 ether);
        console2.log("wallet active relayer bond", reg.activeBondOf(wallet, 0) / 1 ether);
        console2.log("insurance EPH", IERC20(token).balanceOf(insurance) / 1 ether);
        console2.log("slashRequestCount", reg.slashRequestCount());
    }

    function _viaTimelock(address timelock, address target, bytes memory data) internal {
        TimelockController tl = TimelockController(payable(timelock));
        uint256 delay = tl.getMinDelay();
        vm.startBroadcast();
        tl.schedule(target, 0, data, bytes32(0), bytes32(0), delay);
        vm.stopBroadcast();
        if (block.chainid == 31337 || vm.envOr("PILOT_ANVIL_WARP", false)) {
            vm.warp(block.timestamp + delay);
        }
        vm.startBroadcast();
        tl.execute(target, 0, data, bytes32(0), bytes32(0));
        vm.stopBroadcast();
    }

    function _eq(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
