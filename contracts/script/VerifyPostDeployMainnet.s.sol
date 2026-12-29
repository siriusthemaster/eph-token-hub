// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IPoolManagerV4} from "../src/interfaces/IPoolManagerV4.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphHolderQuotaOracle} from "../src/EphHolderQuotaOracle.sol";
import {EphV4HookZap} from "../src/EphV4HookZap.sol";

/// @title VerifyPostDeployMainnet
/// @notice Read-only post-deploy invariant & wiring check against a deployment manifest JSON.
///         Optionally runs a fork-only live Uniswap v4 hook zap & buyback smoke test when
///         EPH_FORK_SMOKE=true (uses vm.prank/vm.deal only; never broadcasts).
contract VerifyPostDeployMainnet is Script {
    using stdJson for string;

    address public constant MAINNET_EPH = 0xc1A5D2A623C44408553Fe720570530e1710b9F46;
    address public constant MAINNET_POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address public constant MAINNET_HOOK = 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc;
    bytes32 public constant MAINNET_POOL_ID =
        0x5a481d3f91304b0e5b1813983178e65806cbf54832eeba60f13c1d28f019d243;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    uint256 internal checks;

    function run() external {
        string memory manifestPath = vm.envOr("EPH_DEPLOY_OUT", string("deployments/mainnet-addresses.json"));
        string memory json = vm.readFile(manifestPath);

        EphInsuranceReserveVault insurance = EphInsuranceReserveVault(payable(json.readAddress(".insuranceReserveVault")));
        EphFeeYieldStakingVault staking = EphFeeYieldStakingVault(payable(json.readAddress(".feeYieldStakingVault")));
        EphOperatorBondRegistry bonds = EphOperatorBondRegistry(json.readAddress(".operatorBondRegistry"));
        EphFeeRouter router = EphFeeRouter(payable(json.readAddress(".feeRouter")));
        EphHolderQuotaOracle oracle = EphHolderQuotaOracle(json.readAddress(".holderQuotaOracle"));
        EphV4HookZap zap = EphV4HookZap(payable(json.readAddress(".v4HookZap")));
        address expectedGov = json.readAddress(".governance");

        // 1. Bytecode presence
        _check(MAINNET_EPH.code.length > 0, "EPH bytecode missing");
        _check(MAINNET_POOL_MANAGER.code.length > 0, "PoolManager bytecode missing");
        _check(MAINNET_HOOK.code.length > 0, "Canonical hook bytecode missing");
        _check(address(insurance).code.length > 0, "Insurance bytecode missing");
        _check(address(staking).code.length > 0, "Staking bytecode missing");
        _check(address(bonds).code.length > 0, "Bonds bytecode missing");
        _check(address(router).code.length > 0, "Router bytecode missing");
        _check(address(oracle).code.length > 0, "Oracle bytecode missing");
        _check(address(zap).code.length > 0, "Zap bytecode missing");

        // 2. Zero-burn guarantees
        _check(router.SUPPLY_REDUCTION_BPS() == 0, "Router SUPPLY_REDUCTION_BPS != 0");
        _check(zap.SUPPLY_REDUCTION_BPS() == 0, "Zap SUPPLY_REDUCTION_BPS != 0");
        _check(IERC20(MAINNET_EPH).balanceOf(DEAD) == 0, "Dead address has EPH balance");

        // 3. Immutable token & cross-contract wiring
        _check(address(insurance.ephToken()) == MAINNET_EPH, "insurance.ephToken");
        _check(address(staking.ephToken()) == MAINNET_EPH, "staking.ephToken");
        _check(address(bonds.ephToken()) == MAINNET_EPH, "bonds.ephToken");
        _check(address(router.ephToken()) == MAINNET_EPH, "router.ephToken");
        _check(address(zap.ephToken()) == MAINNET_EPH, "zap.ephToken");

        _check(insurance.bondRegistry() == address(bonds), "insurance.bondRegistry");
        _check(insurance.feeRouter() == address(router), "insurance.feeRouter");
        _check(staking.feeRouter() == address(router), "staking.feeRouter");
        _check(address(bonds.insuranceVault()) == address(insurance), "bonds.insuranceVault");
        _check(address(router.stakingVault()) == address(staking), "router.stakingVault");
        _check(address(router.insuranceVault()) == address(insurance), "router.insuranceVault");
        _check(address(router.buybackZap()) == address(zap), "router.buybackZap");
        _check(address(oracle.stakingVault()) == address(staking), "oracle.stakingVault");
        _check(address(oracle.bondRegistry()) == address(bonds), "oracle.bondRegistry");

        // 4. Uniswap v4 PoolKey & canonical hook pin
        _check(address(zap.poolManager()) == MAINNET_POOL_MANAGER, "zap.poolManager");
        _check(address(zap.stakingVault()) == address(staking), "zap.stakingVault");
        _check(address(zap.bondRegistry()) == address(bonds), "zap.bondRegistry");
        _check(zap.CANONICAL_EPH_HOOK() == MAINNET_HOOK, "zap.CANONICAL_EPH_HOOK");
        _check(zap.hooks() == MAINNET_HOOK, "zap.hooks");
        _check(zap.currency0() == address(0), "zap.currency0");
        _check(zap.currency1() == MAINNET_EPH, "zap.currency1");
        _check(zap.poolFee() == 0, "zap.poolFee");
        _check(zap.tickSpacing() == 60, "zap.tickSpacing");
        _check(zap.poolId() == MAINNET_POOL_ID, "zap.poolId");

        // 5. Economic splits & security timelocks
        uint256 opBps = router.operatorBps();
        uint256 stBps = router.stakerBps();
        uint256 insBps = router.insuranceBps();
        _check(opBps == 4_000 && stBps == 5_000 && insBps == 1_000, "router splits != 4000/5000/1000");
        _check(opBps + stBps + insBps == 10_000, "router split sum != 10000");

        _check(staking.REWARD_DURATION() == 7 days, "staking.REWARD_DURATION");
        _check(staking.TIER_WARMUP() == 7 days, "staking.TIER_WARMUP");
        _check(staking.ROUTER_CHANGE_DELAY() == 2 days, "staking.ROUTER_CHANGE_DELAY");
        _check(staking.MIN_UNDISTRIBUTED_RELEASE_WEIGHT() == 1 ether, "staking.MIN_UNDISTRIBUTED_RELEASE_WEIGHT");
        _check(bonds.UNBONDING_PERIOD() == 7 days, "bonds.UNBONDING_PERIOD");
        _check(insurance.CLAIM_DELAY() == 2 days, "insurance.CLAIM_DELAY");
        _check(insurance.MAX_CLAIM_BPS() == 1_000, "insurance.MAX_CLAIM_BPS");

        // 6. Governance check
        _check(insurance.governance() == expectedGov, "insurance.governance");
        _check(staking.governance() == expectedGov, "staking.governance");
        _check(bonds.governance() == expectedGov, "bonds.governance");
        _check(router.governance() == expectedGov, "router.governance");

        // 7. Optional fork-only live Uniswap v4 hook smoke test (zero broadcast)
        if (vm.envOr("EPH_FORK_SMOKE", false)) {
            _forkSmokeTest(staking, router, insurance, zap);
        }

        console2.log("VerifyPostDeployMainnet: ALL CHECKS PASSED, count =", checks);
    }

    function _forkSmokeTest(
        EphFeeYieldStakingVault staking,
        EphFeeRouter router,
        EphInsuranceReserveVault insurance,
        EphV4HookZap zap
    ) internal {
        IERC20 eph = IERC20(MAINNET_EPH);
        uint256 supplyBefore = eph.totalSupply();
        address tester = address(0x5EED01);
        vm.deal(tester, 1 ether);

        // Live 1-click ETH -> $EPH -> Stake through real mainnet Uniswap v4 PoolManager + 2% hook
        vm.prank(tester);
        (uint256 stakedEph,) = zap.zapEthAndStake{value: 0.01 ether}(
            EphFeeYieldStakingVault.LockTier.LOCK_90D, 1, block.timestamp + 600
        );
        _check(stakedEph > 0, "fork smoke: stakedEph == 0");
        _check(staking.totalStakedOf(tester) == stakedEph, "fork smoke: totalStakedOf mismatch");
        _check(address(zap).balance == 0, "fork smoke: zap residual ETH");
        _check(eph.balanceOf(address(zap)) == 0, "fork smoke: zap residual EPH");

        // Live protocol fee buyback-and-stake through real mainnet Uniswap v4 hook pool
        uint256 insBefore = eph.balanceOf(address(insurance));
        vm.prank(tester);
        uint256 bought = router.routeEthFeesWithBuyback{value: 0.01 ether}(
            EphFeeRouter.FeeSource.PRIVATE_X402, 1, block.timestamp + 600
        );
        _check(bought > 0, "fork smoke: buyback == 0");
        (uint256 opShare, uint256 stShare, uint256 insShare) = router.splitOf(bought);
        _check(opShare + stShare + insShare == bought, "fork smoke: split conservation");
        _check(router.operatorPoolEph() >= opShare, "fork smoke: operatorPoolEph");
        _check(eph.balanceOf(address(insurance)) - insBefore == insShare, "fork smoke: insurance delta");
        _check(eph.totalSupply() == supplyBefore, "fork smoke: totalSupply changed (burn detected)");
        _check(eph.balanceOf(DEAD) == 0, "fork smoke: dead balance != 0");
        console2.log("Fork smoke test: stakedEph =", stakedEph, "boughtEph =", bought);
    }

    function _check(bool cond, string memory reason) internal {
        require(cond, reason);
        checks += 1;
    }
}
