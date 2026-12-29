// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {StdInvariant} from "forge-std/StdInvariant.sol";
import {EphLayerBase} from "./EphLayerBase.sol";
import {MockEPH} from "../src/mocks/MockEPH.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphHolderQuotaOracle} from "../src/EphHolderQuotaOracle.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";

/// @notice Stateful handler driving random user, operator, fee and governance actions.
contract EphLayerHandler is EphLayerBase {
    address[3] public actors;
    uint256 public ghostSlashed;
    uint256 public ghostStakedIn;
    uint256 public ghostStakedOut;
    uint256 public calls;

    constructor(
        MockEPH eph_,
        EphInsuranceReserveVault insurance_,
        EphFeeYieldStakingVault staking_,
        EphOperatorBondRegistry bonds_,
        EphFeeRouter router_,
        EphHolderQuotaOracle oracle_,
        address governance_,
        address[3] memory actors_
    ) {
        eph = eph_;
        insurance = insurance_;
        staking = staking_;
        bonds = bonds_;
        router = router_;
        oracle = oracle_;
        governance = governance_;
        actors = actors_;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % 3];
    }

    function stake(uint256 who, uint256 amount, uint8 tier) external {
        address a = _actor(who);
        amount = bound(amount, 1, 200_000 ether);
        if (eph.balanceOf(a) < amount) return;
        vm.prank(a);
        staking.stake(amount, EphFeeYieldStakingVault.LockTier(tier % 3));
        ghostStakedIn += amount;
        calls++;
    }

    function unstake(uint256 who, uint256 id) external {
        address a = _actor(who);
        uint256 n = staking.positionCount(a);
        if (n == 0) return;
        id = id % n;
        (uint256 amount,,,,, bool open) = staking.positionAt(a, id);
        if (!open) return;
        vm.prank(a);
        try staking.unstake(id) {
            ghostStakedOut += amount;
            calls++;
        } catch {}
    }

    function claim(uint256 who) external {
        address a = _actor(who);
        vm.prank(a);
        try staking.claimRewards() {
            calls++;
        } catch {}
    }

    function bond(uint256 who, uint8 role, uint256 amount) external {
        address a = _actor(who);
        amount = bound(amount, 1, 200_000 ether);
        if (eph.balanceOf(a) < amount) return;
        vm.prank(a);
        try bonds.bond(EphOperatorBondRegistry.OperatorRole(role % 5), amount) {
            calls++;
        } catch {}
    }

    function requestUnbond(uint256 who, uint8 role, uint256 amount) external {
        address a = _actor(who);
        uint8 r = role % 5;
        uint256 active = bonds.activeBondOf(a, r);
        if (active == 0) return;
        amount = bound(amount, 1, active);
        vm.prank(a);
        try bonds.requestUnbond(EphOperatorBondRegistry.OperatorRole(r), amount) {
            calls++;
        } catch {}
    }

    function completeUnbond(uint256 who, uint8 role) external {
        address a = _actor(who);
        vm.prank(a);
        try bonds.completeUnbond(EphOperatorBondRegistry.OperatorRole(role % 5)) {
            calls++;
        } catch {}
    }

    function slash(uint256 who, uint8 role, uint16 bps) external {
        address a = _actor(who);
        bps = uint16(bound(bps, 1, 10_000));
        vm.prank(governance);
        try bonds.slashOperator(a, EphOperatorBondRegistry.OperatorRole(role % 5), bps, bytes32("inv")) returns (
            uint256 s
        ) {
            ghostSlashed += s;
            calls++;
        } catch {}
    }

    function routeEph(uint256 who, uint256 amount, uint8 source) external {
        address a = _actor(who);
        amount = bound(amount, 1, 50_000 ether);
        if (eph.balanceOf(a) < amount) return;
        vm.prank(a);
        router.routeEphFees(amount, EphFeeRouter.FeeSource(source % 4));
        calls++;
    }

    function routeEth(uint256 who, uint256 amount, uint8 source) external {
        address a = _actor(who);
        amount = bound(amount, 1, 10 ether);
        if (a.balance < amount) return;
        vm.prank(a);
        router.routeEthFees{value: amount}(EphFeeRouter.FeeSource(source % 4));
        calls++;
    }

    function withdrawOperatorPool() external {
        vm.prank(governance);
        try router.withdrawOperatorPool() {
            calls++;
        } catch {}
    }

    function warp(uint256 secs) external {
        secs = bound(secs, 1 hours, 120 days);
        vm.warp(block.timestamp + secs);
        calls++;
    }

    function actorList() external view returns (address[3] memory) {
        return actors;
    }
}

