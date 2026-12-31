// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {MockEPH} from "../src/mocks/MockEPH.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphPilotBondRegistry} from "../src/EphPilotBondRegistry.sol";

/// @title DeployBondPilot
/// @notice Deploys ONLY the capped pilot set: OpenZeppelin TimelockController (48h),
///         EphInsuranceReserveVault and EphPilotBondRegistry. No staking vault, fee router,
///         quota oracle or zap.
/// @dev Chains: 1 (mainnet, real $EPH), 11155111 (Sepolia, deploys MockEPH), 31337 (local Anvil).
///      DEFAULTS TO DRY-RUN: nothing is broadcast unless EPH_ALLOW_BROADCAST=true AND
///        - chain 1: EPH_CONFIRM_MAINNET_DEPLOY == "DEPLOY-EPH-BOND-PILOT-MAINNET", or
///        - chain 11155111: EPH_CONFIRM_SEPOLIA_DEPLOY == "DEPLOY-EPH-BOND-PILOT-SEPOLIA", or
///        - chain 31337: local only.
///      The deployer wires the insurance vault and starts the two-step governance transfer of both
///      contracts to the timelock. The timelock must then call acceptGovernance on both, which the
///      Safe schedules and executes after 48h. Until acceptance the deployer is still governance.
///      Env: PILOT_SAFE (default 0x5241...1C09), PILOT_ALLOWLIST (comma separated, default the Safe),
///      PILOT_TIMELOCK_DELAY (default 172800), EPH_DEPLOY_OUT.
contract DeployBondPilot is Script {
    address public constant MAINNET_EPH = 0xc1A5D2A623C44408553Fe720570530e1710b9F46;
    address public constant MAINNET_SAFE = 0x52411Ff527c9d9F8d7EC84Aa553D287328111C09;
    uint256 public constant TIMELOCK_DELAY = 48 hours;

    error WrongChain(uint256 chainId);
    error MissingOnChainCode(address target);
    error BroadcastGuardNotSatisfied(string reason);
    error PostDeployCheckFailed(string reason);

    struct Out {
        address token;
        address timelock;
        address insurance;
        address registry;
        address safe;
        address deployer;
    }

    function run() external returns (Out memory o) {
        uint256 cid = block.chainid;
        if (cid != 1 && cid != 11155111 && cid != 31337) revert WrongChain(cid);
        bool broadcast = vm.envOr("EPH_ALLOW_BROADCAST", false);
        if (broadcast && cid == 1) {
            if (
                keccak256(bytes(vm.envOr("EPH_CONFIRM_MAINNET_DEPLOY", string(""))))
                    != keccak256("DEPLOY-EPH-BOND-PILOT-MAINNET")
            ) revert BroadcastGuardNotSatisfied("Set EPH_CONFIRM_MAINNET_DEPLOY=DEPLOY-EPH-BOND-PILOT-MAINNET");
        }
        if (broadcast && cid == 11155111) {
            if (
                keccak256(bytes(vm.envOr("EPH_CONFIRM_SEPOLIA_DEPLOY", string(""))))
                    != keccak256("DEPLOY-EPH-BOND-PILOT-SEPOLIA")
            ) revert BroadcastGuardNotSatisfied("Set EPH_CONFIRM_SEPOLIA_DEPLOY=DEPLOY-EPH-BOND-PILOT-SEPOLIA");
        }

        o.safe = vm.envOr("PILOT_SAFE", MAINNET_SAFE);
        o.deployer = vm.envOr("EPH_DEPLOYER", msg.sender);
        uint256 delay = vm.envOr("PILOT_TIMELOCK_DELAY", TIMELOCK_DELAY);
        address[] memory allow = vm.envOr("PILOT_ALLOWLIST", ",", new address[](0));
        if (allow.length == 0) {
            allow = new address[](1);
            allow[0] = o.safe;
        }

        if (broadcast) vm.startBroadcast();
        else vm.startPrank(o.deployer);

        if (cid == 1) {
            if (MAINNET_EPH.code.length == 0) revert MissingOnChainCode(MAINNET_EPH);
            o.token = MAINNET_EPH;
        } else {
            o.token = address(new MockEPH(1_000_000_000 ether));
        }

        address[] memory proposers = new address[](1);
        proposers[0] = o.safe;
        address[] memory executors = new address[](1);
        executors[0] = o.safe;
        o.timelock = address(new TimelockController(delay, proposers, executors, address(0)));

        EphInsuranceReserveVault ins = new EphInsuranceReserveVault(IERC20(o.token), o.deployer);
        EphPilotBondRegistry reg =
            new EphPilotBondRegistry(IERC20(o.token), address(ins), o.deployer, o.safe, allow);
        ins.setBondRegistry(address(reg));
        ins.transferGovernance(o.timelock);
        reg.transferGovernance(o.timelock);
        o.insurance = address(ins);
        o.registry = address(reg);

        if (broadcast) vm.stopBroadcast();
        else vm.stopPrank();

        if (ins.bondRegistry() != o.registry) revert PostDeployCheckFailed("insurance.bondRegistry");
        if (ins.pendingGovernance() != o.timelock) revert PostDeployCheckFailed("insurance.pendingGovernance");
        if (reg.pendingGovernance() != o.timelock) revert PostDeployCheckFailed("registry.pendingGovernance");
        if (reg.bondCap() != reg.INITIAL_BOND_CAP()) revert PostDeployCheckFailed("bondCap");
        if (!reg.allowlistEnabled()) revert PostDeployCheckFailed("allowlistEnabled");
        if (reg.capGuardian() != o.safe) revert PostDeployCheckFailed("capGuardian");
        if (TimelockController(payable(o.timelock)).getMinDelay() != delay) revert PostDeployCheckFailed("delay");

        string memory mode = cid == 1 ? "mainnet" : cid == 11155111 ? "sepolia" : "anvil";
        string memory json = "pilot";
        vm.serializeUint(json, "chainId", cid);
        vm.serializeString(json, "mode", broadcast ? string.concat(mode, "-broadcast") : string.concat(mode, "-dry-run"));
        vm.serializeAddress(json, "deployer", o.deployer);
        vm.serializeAddress(json, "safe", o.safe);
        vm.serializeAddress(json, "token", o.token);
        vm.serializeAddress(json, "timelock", o.timelock);
        vm.serializeAddress(json, "insuranceReserveVault", o.insurance);
        vm.serializeAddress(json, "pilotBondRegistry", o.registry);
        vm.serializeAddress(json, "pendingGovernance", o.timelock);
        vm.serializeUint(json, "timelockDelaySeconds", delay);
        vm.serializeUint(json, "bondCapEph", reg.bondCap() / 1 ether);
        string memory out = vm.serializeBool(json, "allowlistEnabled", reg.allowlistEnabled());
        string memory path = vm.envOr(
            "EPH_DEPLOY_OUT", broadcast ? string("deployments/pilot-broadcast.json") : string("deployments/pilot-dryrun.json")
        );
        vm.writeJson(out, path);

        console2.log("=== EPH CAPPED BOND PILOT ===");
        console2.log("chain", cid);
        console2.log("broadcast", broadcast);
        console2.log("deployer", o.deployer);
        console2.log("safe (timelock proposer, cap guardian)", o.safe);
        console2.log("token", o.token);
        console2.log("TimelockController", o.timelock);
        console2.log("EphInsuranceReserveVault", o.insurance);
        console2.log("EphPilotBondRegistry", o.registry);
        console2.log("manifest", path);
    }
}
