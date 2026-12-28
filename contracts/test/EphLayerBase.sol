// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {MockEPH} from "../src/mocks/MockEPH.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphHolderQuotaOracle} from "../src/EphHolderQuotaOracle.sol";

abstract contract EphLayerBase is Test {
    MockEPH internal eph;
    EphInsuranceReserveVault internal insurance;
    EphFeeYieldStakingVault internal staking;
    EphOperatorBondRegistry internal bonds;
    EphFeeRouter internal router;
    EphHolderQuotaOracle internal oracle;

    address internal governance = address(0xA11CE);
    address internal alice = address(0xA1);
    address internal bob = address(0xB2);
    address internal carol = address(0xC3);
    address internal payer = address(0xD4);

    function _deployLayer() internal {
        eph = new MockEPH(1_000_000_000 ether);
        insurance = new EphInsuranceReserveVault(IERC20(address(eph)), governance);
        staking = new EphFeeYieldStakingVault(IERC20(address(eph)), governance);
        bonds = new EphOperatorBondRegistry(IERC20(address(eph)), address(insurance), governance);
        router = new EphFeeRouter(IERC20(address(eph)), address(staking), address(insurance), governance, 4_000, 5_000, 1_000);
        oracle = new EphHolderQuotaOracle(address(staking), address(bonds));

        vm.startPrank(governance);
        insurance.setBondRegistry(address(bonds));
        insurance.setFeeRouter(address(router));
        staking.setFeeRouter(address(router));
        vm.stopPrank();

        address[4] memory users = [alice, bob, carol, payer];
        for (uint256 i = 0; i < users.length; i++) {
            eph.transfer(users[i], 10_000_000 ether);
            vm.deal(users[i], 1_000 ether);
            vm.startPrank(users[i]);
            eph.approve(address(staking), type(uint256).max);
            eph.approve(address(bonds), type(uint256).max);
            eph.approve(address(router), type(uint256).max);
            vm.stopPrank();
        }
        vm.deal(governance, 1_000 ether);
    }
}