contract EphEconomicLayerInvariantTest is StdInvariant, EphLayerBase {
    EphLayerHandler internal handler;
    uint256 internal initialSupply;

    function setUp() public {
        _deployLayer();
        address[3] memory actors = [alice, bob, carol];
        handler = new EphLayerHandler(eph, insurance, staking, bonds, router, oracle, governance, actors);
        // handler pranks actors, allowances already set on actors
        initialSupply = eph.totalSupply();
        targetContract(address(handler));
    }

    /// @notice Zero supply reduction: total supply is constant and the zero and dead addresses hold nothing.
    function invariant_TotalSupplyConstantAndNoSinkBalances() public view {
        assertEq(eph.totalSupply(), initialSupply);
        assertEq(eph.balanceOf(address(0)), 0);
        assertEq(eph.balanceOf(address(0xdEaD)), 0);
    }

    /// @notice Conservation of $EPH across every holder and protocol contract.
    function invariant_ConservationOfEph() public view {
        uint256 sum = eph.balanceOf(alice) + eph.balanceOf(bob) + eph.balanceOf(carol) + eph.balanceOf(payer)
            + eph.balanceOf(governance) + eph.balanceOf(address(staking)) + eph.balanceOf(address(bonds))
            + eph.balanceOf(address(router)) + eph.balanceOf(address(insurance)) + eph.balanceOf(address(handler));
        // deployer of MockEPH is this test contract
        sum += eph.balanceOf(address(this));
        assertEq(sum, eph.totalSupply());
    }

    /// @notice Protocol contracts hold exactly what their accounting says.
    function invariant_ContractAccountingMatchesBalances() public view {
        assertEq(eph.balanceOf(address(bonds)), bonds.totalBonded());
        assertGe(
            eph.balanceOf(address(staking)),
            // reservedEphRewards = notified minus claimed, and already includes undistributedEph.
            staking.totalStaked() + staking.reservedEphRewards()
        );
        assertGe(staking.reservedEphRewards(), staking.undistributedEph());
        assertGe(address(staking).balance, staking.reservedEthRewards());
        assertEq(staking.reservedEthRewards(), staking.totalEthRewardsNotified() - staking.totalEthRewardsClaimed());
        assertEq(staking.reservedEphRewards(), staking.totalEphRewardsNotified() - staking.totalEphRewardsClaimed());
        assertEq(
            eph.balanceOf(address(insurance)),
            insurance.totalSlashedEPH() + insurance.totalFeeReserveEPH() - insurance.totalClaimsPaid()
        );
        assertEq(eph.balanceOf(address(router)), router.operatorPoolEph());
    }

    /// @notice Slashing always moves 100% of slashed $EPH into the insurance reserve.
    function invariant_SlashingFullyReachesInsurance() public view {
        assertEq(bonds.totalSlashed(), handler.ghostSlashed());
        assertEq(insurance.totalSlashedEPH(), handler.ghostSlashed());
    }

    /// @notice Staker rewards never exceed notified rewards.
    function invariant_RewardsNeverExceedNotified() public view {
        (uint256 ae, uint256 ap) = staking.earned(alice);
        (uint256 be, uint256 bp) = staking.earned(bob);
        (uint256 ce, uint256 cp) = staking.earned(carol);
        assertLe(staking.totalEphRewardsClaimed() + ap + bp + cp, staking.totalEphRewardsNotified());
        assertLe(staking.totalEthRewardsClaimed() + ae + be + ce, staking.totalEthRewardsNotified());
        assertGe(address(staking).balance + staking.totalEthRewardsClaimed(), staking.totalEthRewardsNotified() - staking.undistributedEth() - 0);
    }

    /// @notice Holder tier and discount are monotonic in staked plus bonded $EPH.
    function invariant_TierMonotonic() public view {
        address[3] memory actors = [alice, bob, carol];
        for (uint256 i = 0; i < 3; i++) {
            uint256 score = oracle.holderScore(actors[i]);
            uint8 tier = oracle.tierOf(actors[i]);
            assertEq(tier, oracle.tierForAmount(score));
            if (score > 0) {
                assertLe(oracle.tierForAmount(score - 1), tier);
                assertLe(oracle.discountBpsForTier(oracle.tierForAmount(score - 1)), oracle.discountBpsForTier(tier));
            }
            assertLe(oracle.tierForAmount(score), oracle.tierForAmount(score + 1));
        }
    }

    /// @notice Router and bond registry leave zero residual ERC-20 approvals and clean unbond timestamps.
    function invariant_ZeroResidualApprovalsAndCleanUnbondTimestamps() public view {
        assertEq(eph.allowance(address(router), address(staking)), 0);
        assertEq(eph.allowance(address(router), address(insurance)), 0);
        assertEq(eph.allowance(address(bonds), address(insurance)), 0);

        address[3] memory actors = [alice, bob, carol];
        for (uint256 i = 0; i < 3; i++) {
            for (uint8 r = 0; r < 5; r++) {
                if (bonds.unbondingOf(actors[i], r) == 0) {
                    assertEq(bonds.unbondAvailableAt(actors[i], r), 0);
                }
            }
        }
    }

    /// @notice tier inputs never exceed what the user really has staked or bonded, and
    ///         the per-asset reward stream never promises more than is reserved.
    function invariant_TierInputsBoundedAndStreamsCovered() public view {
        address[3] memory actors = [alice, bob, carol];
        for (uint256 i = 0; i < 3; i++) {
            assertLe(staking.tierStakeOf(actors[i]), staking.totalStakedOf(actors[i]));
            assertLe(bonds.activeBondedOf(actors[i]), bonds.totalBondedOf(actors[i]));
        }
        (uint256 rate, uint64 finish,,) = staking.ethStream();
        if (finish > block.timestamp) {
            assertLe(rate * (finish - block.timestamp) / 1e27, staking.reservedEthRewards());
        }
        (rate, finish,,) = staking.ephStream();
        if (finish > block.timestamp) {
            assertLe(rate * (finish - block.timestamp) / 1e27, staking.reservedEphRewards());
        }
    }
}
