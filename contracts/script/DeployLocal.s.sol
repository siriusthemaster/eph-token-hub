// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {MockEPH} from "../src/mocks/MockEPH.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphHolderQuotaOracle} from "../src/EphHolderQuotaOracle.sol";

/// @title DeployLocal
/// @notice Local Anvil deployment: MockEPH plus the 5 zero burn economic layer contracts,
///         wired together, with a seeded demo wallet and a seeded fee inflow.
/// @dev Local only. Never broadcast to a public network from this script.
contract DeployLocal is Script {
    uint256 public constant DEMO_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;

    function run() external {
        address deployer = vm.addr(DEMO_KEY);
        vm.startBroadcast(DEMO_KEY);

        MockEPH eph = new MockEPH(1_000_000_000 ether);
        EphInsuranceReserveVault insurance = new EphInsuranceReserveVault(IERC20(address(eph)), deployer);
        EphFeeYieldStakingVault staking = new EphFeeYieldStakingVault(IERC20(address(eph)), deployer);
        EphOperatorBondRegistry bonds = new EphOperatorBondRegistry(IERC20(address(eph)), address(insurance), deployer);
        EphFeeRouter router = new EphFeeRouter(
            IERC20(address(eph)), address(staking), address(insurance), deployer, 4_000, 5_000, 1_000
        );
        EphHolderQuotaOracle oracle = new EphHolderQuotaOracle(address(staking), address(bonds));

        insurance.setBondRegistry(address(bonds));
        insurance.setFeeRouter(address(router));
        staking.setFeeRouter(address(router));

        // Seed the demo wallet with a starting stake so rewards have weight, then route fee inflow.
        eph.approve(address(staking), type(uint256).max);
        staking.stake(20_000 ether, EphFeeYieldStakingVault.LockTier.LOCK_90D);
        eph.approve(address(router), type(uint256).max);
        router.routeEphFees(10_000 ether, EphFeeRouter.FeeSource.PRIVATE_X402);
        router.routeEthFees{value: 2 ether}(EphFeeRouter.FeeSource.STEALTH_SWEEP);

        vm.stopBroadcast();

        console2.log("MockEPH", address(eph));
        console2.log("EphInsuranceReserveVault", address(insurance));
        console2.log("EphFeeYieldStakingVault", address(staking));
        console2.log("EphOperatorBondRegistry", address(bonds));
        console2.log("EphFeeRouter", address(router));
        console2.log("EphHolderQuotaOracle", address(oracle));
        console2.log("Demo wallet", deployer);
    }
}
