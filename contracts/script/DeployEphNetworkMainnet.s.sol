// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IPoolManagerV4} from "../src/interfaces/IPoolManagerV4.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphHolderQuotaOracle} from "../src/EphHolderQuotaOracle.sol";
import {EphV4HookZap} from "../src/EphV4HookZap.sol";

/// @title DeployEphNetworkMainnet
/// @notice Mainnet Launch Kit deploy script for the 5 zero-burn $EPH economic layer contracts
///         plus EphV4HookZap against Ethereum mainnet constants ($EPH + live Uniswap v4 PoolManager
///         and canonical 2% hook 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc).
/// @dev DEFAULTS TO DRY-RUN (vm.startPrank): even if --broadcast is passed on the CLI, zero
///      transactions are broadcast unless EPH_ALLOW_BROADCAST=true AND either:
///        - EPH_CONFIRM_MAINNET_DEPLOY="DEPLOY-EPH-MAINNET-ZERO-BURN" (real mainnet), or
///        - EPH_FORK_REHEARSAL=true + EPH_CONFIRM_FORK_REHEARSAL="ANVIL-FORK-REHEARSAL-ONLY" (local fork).
///      Supports deterministic CREATE2 deployment via canonical CREATE2_FACTORY with address
///      prediction verification and emits a JSON manifest to EPH_DEPLOY_OUT.
contract DeployEphNetworkMainnet is Script {
    address public constant MAINNET_EPH = 0xc1A5D2A623C44408553Fe720570530e1710b9F46;
    address public constant MAINNET_POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address public constant MAINNET_HOOK = 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc;
    bytes32 public constant MAINNET_POOL_ID =
        0x5a481d3f91304b0e5b1813983178e65806cbf54832eeba60f13c1d28f019d243;

    uint16 public constant OPERATOR_BPS = 4_000;
    uint16 public constant STAKER_BPS = 5_000;
    uint16 public constant INSURANCE_BPS = 1_000;

    bytes32 public constant DEFAULT_SALT = keccak256("ephemeral.eph-network.v1");

    error WrongChain(uint256 chainId);
    error MissingOnChainCode(address target);
    error PoolIdMismatch(bytes32 actual, bytes32 expected);
    error BroadcastGuardNotSatisfied(string reason);
    error Create2PredictionMismatch(string name, address actual, address predicted);
    error PostDeployCheckFailed(string reason);

    struct DeployConfig {
        bool allowBroadcast;
        bool forkRehearsal;
        bool useCreate2;
        bytes32 salt;
        address deployer;
        address governance;
        address guardian;
        address operatorRecipient;
        address finalGovernance;
    }

    struct PredictedSet {
        address insurance;
        address staking;
        address bonds;
        address router;
        address oracle;
        address zap;
    }

    struct DeployedSet {
        EphInsuranceReserveVault insurance;
        EphFeeYieldStakingVault staking;
        EphOperatorBondRegistry bonds;
        EphFeeRouter router;
        EphHolderQuotaOracle oracle;
        EphV4HookZap zap;
    }

    function run() external returns (DeployedSet memory d) {
        if (block.chainid != 1) revert WrongChain(block.chainid);
        if (MAINNET_EPH.code.length == 0) revert MissingOnChainCode(MAINNET_EPH);
        if (MAINNET_POOL_MANAGER.code.length == 0) revert MissingOnChainCode(MAINNET_POOL_MANAGER);
        if (MAINNET_HOOK.code.length == 0) revert MissingOnChainCode(MAINNET_HOOK);

        DeployConfig memory cfg = _loadConfig();
        _enforceBroadcastGuards(cfg);

        IPoolManagerV4.PoolKey memory liveKey = _livePoolKey();
        PredictedSet memory pred = _predictAll(cfg.salt, cfg.governance, liveKey);

        d = _deployAndWire(cfg, liveKey);

        if (cfg.useCreate2 && cfg.allowBroadcast) {
            _assertPredictions(d, pred);
        }
        _assertPostDeploy(cfg, d);

        string memory defaultPath =
            cfg.allowBroadcast ? "deployments/mainnet-addresses.json" : "deployments/dryrun-addresses.json";
        string memory outPath = vm.envOr("EPH_DEPLOY_OUT", defaultPath);
        _writeManifest(outPath, cfg, d);
        _logSummary(cfg, d, outPath);
    }

    function _loadConfig() internal view returns (DeployConfig memory cfg) {
        cfg.allowBroadcast = vm.envOr("EPH_ALLOW_BROADCAST", false);
        cfg.forkRehearsal = vm.envOr("EPH_FORK_REHEARSAL", false);
        cfg.useCreate2 = vm.envOr("EPH_USE_CREATE2", true);
        cfg.salt = vm.envOr("EPH_DEPLOY_SALT", DEFAULT_SALT);
        cfg.deployer = vm.envOr("EPH_DEPLOYER", msg.sender);
        cfg.governance = vm.envOr("EPH_GOVERNANCE", cfg.deployer);
        cfg.guardian = vm.envOr("EPH_GUARDIAN", address(0));
        cfg.operatorRecipient = vm.envOr("EPH_OPERATOR_RECIPIENT", address(0));
        cfg.finalGovernance = vm.envOr("EPH_FINAL_GOVERNANCE", address(0));
    }

    function _enforceBroadcastGuards(DeployConfig memory cfg) internal view {
        if (!cfg.allowBroadcast) return;
        if (cfg.forkRehearsal) {
            string memory forkConfirm = vm.envOr("EPH_CONFIRM_FORK_REHEARSAL", string(""));
            if (keccak256(bytes(forkConfirm)) != keccak256("ANVIL-FORK-REHEARSAL-ONLY")) {
                revert BroadcastGuardNotSatisfied("Set EPH_CONFIRM_FORK_REHEARSAL=ANVIL-FORK-REHEARSAL-ONLY");
            }
        } else {
            string memory mainnetConfirm = vm.envOr("EPH_CONFIRM_MAINNET_DEPLOY", string(""));
            if (keccak256(bytes(mainnetConfirm)) != keccak256("DEPLOY-EPH-MAINNET-ZERO-BURN")) {
                revert BroadcastGuardNotSatisfied("Set EPH_CONFIRM_MAINNET_DEPLOY=DEPLOY-EPH-MAINNET-ZERO-BURN");
            }
        }
    }

    function _livePoolKey() internal pure returns (IPoolManagerV4.PoolKey memory liveKey) {
        liveKey = IPoolManagerV4.PoolKey({
            currency0: address(0),
            currency1: MAINNET_EPH,
            fee: 0,
            tickSpacing: 60,
            hooks: MAINNET_HOOK
        });
        bytes32 computedPoolId = keccak256(abi.encode(liveKey));
        if (computedPoolId != MAINNET_POOL_ID) revert PoolIdMismatch(computedPoolId, MAINNET_POOL_ID);
    }

    function _predictAll(bytes32 salt, address governance, IPoolManagerV4.PoolKey memory liveKey)
        internal
        pure
        returns (PredictedSet memory p)
    {
        p.insurance = _predict(
            salt,
            abi.encodePacked(type(EphInsuranceReserveVault).creationCode, abi.encode(IERC20(MAINNET_EPH), governance))
        );
        p.staking = _predict(
            salt,
            abi.encodePacked(type(EphFeeYieldStakingVault).creationCode, abi.encode(IERC20(MAINNET_EPH), governance))
        );
        p.bonds = _predict(
            salt,
            abi.encodePacked(
                type(EphOperatorBondRegistry).creationCode, abi.encode(IERC20(MAINNET_EPH), p.insurance, governance)
            )
        );
        p.router = _predict(
            salt,
            abi.encodePacked(
                type(EphFeeRouter).creationCode,
                abi.encode(
                    IERC20(MAINNET_EPH),
                    p.staking,
                    p.insurance,
                    governance,
                    OPERATOR_BPS,
                    STAKER_BPS,
                    INSURANCE_BPS
                )
            )
        );
        p.oracle = _predict(
            salt, abi.encodePacked(type(EphHolderQuotaOracle).creationCode, abi.encode(p.staking, p.bonds))
        );
        p.zap = _predict(
            salt,
            abi.encodePacked(
                type(EphV4HookZap).creationCode,
                abi.encode(IPoolManagerV4(MAINNET_POOL_MANAGER), IERC20(MAINNET_EPH), p.staking, p.bonds, liveKey)
            )
        );
    }

    function _deployAndWire(DeployConfig memory cfg, IPoolManagerV4.PoolKey memory liveKey)
        internal
        returns (DeployedSet memory d)
    {
        if (cfg.allowBroadcast) {
            vm.startBroadcast();
        } else {
            vm.startPrank(cfg.deployer);
        }

        if (cfg.useCreate2) {
            bytes32 s = cfg.salt;
            d.insurance = new EphInsuranceReserveVault{salt: s}(IERC20(MAINNET_EPH), cfg.governance);
            d.staking = new EphFeeYieldStakingVault{salt: s}(IERC20(MAINNET_EPH), cfg.governance);
            d.bonds = new EphOperatorBondRegistry{salt: s}(IERC20(MAINNET_EPH), address(d.insurance), cfg.governance);
            d.router = new EphFeeRouter{salt: s}(
                IERC20(MAINNET_EPH),
                address(d.staking),
                address(d.insurance),
                cfg.governance,
                OPERATOR_BPS,
                STAKER_BPS,
                INSURANCE_BPS
            );
            d.oracle = new EphHolderQuotaOracle{salt: s}(address(d.staking), address(d.bonds));
            d.zap = new EphV4HookZap{salt: s}(
                IPoolManagerV4(MAINNET_POOL_MANAGER), IERC20(MAINNET_EPH), d.staking, d.bonds, liveKey
            );
        } else {
            d.insurance = new EphInsuranceReserveVault(IERC20(MAINNET_EPH), cfg.governance);
            d.staking = new EphFeeYieldStakingVault(IERC20(MAINNET_EPH), cfg.governance);
            d.bonds = new EphOperatorBondRegistry(IERC20(MAINNET_EPH), address(d.insurance), cfg.governance);
            d.router = new EphFeeRouter(
                IERC20(MAINNET_EPH),
                address(d.staking),
                address(d.insurance),
                cfg.governance,
                OPERATOR_BPS,
                STAKER_BPS,
                INSURANCE_BPS
            );
            d.oracle = new EphHolderQuotaOracle(address(d.staking), address(d.bonds));
            d.zap = new EphV4HookZap(
                IPoolManagerV4(MAINNET_POOL_MANAGER), IERC20(MAINNET_EPH), d.staking, d.bonds, liveKey
            );
        }

        if (cfg.governance == cfg.deployer) {
            d.insurance.setBondRegistry(address(d.bonds));
            d.insurance.setFeeRouter(address(d.router));
            if (cfg.guardian != address(0)) {
                d.insurance.setGuardian(cfg.guardian);
            }
            d.staking.setFeeRouter(address(d.router));
            d.router.setBuybackZap(address(d.zap));
            if (cfg.operatorRecipient != address(0)) {
                d.router.setOperatorPoolRecipient(cfg.operatorRecipient);
            }
            if (cfg.finalGovernance != address(0) && cfg.finalGovernance != cfg.governance) {
                d.insurance.transferGovernance(cfg.finalGovernance);
                d.staking.transferGovernance(cfg.finalGovernance);
                d.bonds.transferGovernance(cfg.finalGovernance);
                d.router.transferGovernance(cfg.finalGovernance);
            }
        }

        if (cfg.allowBroadcast) {
            vm.stopBroadcast();
        } else {
            vm.stopPrank();
        }
    }

    function _assertPredictions(DeployedSet memory d, PredictedSet memory p) internal pure {
        if (address(d.insurance) != p.insurance) {
            revert Create2PredictionMismatch("EphInsuranceReserveVault", address(d.insurance), p.insurance);
        }
        if (address(d.staking) != p.staking) {
            revert Create2PredictionMismatch("EphFeeYieldStakingVault", address(d.staking), p.staking);
        }
        if (address(d.bonds) != p.bonds) {
            revert Create2PredictionMismatch("EphOperatorBondRegistry", address(d.bonds), p.bonds);
        }
        if (address(d.router) != p.router) {
            revert Create2PredictionMismatch("EphFeeRouter", address(d.router), p.router);
        }
        if (address(d.oracle) != p.oracle) {
            revert Create2PredictionMismatch("EphHolderQuotaOracle", address(d.oracle), p.oracle);
        }
        if (address(d.zap) != p.zap) {
            revert Create2PredictionMismatch("EphV4HookZap", address(d.zap), p.zap);
        }
    }

    function _assertPostDeploy(DeployConfig memory cfg, DeployedSet memory d) internal view {
        if (d.router.SUPPLY_REDUCTION_BPS() != 0) revert PostDeployCheckFailed("router burn != 0");
        if (d.zap.SUPPLY_REDUCTION_BPS() != 0) revert PostDeployCheckFailed("zap burn != 0");
        if (d.zap.hooks() != MAINNET_HOOK) revert PostDeployCheckFailed("zap hook != canonical");
        if (d.zap.poolId() != MAINNET_POOL_ID) revert PostDeployCheckFailed("zap poolId mismatch");
        if (uint256(d.router.operatorBps()) + d.router.stakerBps() + d.router.insuranceBps() != 10_000) {
            revert PostDeployCheckFailed("split != 10000");
        }
        if (cfg.governance == cfg.deployer) {
            if (d.insurance.bondRegistry() != address(d.bonds)) revert PostDeployCheckFailed("insurance.bondRegistry");
            if (d.insurance.feeRouter() != address(d.router)) revert PostDeployCheckFailed("insurance.feeRouter");
            if (d.staking.feeRouter() != address(d.router)) revert PostDeployCheckFailed("staking.feeRouter");
            if (address(d.router.buybackZap()) != address(d.zap)) revert PostDeployCheckFailed("router.buybackZap");
        }
    }

    function _predict(bytes32 salt, bytes memory initCode) internal pure returns (address) {
        return vm.computeCreate2Address(salt, keccak256(initCode), CREATE2_FACTORY);
    }

    function _writeManifest(string memory outPath, DeployConfig memory cfg, DeployedSet memory d) internal {
        string memory root = "deploy";
        vm.serializeUint(root, "chainId", block.chainid);
        vm.serializeUint(root, "blockNumber", block.number);
        vm.serializeUint(root, "timestamp", block.timestamp);
        vm.serializeString(
            root, "mode", cfg.allowBroadcast ? (cfg.forkRehearsal ? "fork-rehearsal" : "mainnet-live") : "dry-run"
        );
        vm.serializeBool(root, "create2", cfg.useCreate2);
        vm.serializeBytes32(root, "salt", cfg.salt);
        vm.serializeAddress(root, "deployer", cfg.deployer);
        vm.serializeAddress(root, "governance", cfg.governance);
        vm.serializeAddress(root, "guardian", cfg.guardian);
        vm.serializeAddress(root, "ephToken", MAINNET_EPH);
        vm.serializeAddress(root, "poolManager", MAINNET_POOL_MANAGER);
        vm.serializeAddress(root, "canonicalHook", MAINNET_HOOK);
        vm.serializeBytes32(root, "poolId", MAINNET_POOL_ID);
        vm.serializeUint(root, "operatorBps", OPERATOR_BPS);
        vm.serializeUint(root, "stakerBps", STAKER_BPS);
        vm.serializeUint(root, "insuranceBps", INSURANCE_BPS);
        vm.serializeUint(root, "supplyReductionBps", 0);
        vm.serializeAddress(root, "insuranceReserveVault", address(d.insurance));
        vm.serializeAddress(root, "feeYieldStakingVault", address(d.staking));
        vm.serializeAddress(root, "operatorBondRegistry", address(d.bonds));
        vm.serializeAddress(root, "feeRouter", address(d.router));
        vm.serializeAddress(root, "holderQuotaOracle", address(d.oracle));
        string memory json = vm.serializeAddress(root, "v4HookZap", address(d.zap));
        vm.writeJson(json, outPath);
    }

    function _logSummary(DeployConfig memory cfg, DeployedSet memory d, string memory outPath) internal view {
        console2.log("=== EPH NETWORK MAINNET LAUNCH KIT SUMMARY ===");
        console2.log("Mode:", cfg.allowBroadcast ? (cfg.forkRehearsal ? "FORK_REHEARSAL" : "LIVE_BROADCAST") : "DRY_RUN");
        console2.log("CREATE2:", cfg.useCreate2);
        console2.log("ChainId:", block.chainid);
        console2.log("BlockNumber:", block.number);
        console2.log("Deployer:", cfg.deployer);
        console2.log("Governance:", cfg.governance);
        console2.log("EphInsuranceReserveVault:", address(d.insurance));
        console2.log("EphFeeYieldStakingVault:", address(d.staking));
        console2.log("EphOperatorBondRegistry:", address(d.bonds));
        console2.log("EphFeeRouter:", address(d.router));
        console2.log("EphHolderQuotaOracle:", address(d.oracle));
        console2.log("EphV4HookZap:", address(d.zap));
        console2.log("Manifest:", outPath);
    }
}
