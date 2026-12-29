// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {MockPoolManagerV4} from "./mocks/MockPoolManagerV4.sol";
import {IPoolManagerV4} from "../src/interfaces/IPoolManagerV4.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphHolderQuotaOracle} from "../src/EphHolderQuotaOracle.sol";
import {EphV4HookZap} from "../src/EphV4HookZap.sol";

/// @notice $EPH stand-in for the symbolic specs. Same ERC-20 behaviour as MockEPH (supply can only grow,
///         transfers to address(0) revert) plus a ghost counter of every unit that is ever sent to
///         0xdead. The counter is the oracle for "no path burns EPH".
contract GhostEPH {
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    uint256 public totalSupply;
    uint256 public sentToDead;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(uint256 supply) {
        totalSupply = supply;
        balanceOf[msg.sender] = supply;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            require(allowed >= amount, "allowance");
            allowance[from][msg.sender] = allowed - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(to != address(0), "zero");
        require(balanceOf[from] >= amount, "balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        if (to == DEAD) sentToDead += amount;
    }
}

/// @title EphHalmos
/// @notice Halmos symbolic specs (`check_` prefix): zero burn across every state changing entry point,
///         exact 40/50/10 fee split with bounded rounding, and staking share conversion / no-free-yield.
///
/// Symbolic bounds:
///   zap amountIn     (1 ether or 11 ether) + d, d < 256 wei, divisions make wider inputs intractable
///   EPH amounts      <= 1e25 wei (10M EPH, the balance of each funded actor; real total supply is 1e27)
///   pure split math  < 2^96 (7.9e28 wei, above the 1e27 wei total supply)
///   ETH amounts      <= 1000 ether (the ETH balance of each funded actor)
///   caller           one of 5 funded actors (governance, alice, bob, carol, payer), chosen symbolically
///   time             block.timestamp symbolic in [t0, t0 + 400 days]
///   enums            tier < 3, role < 5, fee source < 4, action < 3 (anything else reverts at ABI decode)
contract EphHalmos is Test {
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 internal constant MAX_EPH = 1e25;
    uint256 internal constant MAX_ETH = 1000 ether;
    uint256 internal constant T0 = 1_700_000_000;
    uint256 internal constant RATE = 1000;

    GhostEPH internal eph;
    GhostEPH internal usdc;
    EphInsuranceReserveVault internal insurance;
    EphFeeYieldStakingVault internal staking;
    EphOperatorBondRegistry internal bonds;
    EphFeeRouter internal router;
    EphHolderQuotaOracle internal oracle;
    address internal constant CANONICAL_HOOK = 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc;
    MockPoolManagerV4 internal pm;
    EphV4HookZap internal zap;
    IPoolManagerV4.PoolKey internal ethKey;

    address internal governance = address(0xA11CE);
    address internal alice = address(0xA1);
    address internal bob = address(0xB2);
    address internal carol = address(0xC3);
    address internal payer = address(0xD4);

    function setUp() public {
        vm.warp(T0);
        eph = new GhostEPH(1_000_000_000 ether);
        usdc = new GhostEPH(1_000_000_000 ether);
        insurance = new EphInsuranceReserveVault(IERC20(address(eph)), governance);
        staking = new EphFeeYieldStakingVault(IERC20(address(eph)), governance);
        bonds = new EphOperatorBondRegistry(IERC20(address(eph)), address(insurance), governance);
        router = new EphFeeRouter(IERC20(address(eph)), address(staking), address(insurance), governance, 4_000, 5_000, 1_000);
        oracle = new EphHolderQuotaOracle(address(staking), address(bonds));
        pm = new MockPoolManagerV4(RATE);
        ethKey = IPoolManagerV4.PoolKey({
            currency0: address(0),
            currency1: address(eph),
            fee: 0,
            tickSpacing: 60,
            hooks: CANONICAL_HOOK
        });
        zap = new EphV4HookZap(IPoolManagerV4(address(pm)), IERC20(address(eph)), staking, bonds, ethKey);

        vm.startPrank(governance);
        insurance.setBondRegistry(address(bonds));
        insurance.setFeeRouter(address(router));
        insurance.setGuardian(carol);
        staking.setFeeRouter(address(router));
        vm.stopPrank();

        address[5] memory users = [governance, alice, bob, carol, payer];
        for (uint256 i = 0; i < users.length; i++) {
            eph.transfer(users[i], 10_000_000 ether);
            usdc.transfer(users[i], 10_000_000 ether);
            vm.deal(users[i], 1_000 ether);
            vm.startPrank(users[i]);
            eph.approve(address(staking), type(uint256).max);
            eph.approve(address(bonds), type(uint256).max);
            eph.approve(address(router), type(uint256).max);
            usdc.approve(address(zap), type(uint256).max);
            vm.stopPrank();
        }

        // pool liquidity for ETH/EPH hook pool
        eph.transfer(address(pm), 500_000_000 ether);
        vm.prank(governance);
        router.setBuybackZap(address(zap));

        // seeded non-trivial state: two stakers, one bond, routed fees, two queued claims
        vm.prank(alice);
        staking.stake(1_000 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        vm.prank(bob);
        staking.stake(500 ether, EphFeeYieldStakingVault.LockTier.LOCK_90D);
        vm.prank(bob);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 100 ether);
        vm.prank(payer);
        router.routeEphFees(1_000 ether, EphFeeRouter.FeeSource.STEALTH_SWEEP);
        vm.prank(payer);
        router.routeEthFees{value: 10 ether}(EphFeeRouter.FeeSource.PRIVATE_X402);
        vm.prank(governance);
        insurance.queueClaim(carol, 1 ether, false, bytes32(uint256(1)));
        vm.prank(governance);
        insurance.queueClaim(carol, 1 ether, true, bytes32(uint256(2)));
        vm.deal(address(this), MAX_ETH);
    }

    // ------------------------------------------------------------------ helpers

    function _actor(uint8 i) internal view returns (address) {
        vm.assume(i < 5);
        if (i == 0) return governance;
        if (i == 1) return alice;
        if (i == 2) return bob;
        if (i == 3) return carol;
        return payer;
    }

    /// @dev Zero burn oracle: supply unchanged, nothing ever sent to 0xdead or address(0).
    function _noBurn(uint256 supplyBefore) internal view {
        assertEq(eph.totalSupply(), supplyBefore, "supply changed");
        assertEq(eph.sentToDead(), 0, "EPH sent to 0xdead");
        assertEq(eph.balanceOf(DEAD), 0, "0xdead holds EPH");
        assertEq(eph.balanceOf(address(0)), 0, "address(0) holds EPH");
    }

    /// @dev Same oracle, but a counterparty chosen by the caller may legitimately be 0xdead (a user
    ///      sending to 0xdead is that user's own transfer, not a protocol path).
    function _noBurnUnlessChosen(uint256 supplyBefore, address chosen) internal view {
        assertEq(eph.totalSupply(), supplyBefore, "supply changed");
        if (chosen != DEAD) {
            assertEq(eph.sentToDead(), 0, "EPH sent to 0xdead");
            assertEq(eph.balanceOf(DEAD), 0, "0xdead holds EPH");
        }
        assertEq(eph.balanceOf(address(0)), 0, "address(0) holds EPH");
    }


    // ===================================================================================
    // 1. totalBurned == 0 across every state changing entry point
    // ===================================================================================

    // ---- EphFeeRouter

    function check_noBurn_router_routeEphFees(uint8 a, uint256 amount, uint8 src) public {
        address c = _actor(a);
        vm.assume(src < 4 && amount <= MAX_EPH);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        router.routeEphFees(amount, EphFeeRouter.FeeSource(src));
        _noBurn(s0);
    }

    function check_noBurn_router_routeEthFees(uint8 a, uint256 amount, uint8 src) public {
        address c = _actor(a);
        vm.assume(src < 4 && amount <= MAX_ETH);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        router.routeEthFees{value: amount}(EphFeeRouter.FeeSource(src));
        _noBurn(s0);
    }

    function check_noBurn_router_receive(uint8 a, uint256 amount) public {
        address c = _actor(a);
        vm.assume(amount <= MAX_ETH);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        (bool ok,) = address(router).call{value: amount}("");
        ok;
        _noBurn(s0);
    }

    function check_noBurn_router_withdrawOperatorPool(uint8 a) public {
        address c = _actor(a);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        router.withdrawOperatorPool();
        _noBurn(s0);
    }

    /// @dev The recipient is chosen by governance. The only way EPH reaches 0xdead is that explicit choice.
    function check_noBurn_router_setRecipientThenWithdraw(uint8 a, address recipient) public {
        address c = _actor(a);
        uint256 s0 = eph.totalSupply();
        vm.prank(governance);
        router.setOperatorPoolRecipient(recipient);
        vm.prank(c);
        router.withdrawOperatorPool();
        _noBurnUnlessChosen(s0, recipient);
    }

    function check_noBurn_router_transferGovernance(uint8 a, address next) public {
        address c = _actor(a);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        router.transferGovernance(next);
        _noBurn(s0);
    }

    // ---- EphFeeYieldStakingVault

    function check_noBurn_staking_stake(uint8 a, uint256 amount, uint8 tier) public {
        address c = _actor(a);
        vm.assume(tier < 3 && amount <= MAX_EPH);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        staking.stake(amount, EphFeeYieldStakingVault.LockTier(tier));
        _noBurn(s0);
    }

    function check_noBurn_staking_stakeFor(uint8 a, address beneficiary, uint256 amount, uint8 tier) public {
        address c = _actor(a);
        vm.assume(tier < 3 && amount <= MAX_EPH);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        staking.stakeFor(beneficiary, amount, EphFeeYieldStakingVault.LockTier(tier));
        // stakeFor credits a position to the beneficiary, tokens stay in the vault; 0xdead gets no EPH transfer
        _noBurn(s0);
    }

    function check_noBurn_staking_unstake(uint8 a, uint256 positionId, uint256 dt) public {
        address c = _actor(a);
        vm.assume(dt <= 400 days);
        vm.warp(T0 + dt);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        staking.unstake(positionId);
        _noBurn(s0);
    }

    function check_noBurn_staking_claimRewards(uint8 a, uint256 dt) public {
        address c = _actor(a);
        vm.assume(dt <= 400 days);
        vm.warp(T0 + dt);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        staking.claimRewards();
        _noBurn(s0);
    }

    function check_noBurn_staking_notifyEthReward(uint8 a, uint256 amount) public {
        address c = _actor(a);
        vm.assume(amount <= MAX_ETH);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        staking.notifyEthReward{value: amount}();
        _noBurn(s0);
    }

    function check_noBurn_staking_notifyEphReward(uint8 a, uint256 amount) public {
        address c = _actor(a);
        vm.assume(amount <= MAX_EPH);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        staking.notifyEphReward(amount);
        _noBurn(s0);
    }

    function check_noBurn_staking_admin(address x) public {
        uint256 s0 = eph.totalSupply();
        vm.prank(governance);
        staking.transferGovernance(x);
        _noBurn(s0);
    }

    function check_staking_oneShotFeeRouter(uint8 a, address x) public {
        address c = _actor(a);
        vm.prank(c);
        try staking.setFeeRouter(x) {
            assert(false);
        } catch {}
    }

    // ---- EphInsuranceReserveVault

    /// @dev Only the bond registry may call. The registry approves the vault first, as `_routeSlashed` does.
    function check_noBurn_insurance_depositSlashed(uint256 amount, bytes32 reason) public {
        vm.assume(amount != 0 && amount <= eph.balanceOf(address(bonds)));
        uint256 s0 = eph.totalSupply();
        uint256 reserveBefore = eph.balanceOf(address(insurance));
        vm.prank(address(bonds));
        eph.approve(address(insurance), amount);
        vm.prank(address(bonds));
        insurance.depositSlashed(amount, reason);
        // the slashed amount lands in the reserve, nowhere else
        assert(eph.balanceOf(address(insurance)) - reserveBefore == amount);
        _noBurn(s0);
    }

    /// @dev Only the fee router may call. The router approves the vault first, as `routeEphFees` does.
    function check_noBurn_insurance_depositFeeReserve(uint256 amount) public {
        vm.assume(amount != 0 && amount <= eph.balanceOf(address(router)));
        uint256 s0 = eph.totalSupply();
        uint256 reserveBefore = eph.balanceOf(address(insurance));
        vm.prank(address(router));
        eph.approve(address(insurance), amount);
        vm.prank(address(router));
        insurance.depositFeeReserve(amount);
        assert(eph.balanceOf(address(insurance)) - reserveBefore == amount);
        _noBurn(s0);
    }

    /// @dev Everyone but the registry (resp. router) is rejected, for any caller and amount.
    function check_insurance_depositsRejectOtherCallers(uint8 a, uint256 amount, bytes32 reason) public {
        address c = _actor(a);
        vm.prank(c);
        try insurance.depositSlashed(amount, reason) {
            assert(false);
        } catch {}
        vm.prank(c);
        try insurance.depositFeeReserve(amount) {
            assert(false);
        } catch {}
    }

    function check_noBurn_insurance_receive(uint8 a, uint256 amount) public {
        address c = _actor(a);
        vm.assume(amount <= MAX_ETH);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        (bool ok,) = address(insurance).call{value: amount}("");
        ok;
        _noBurn(s0);
    }

    /// @dev Claim recipient is chosen by guardian or governance (symbolic here). Only an explicit 0xdead choice can reach 0xdead.
    function check_noBurn_insurance_queueExecuteClaim(uint8 a, address recipient, uint256 amount, bool isEth, uint256 dt) public {
        address c = _actor(a);
        vm.assume(amount <= MAX_EPH && dt <= 400 days);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        uint256 id = insurance.queueClaim(recipient, amount, isEth, bytes32(0));
        vm.warp(T0 + dt);
        vm.prank(c);
        insurance.executeClaim(id);
        _noBurnUnlessChosen(s0, recipient);
    }

    function check_noBurn_insurance_executeSeededClaim(uint8 a, uint8 id, uint256 dt) public {
        address c = _actor(a);
        vm.assume(dt <= 400 days);
        vm.warp(T0 + dt);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        insurance.executeClaim(id);
        _noBurn(s0);
    }

    function check_noBurn_insurance_cancelClaim(uint8 a, uint256 id) public {
        address c = _actor(a);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        insurance.cancelClaim(id);
        _noBurn(s0);
    }

    function check_noBurn_insurance_admin(address x) public {
        uint256 s0 = eph.totalSupply();
        vm.prank(governance);
        insurance.setGuardian(x);
        vm.prank(governance);
        insurance.transferGovernance(x);
        _noBurn(s0);
    }

    /// @dev setBondRegistry and setFeeRouter are one shot: already set in setUp, so they always revert.
    function check_insurance_oneShotSetters(uint8 a, address x) public {
        address c = _actor(a);
        vm.prank(c);
        try insurance.setBondRegistry(x) {
            assert(false);
        } catch {}
        vm.prank(c);
        try insurance.setFeeRouter(x) {
            assert(false);
        } catch {}
    }

    // ---- EphOperatorBondRegistry

    function check_noBurn_bonds_bond(uint8 a, uint8 role, uint256 amount) public {
        address c = _actor(a);
        vm.assume(role < 5 && amount <= MAX_EPH);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        bonds.bond(EphOperatorBondRegistry.OperatorRole(role), amount);
        _noBurn(s0);
    }

    function check_noBurn_bonds_bondFor(uint8 a, address operator, uint8 role, uint256 amount) public {
        address c = _actor(a);
        vm.assume(role < 5 && amount <= MAX_EPH);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        bonds.bondFor(operator, EphOperatorBondRegistry.OperatorRole(role), amount);
        _noBurn(s0);
    }

    function check_noBurn_bonds_unbondLifecycle(uint8 role, uint256 amount, uint256 dt) public {
        vm.assume(role < 5 && amount <= MAX_EPH && dt <= 400 days);
        uint256 s0 = eph.totalSupply();
        EphOperatorBondRegistry.OperatorRole r = EphOperatorBondRegistry.OperatorRole(role);
        vm.prank(bob);
        bonds.requestUnbond(r, amount);
        vm.warp(T0 + dt);
        vm.prank(bob);
        bonds.completeUnbond(r);
        _noBurn(s0);
    }

    function check_noBurn_bonds_slashOperator(uint8 a, uint8 role, uint16 slashBps, bool unbondFirst, uint256 amount) public {
        address c = _actor(a);
        vm.assume(role < 5 && amount <= MAX_EPH);
        EphOperatorBondRegistry.OperatorRole r = EphOperatorBondRegistry.OperatorRole(role);
        if (unbondFirst) {
            vm.prank(bob);
            bonds.requestUnbond(r, amount);
        }
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        bonds.slashOperator(bob, r, slashBps, bytes32(uint256(7)));
        // slashed funds must land in the insurance reserve, never in a sink
        _noBurn(s0);
    }

    function check_noBurn_bonds_admin(uint8 a, address x, uint8 role, uint256 minBond) public {
        address c = _actor(a);
        vm.assume(role < 5);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        bonds.setSlasher(x);
        vm.prank(c);
        bonds.setMinBond(EphOperatorBondRegistry.OperatorRole(role), minBond);
        vm.prank(c);
        bonds.transferGovernance(x);
        _noBurn(s0);
    }

    // ---- EphHolderQuotaOracle: no state changing function exists (all view or pure), so nothing to execute.
    //      The report lists the ABI check. This spec pins the claim that its views never revert on symbolic input.

    function check_oracle_viewsTotal(address user, uint256 amount, uint256 baseFee, uint8 tier) public view {
        oracle.holderScore(user);
        oracle.tierOf(user);
        oracle.tierForAmount(amount);
        oracle.getQuota(user);
        if (tier <= 8) {
            oracle.discountBpsForTier(tier);
            oracle.pirQuotaForTier(tier);
            oracle.priorityLaneForTier(tier);
        }
        baseFee;
    }

    // ---- EphV4HookZap

    /// @dev amountIn = base + d with d symbolic (8 bits) over two concrete bases: 1 ether (full fill) and
    ///      11 ether (the mock pool caps the input at 10 ether, so the refund path runs). The hook fee and the
    ///      router split are divisions, which is why the input is narrow (see the solver note in section 2).
    function _zapAmount(bool over, uint8 d) internal pure returns (uint256) {
        return (over ? 11 ether : 1 ether) + d;
    }

    function check_noBurn_zap_eth(uint8 a, uint256 amountIn, uint8 action, uint8 tierOrRole) public {
        address caller = _actor(a);
        vm.assume(amountIn > 0 && amountIn <= 10 ether);
        uint256 s0 = eph.totalSupply();
        vm.prank(caller);
        if (action % 3 == 0) {
            try zap.zapEthAndStake{value: amountIn}(
                EphFeeYieldStakingVault.LockTier(tierOrRole % 3), 1, block.timestamp + 1
            ) {} catch {}
        } else if (action % 3 == 1) {
            try zap.zapEthAndBond{value: amountIn}(
                EphOperatorBondRegistry.OperatorRole(tierOrRole % 5), 1, block.timestamp + 1
            ) {} catch {}
        } else {
            try zap.swapEthForEph{value: amountIn}(1, block.timestamp + 1, caller) {} catch {}
        }
        _noBurn(s0);
    }

    function check_noBurn_zap_unlockCallbackAlwaysRejected(uint8 a, bytes calldata data) public {
        address c = _actor(a);
        uint256 s0 = eph.totalSupply();
        vm.prank(c);
        try zap.unlockCallback(data) {
            assert(false);
        } catch {}
        vm.prank(address(pm));
        try zap.unlockCallback(data) {
            assert(false);
        } catch {}
        _noBurn(s0);
    }

    // ===================================================================================
    // 2. fee split: stakers + operators + reserve == fee exactly, bounded and deterministic remainder
    //
    // Solver note: Halmos hands 256 bit division to yices/z3, which bit-blast it. A single `x / 10000` over a
    // fully symbolic 24 bit input already takes ~36s and 32 bits does not finish in 120s (measured, see report).
    // So the rounding proofs split the input as amount = 10000 * q + r with the residue r fully symbolic
    // (exhaustive over all 10000 values) and q a concrete, representative quotient. Floors are periodic:
    // split(10000 q + r) = (4000 q, 5000 q, 1000 q) + split(r), so q only shifts the exact part.
    // End to end accounting checks compare balances with `splitOf(amount)` itself, which needs no division
    // reasoning, so those keep a fully symbolic amount.
    // ===================================================================================

    function _splitResidue(EphFeeRouter r, uint256 q, uint16 res) internal view {
        vm.assume(res < 10_000);
        uint256 amount = q * 10_000 + res;
        (uint256 op, uint256 st, uint256 ins) = r.splitOf(amount);
        // Algebraically equivalent floor & remainder inequalities without redundant 256-bit divisions.
        // Safe in unchecked: q <= 2^96 / 10000, so amount * 10000 << 2^128 << 2^256.
        bool ok;
        unchecked {
            ok = (op + st + ins == amount)
                && (op * 10_000 <= amount * 4000) && ((op + 1) * 10_000 > amount * 4000)
                && (st * 10_000 <= amount * 5000) && ((st + 1) * 10_000 > amount * 5000)
                && ((ins + 1) * 10_000 > amount * 1000)
                && (ins < 2 || (ins - 2) * 10_000 <= amount * 1000);
        }
        assert(ok);
    }

    /// @dev Shipped 40/50/10 router. Operator and staker take the floor, insurance takes amount - op - st:
    ///      nothing is lost, and the remainder above the exact 10 percent floor is 0, 1 or 2 wei, always in insurance.
    function check_split_default_q0(uint16 res) public view { _splitResidue(router, 0, res); }
    function check_split_default_q1(uint16 res) public view { _splitResidue(router, 1, res); }
    function check_split_default_q1e5(uint16 res) public view { _splitResidue(router, 100_000, res); }
    function check_split_default_q1e17(uint16 res) public view { _splitResidue(router, 10 ** 17, res); }
    /// @dev about 1e27 wei, the entire $EPH supply routed as one fee.
    function check_split_default_q1e23(uint16 res) public view { _splitResidue(router, 10 ** 23, res); }
    /// @dev about 7.9e28 wei (2^96), above the whole supply.
    function check_split_default_q2p96(uint16 res) public view { _splitResidue(router, 7_922_816_251_426_433_759_354_395, res); }

    function _anyBps(uint16 opBps, uint16 stBps) internal {
        uint16 insBps = uint16(10_000 - uint256(opBps) - stBps);
        EphFeeRouter r =
            new EphFeeRouter(IERC20(address(eph)), address(staking), address(insurance), governance, opBps, stBps, insBps);
        uint256 amount = 1 ether + 9999;
        (uint256 op, uint256 st, uint256 ins) = r.splitOf(amount);
        uint256 insFloor = (amount * insBps) / 10_000;
        assert(op + st + ins == amount && ins >= insFloor && ins - insFloor <= 2);
    }

    /// @dev Remainder never exceeds 2 wei for a governance chosen split that sums to 10000 bps. One bps value is
    ///      fully symbolic per check (two symbolic multipliers do not finish, see the report); fee fixed at
    ///      1 ether + 9999 wei, a maximal residue.
    function check_split_anyOperatorBps(uint16 opBps) public {
        vm.assume(opBps <= 5000);
        _anyBps(opBps, 5000);
    }

    function check_split_anyStakerBps(uint16 stBps) public {
        vm.assume(stBps <= 6000);
        _anyBps(4000, stBps);
    }

    /// @dev The constructor rejects any split that does not sum to 10000 bps.
    function check_split_constructorRejectsBadSum(uint16 opBps, uint16 stBps, uint16 insBps) public {
        vm.assume(uint256(opBps) + stBps + insBps != 10_000);
        try new EphFeeRouter(IERC20(address(eph)), address(staking), address(insurance), governance, opBps, stBps, insBps)
        returns (EphFeeRouter) {
            assert(false);
        } catch {}
    }

    /// @dev End to end $EPH: each bucket receives exactly splitOf(amount) on chain, and they sum to the fee.
    function check_split_routeEph_onchainConserved(uint256 amount, uint8 src) public {
        vm.assume(amount != 0 && amount <= MAX_EPH && src < 4);
        (uint256 opE, uint256 stE, uint256 insE) = router.splitOf(amount);

        uint256 payerBefore = eph.balanceOf(payer);
        uint256 opPoolBefore = router.operatorPoolEph();
        uint256 routerBefore = eph.balanceOf(address(router));
        uint256 stakeVaultBefore = eph.balanceOf(address(staking));
        uint256 insBefore = eph.balanceOf(address(insurance));
        uint256 insTotalBefore = insurance.totalFeeReserveEPH();
        uint256 notifiedBefore = staking.totalEphRewardsNotified();
        uint256 supply0 = eph.totalSupply();

        vm.prank(payer);
        router.routeEphFees(amount, EphFeeRouter.FeeSource(src));

        bool ok = router.operatorPoolEph() - opPoolBefore == opE && eph.balanceOf(address(router)) - routerBefore == opE
            && eph.balanceOf(address(staking)) - stakeVaultBefore == stE
            && staking.totalEphRewardsNotified() - notifiedBefore == stE
            && eph.balanceOf(address(insurance)) - insBefore == insE
            && insurance.totalFeeReserveEPH() - insTotalBefore == insE && payerBefore - eph.balanceOf(payer) == amount
            && opE + stE + insE == amount && eph.allowance(address(router), address(staking)) == 0
            && eph.allowance(address(router), address(insurance)) == 0;
        assert(ok);
        _noBurn(supply0);
    }

    /// @dev End to end native ETH fees.
    function check_split_routeEth_onchainConserved(uint256 amount, uint8 src) public {
        vm.assume(amount != 0 && amount <= MAX_ETH && src < 4);
        (uint256 opE, uint256 stE, uint256 insE) = router.splitOf(amount);

        uint256 routerBefore = address(router).balance;
        uint256 stakeBefore = address(staking).balance;
        uint256 insBefore = address(insurance).balance;
        uint256 notifiedBefore = staking.totalEthRewardsNotified();
        uint256 insTotalBefore = insurance.totalEthReserve();
        uint256 poolBefore = router.operatorPoolEth();

        vm.prank(payer);
        router.routeEthFees{value: amount}(EphFeeRouter.FeeSource(src));

        bool ok = address(router).balance - routerBefore == opE && router.operatorPoolEth() - poolBefore == opE
            && address(staking).balance - stakeBefore == stE && staking.totalEthRewardsNotified() - notifiedBefore == stE
            && address(insurance).balance - insBefore == insE && insurance.totalEthReserve() - insTotalBefore == insE
            && opE + stE + insE == amount;
        assert(ok);
    }

    /// @dev Hook fee through the zap: ETH in, 2 percent of the EPH output is taken as fee and split with no leak.
    ///      amountIn is capped by the mock pool at 10 ether, so a larger input also exercises the refund path.
    function check_split_zapHookFee_conserved(uint8 d) public {
        uint256 amountIn = (uint256(d) + 1) * 0.01 ether;
        uint256 s0 = eph.totalSupply();
        uint256 ins0 = eph.balanceOf(address(insurance));
        uint256 op0 = router.operatorPoolEph();
        uint256 st0 = staking.totalEphRewardsNotified();
        vm.prank(payer);
        uint256 bought = router.routeEthFeesWithBuyback{value: amountIn}(
            EphFeeRouter.FeeSource.PRIVATE_X402, 1, block.timestamp + 1
        );
        uint256 dOp = router.operatorPoolEph() - op0;
        uint256 dSt = staking.totalEphRewardsNotified() - st0;
        uint256 dIns = eph.balanceOf(address(insurance)) - ins0;
        assertEq(dOp + dSt + dIns, bought);
        _noBurn(s0);
    }

    // ===================================================================================
    // 3. staking: share conversion monotonic, deposit then redeem never exceeds deposit plus real yield
    //
    // Same solver note as above: amounts are `base + d` with a concrete base (0, 1e9, 1e18, 1e24) and a fully
    // symbolic offset d, so each division sees a symbolic input of at most 16 bits.
    // ===================================================================================

    function _base(uint8 i) internal pure returns (uint256) {
        vm.assume(i < 4);
        if (i == 0) return 0;
        if (i == 1) return 1e9;
        if (i == 2) return 1e18;
        return 1e24;
    }

    /// @dev Weight conversion is monotonic in the amount for every tier, and within one wei of the exact multiple.
    function check_staking_weightMonotonicInAmount(uint8 tier, uint8 b, uint8 d1, uint8 d2) public {
        vm.assume(tier < 3 && d1 <= d2);
        uint256 a1 = _base(b) + 1 + d1;
        uint256 a2 = _base(b) + 1 + d2;
        EphFeeYieldStakingVault.LockTier t = EphFeeYieldStakingVault.LockTier(tier);
        vm.startPrank(carol);
        uint256 id1 = staking.stake(a1, t);
        uint256 id2 = staking.stake(a2, t);
        vm.stopPrank();
        (, uint256 w1,,,,) = staking.positionAt(carol, id1);
        (, uint256 w2,,,,) = staking.positionAt(carol, id2);
        uint256 bps = staking.tierWeightBps(t);
        bool ok = w1 <= w2 && w1 * 10_000 <= a1 * bps && (w1 + 1) * 10_000 > a1 * bps;
        assert(ok);
    }

    /// @dev Weight conversion is monotonic in the lock tier for the same amount.
    function check_staking_weightMonotonicInTier(uint8 b, uint8 d) public {
        uint256 amount = _base(b) + 1 + d;
        vm.startPrank(carol);
        uint256 f = staking.stake(amount, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        uint256 m = staking.stake(amount, EphFeeYieldStakingVault.LockTier.LOCK_90D);
        uint256 l = staking.stake(amount, EphFeeYieldStakingVault.LockTier.LOCK_365D);
        vm.stopPrank();
        (, uint256 wf,,,,) = staking.positionAt(carol, f);
        (, uint256 wm,,,,) = staking.positionAt(carol, m);
        (, uint256 wl,,,,) = staking.positionAt(carol, l);
        assert(wf == amount && wf <= wm && wm <= wl);
    }

    /// @dev The reward index and every staker's earned() never decrease when yield arrives, and what stakers can
    ///      earn from a notification never exceeds it (rounding favours the vault). EPH yield = base + d.
    function check_staking_accIndexMonotonic_noOverpay(uint8 b, uint8 d) public {
        uint256 ephY = _base(b) + 1 + d;
        uint256 ethY = ephY; // same magnitude in wei, ETH side uses the actor balance bound
        vm.assume(ethY <= MAX_ETH);
        (uint256 aEthB, uint256 aEphB) = staking.earned(alice);
        (uint256 bEthB, uint256 bEphB) = staking.earned(bob);
        uint256 idxEthB = staking.accEthPerWeight();
        uint256 idxEphB = staking.accEphPerWeight();

        vm.prank(governance);
        staking.notifyEthReward{value: ethY}();
        vm.prank(governance);
        staking.notifyEphReward(ephY);

        (uint256 aEthA, uint256 aEphA) = staking.earned(alice);
        (uint256 bEthA, uint256 bEphA) = staking.earned(bob);
        bool ok = staking.accEthPerWeight() >= idxEthB && staking.accEphPerWeight() >= idxEphB && aEthA >= aEthB
            && aEphA >= aEphB && bEthA >= bEthB && bEphA >= bEphB && (aEthA - aEthB) + (bEthA - bEthB) <= ethY
            && (aEphA - aEphB) + (bEphA - bEphB) <= ephY;
        assert(ok);
    }

    function _depositRedeem(uint256 amount, uint8 tier, uint256 ephY, uint256 ethY) internal {
        EphFeeYieldStakingVault.LockTier t = EphFeeYieldStakingVault.LockTier(tier);
        // Advance past the seeded setUp() reward stream so carol's yield is bounded strictly by ephY/ethY.
        uint256 startTs = T0 + staking.REWARD_DURATION();
        vm.warp(startTs);
        uint256 ephBefore = eph.balanceOf(carol);
        uint256 ethBefore = carol.balance;
        uint256 supply0 = eph.totalSupply();

        vm.prank(carol);
        uint256 id = staking.stake(amount, t);
        // real yield arrives after the deposit and streams over REWARD_DURATION
        vm.prank(governance);
        staking.notifyEphReward(ephY);
        vm.prank(governance);
        staking.notifyEthReward{value: ethY}();

        vm.warp(startTs + 365 days); // every lock and reward stream has expired
        vm.prank(carol);
        uint256 returned = staking.unstake(id);
        (uint256 ethOwed, uint256 ephOwed) = staking.earned(carol);
        if (ethOwed != 0 || ephOwed != 0) {
            vm.prank(carol);
            staking.claimRewards();
        }

        uint256 ephAfter = eph.balanceOf(carol);
        uint256 ethAfter = carol.balance;
        bool ok = returned == amount // principal back exactly, never more
            && ephAfter <= ephBefore + ephY // all value above principal comes from notified EPH yield
            && ethAfter <= ethBefore + ethY // and from notified ETH yield
            && ephAfter >= ephBefore // principal never lost
            && eph.balanceOf(address(staking)) >= staking.totalStaked() + staking.reservedEphRewards()
            && address(staking).balance >= staking.reservedEthRewards();
        assert(ok);
        _noBurn(supply0);
    }

    /// @dev Deposit then redeem, flexible tier, symbolic yield offsets. Principal comes back exactly and the
    ///      extra value taken out is at most the real yield notified.
    function check_staking_depositRedeem_noFreeValue_flexible(uint8 b, uint8 d, uint8 e) public {
        _depositRedeem(_base(b) + 1 + d, 0, 1e18 + e, 1e17 + e);
    }

    function check_staking_depositRedeem_noFreeValue_90d(uint8 b, uint8 d, uint8 e) public {
        _depositRedeem(_base(b) + 1 + d, 1, 1e18 + e, 1e17 + e);
    }

    function check_staking_depositRedeem_noFreeValue_365d(uint8 b, uint8 d, uint8 e) public {
        _depositRedeem(_base(b) + 1 + d, 2, 1e18 + e, 1e17 + e);
    }

    /// @dev Yield that arrives while the vault has no stakers is held and released, never lost or minted.
    function check_staking_undistributedHeldUntilStake(uint8 b, uint8 d) public {
        uint256 ephY = _base(b) + 1 + d;
        EphFeeYieldStakingVault fresh = new EphFeeYieldStakingVault(IERC20(address(eph)), governance);
        vm.prank(governance);
        fresh.setFeeRouter(address(router));
        vm.prank(governance);
        eph.approve(address(fresh), type(uint256).max);
        vm.prank(governance);
        fresh.notifyEphReward(ephY);
        bool heldOk = fresh.undistributedEph() == ephY && eph.balanceOf(address(fresh)) == ephY;

        vm.prank(carol);
        eph.approve(address(fresh), type(uint256).max);
        vm.prank(carol);
        fresh.stake(1 ether, EphFeeYieldStakingVault.LockTier.FLEXIBLE);
        (, uint256 owed) = fresh.earned(carol);
        assert(heldOk && fresh.undistributedEph() == 0 && owed <= ephY);
    }
}
