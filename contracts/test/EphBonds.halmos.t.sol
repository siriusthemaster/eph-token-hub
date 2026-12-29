// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "../src/interfaces/IERC20.sol";
import {MockEPH} from "../src/mocks/MockEPH.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";

// Halmos symbolic properties (check_ prefix). Run: halmos --contract EphBondsHalmosTest
interface HVm {
    function prank(address) external;
    function warp(uint256) external;
    function assume(bool) external;
}

contract EphBondsHalmosTest {
    HVm internal constant vm = HVm(address(uint160(uint256(keccak256("hevm cheat code")))));

    MockEPH eph;
    EphInsuranceReserveVault insurance;
    EphOperatorBondRegistry bonds;

    address constant GOV = address(0xA11CE);
    address constant OP = address(0xB0B);
    uint256 constant SUPPLY = 1_000_000_000 ether;
    uint256 constant MAX_AMT = 1e30;

    function _eq(uint256 a, uint256 b) internal pure {
        require(a == b, "eq");
    }

    function _le(uint256 a, uint256 b) internal pure {
        require(a <= b, "le");
    }

    function _ge(uint256 a, uint256 b) internal pure {
        require(a >= b, "ge");
    }

    function _gt(uint256 a, uint256 b) internal pure {
        require(a > b, "gt");
    }

    function setUp() public {
        eph = new MockEPH(SUPPLY);
        insurance = new EphInsuranceReserveVault(IERC20(address(eph)), GOV);
        bonds = new EphOperatorBondRegistry(IERC20(address(eph)), address(insurance), GOV);
        vm.prank(GOV);
        insurance.setBondRegistry(address(bonds));
        eph.transfer(OP, SUPPLY);
        vm.prank(OP);
        eph.approve(address(bonds), type(uint256).max);
    }

    struct Snap {
        uint256 supply;
        uint256 regBal;
        uint256 insBal;
        uint256 bonded;
        uint256 opBonded;
        uint256 holding;
    }

    function _snap(uint8 r) internal view returns (Snap memory x) {
        x.supply = eph.totalSupply();
        x.regBal = eph.balanceOf(address(bonds));
        x.insBal = eph.balanceOf(address(insurance));
        x.bonded = bonds.totalBonded();
        x.opBonded = bonds.totalBondedOf(OP);
        x.holding = bonds.activeBondOf(OP, r) + bonds.unbondingOf(OP, r);
    }

    function _bondAndUnbond(uint8 roleRaw, uint256 bondAmt, uint256 unbondAmt) internal {
        EphOperatorBondRegistry.OperatorRole role = EphOperatorBondRegistry.OperatorRole(roleRaw);
        vm.prank(OP);
        bonds.bond(role, bondAmt);
        if (unbondAmt != 0) {
            vm.prank(OP);
            bonds.requestUnbond(role, unbondAmt);
        }
    }

    /// Slashing conservation: slashed EPH moves from registry to reserve, supply is untouched,
    /// and operator + registry + reserve accounting stays exact. Covers active and pending unbond.
    function check_slashConservesSupplyAndAccounting(
        uint8 roleRaw,
        uint256 bondAmt,
        uint256 unbondAmt,
        uint16 slashBps,
        bytes32 evidence
    ) public {
        vm.assume(roleRaw < 5);
        vm.assume(bondAmt > 0 && bondAmt <= MAX_AMT);
        vm.assume(unbondAmt <= bondAmt);
        _bondAndUnbond(roleRaw, bondAmt, unbondAmt);

        Snap memory b = _snap(roleRaw);
        _eq(b.regBal, b.bonded);

        vm.prank(GOV);
        uint256 slashed =
            bonds.slashOperator(OP, EphOperatorBondRegistry.OperatorRole(roleRaw), slashBps, evidence);

        Snap memory a = _snap(roleRaw);
        // never burns supply
        _eq(a.supply, b.supply);
        // exact amount, bounded by holding
        _eq(slashed, (b.holding * slashBps) / 10_000);
        _le(slashed, b.holding);
        _gt(slashed, 0);
        // registry loses exactly what the reserve gains
        _eq(a.regBal, b.regBal - slashed);
        _eq(a.insBal, b.insBal + slashed);
        _eq(insurance.totalSlashedEPH(), slashed);
        _eq(bonds.totalSlashed(), slashed);
        // bond books decrease by exactly the slashed amount
        _eq(a.holding, b.holding - slashed);
        _eq(a.opBonded, b.opBonded - slashed);
        _eq(a.bonded, b.bonded - slashed);
        // registry stays fully backed, nothing stuck in approvals
        _eq(a.regBal, a.bonded);
        _eq(eph.allowance(address(bonds), address(insurance)), 0);
        // pending unbond only shrinks after active is exhausted
        if (bonds.activeBondOf(OP, roleRaw) != 0) {
            _eq(bonds.unbondingOf(OP, roleRaw), unbondAmt);
        }
    }

    /// After a slash the operator can still unbond the remainder and supply stays constant.
    function check_slashThenCompleteUnbondConservesSupply(uint256 bondAmt, uint16 slashBps) public {
        vm.assume(bondAmt > 0 && bondAmt <= MAX_AMT);
        EphOperatorBondRegistry.OperatorRole role = EphOperatorBondRegistry.OperatorRole.PIR_NODE;
        vm.prank(OP);
        bonds.bond(role, bondAmt);
        vm.prank(OP);
        bonds.requestUnbond(role, bondAmt);

        vm.prank(GOV);
        uint256 slashed = bonds.slashOperator(OP, role, slashBps, bytes32(0));

        vm.warp(block.timestamp + 7 days);
        uint256 opBefore = eph.balanceOf(OP);
        vm.prank(OP);
        uint256 out = bonds.completeUnbond(role);

        _eq(out, bondAmt - slashed);
        _eq(eph.balanceOf(OP), opBefore + out);
        _eq(eph.totalSupply(), SUPPLY);
        _eq(bonds.totalBonded(), 0);
        _eq(eph.balanceOf(address(bonds)), 0);
        _eq(eph.balanceOf(address(insurance)), slashed);
    }

    /// Reserve accounting never underflows: a claim execution debits exactly the claim,
    /// the claim never exceeds the pre-claim balance, and balance stays >= accounted funds.
    function check_reserveClaimNeverUnderflows(uint256 bondAmt, uint16 slashBps, uint256 claimAmt) public {
        vm.assume(bondAmt > 0 && bondAmt <= MAX_AMT);
        EphOperatorBondRegistry.OperatorRole role = EphOperatorBondRegistry.OperatorRole.ZK_PROVER_ASP;
        vm.prank(OP);
        bonds.bond(role, bondAmt);
        vm.prank(GOV);
        bonds.slashOperator(OP, role, slashBps, bytes32(0));

        address recipient = address(0xCAFE);
        vm.assume(claimAmt > 0);
        vm.prank(GOV);
        uint256 id = insurance.queueClaim(recipient, claimAmt, false, bytes32(uint256(1)));
        vm.warp(block.timestamp + 2 days);

        uint256 balBefore = insurance.ephBalance();
        uint256 paidBefore = insurance.totalClaimsPaid();
        uint256 slashedAcc = insurance.totalSlashedEPH();
        uint256 supplyBefore = eph.totalSupply();
        _ge(balBefore, slashedAcc + insurance.totalFeeReserveEPH() - paidBefore);

        vm.prank(GOV);
        try insurance.executeClaim(id) {
            // executed: exact debit, within the 10% cap, solvent afterwards
            _le(claimAmt, balBefore / 10);
            _eq(insurance.ephBalance(), balBefore - claimAmt);
            _eq(insurance.totalClaimsPaid(), paidBefore + claimAmt);
            _ge(
                insurance.ephBalance(), slashedAcc + insurance.totalFeeReserveEPH() - insurance.totalClaimsPaid()
            );
        } catch {
            // rejected: reserve untouched
            _eq(insurance.ephBalance(), balBefore);
            _eq(insurance.totalClaimsPaid(), paidBefore);
        }
        _eq(eph.totalSupply(), supplyBefore);
    }

    /// Only the registry can deposit slashed funds and no deposit can move supply.
    function check_depositSlashedOnlyRegistry(address caller, uint256 amount) public {
        vm.assume(caller != address(bonds));
        vm.prank(caller);
        try insurance.depositSlashed(amount, bytes32(0)) {
            revert("unauthorized deposit succeeded");
        } catch {}
        _eq(insurance.totalSlashedEPH(), 0);
    }
}
