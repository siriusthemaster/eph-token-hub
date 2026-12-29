// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IPoolManagerV4} from "../src/interfaces/IPoolManagerV4.sol";
import {MockEPH} from "../src/mocks/MockEPH.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphHolderQuotaOracle} from "../src/EphHolderQuotaOracle.sol";
import {EphV4HookZap} from "../src/EphV4HookZap.sol";
import {MockPoolManagerV4} from "../test/mocks/MockPoolManagerV4.sol";

/// @title VerifyPostDeploy
/// @notice Local dry-run post-deploy verification. Deploys the 5 core zero-burn contracts
///         (insurance vault, staking vault, bond registry, fee router, holder quota oracle)
///         plus EphV4HookZap against a mock PoolManager, performs the production wiring
///         sequence, then asserts: 50/40/10 splits, 0 percent burn, immutable wiring and
///         access controls.
/// @dev Author: Sirius (@siriusthemaster).
///      Never broadcasts: only vm.prank is used, so even `--broadcast` sends nothing.
///      Refuses to run unless chainid is 31337 (local Anvil or in-memory EVM).
///      Run: forge script contracts/script/VerifyPostDeploy.s.sol --fork-url http://127.0.0.1:8545
contract VerifyPostDeploy is Script {
    uint256 internal constant OP_BPS = 5_000;
    uint256 internal constant STAKER_BPS = 4_000;
    uint256 internal constant INS_BPS = 1_000;
    uint256 internal constant SUPPLY = 1_000_000_000 ether;

    address internal constant LIVE_HOOK = 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    // Disposable, well-known local identities. No private keys are used at all.
    address internal deployer = address(0xD0);
    address internal governance = address(0xA11CE);
    address internal stranger = address(0xBAD);
    address internal user = address(0xA1);
    address internal payer = address(0xD4);

    MockEPH internal eph;
    EphInsuranceReserveVault internal insurance;
    EphFeeYieldStakingVault internal staking;
    EphOperatorBondRegistry internal bonds;
    EphFeeRouter internal router;
    EphHolderQuotaOracle internal oracle;
    EphV4HookZap internal zap;
    MockPoolManagerV4 internal pm;

    uint256 internal checks;

    function run() external {
        require(block.chainid == 31337, "VerifyPostDeploy: local chain id 31337 only");

        _deploy();
        _verifyImmutableWiring();
        _verifyConstructorGuards();
        _verifyAccessControls();
        _verifySplitsAndZeroBurn();
        _verifyHookZapPaths();
        _verifyGovernanceHandoffLocked();

        console2.log("VerifyPostDeploy: ALL CHECKS PASSED, count =", checks);
    }

    // ------------------------------------------------------------------ deploy

    function _deploy() internal {
        vm.startPrank(deployer);
        eph = new MockEPH(SUPPLY);
        insurance = new EphInsuranceReserveVault(IERC20(address(eph)), governance);
        staking = new EphFeeYieldStakingVault(IERC20(address(eph)), governance);
        bonds = new EphOperatorBondRegistry(IERC20(address(eph)), address(insurance), governance);
        router = new EphFeeRouter(
            IERC20(address(eph)), address(staking), address(insurance), governance, 5_000, 4_000, 1_000
        );
        oracle = new EphHolderQuotaOracle(address(staking), address(bonds));

        pm = new MockPoolManagerV4(10_000_000);
        eph.transfer(address(pm), 500_000_000 ether);
        eph.transfer(payer, 100_000_000 ether);
        eph.transfer(user, 10_000_000 ether);

        IPoolManagerV4.PoolKey memory key = _key();
        zap = new EphV4HookZap(IPoolManagerV4(address(pm)), IERC20(address(eph)), staking, bonds, key);
        vm.stopPrank();

        // Production wiring sequence, executed by governance.
        vm.startPrank(governance);
        insurance.setBondRegistry(address(bonds));
        insurance.setFeeRouter(address(router));
        staking.setFeeRouter(address(router));
        router.setBuybackZap(address(zap));
        vm.stopPrank();

        console2.log("MockEPH", address(eph));
        console2.log("EphInsuranceReserveVault", address(insurance));
        console2.log("EphFeeYieldStakingVault", address(staking));
        console2.log("EphOperatorBondRegistry", address(bonds));
        console2.log("EphFeeRouter", address(router));
        console2.log("EphHolderQuotaOracle", address(oracle));
        console2.log("EphV4HookZap", address(zap));
    }

    function _key() internal view returns (IPoolManagerV4.PoolKey memory) {
        return IPoolManagerV4.PoolKey({
            currency0: address(0), currency1: address(eph), fee: 0, tickSpacing: 60, hooks: LIVE_HOOK
        });
    }

    // ------------------------------------------------------------ immutable wiring

    function _verifyImmutableWiring() internal {
        // Router
        _eq(address(router.ephToken()), address(eph), "router.ephToken");
        _eq(address(router.stakingVault()), address(staking), "router.stakingVault");
        _eq(address(router.insuranceVault()), address(insurance), "router.insuranceVault");
        _eq(router.insuranceVaultAddress(), address(insurance), "router.insuranceVaultAddress");
        _eq(address(router.buybackZap()), address(zap), "router.buybackZap");
        _eq(router.governance(), governance, "router.governance");
        _eq(router.operatorPoolRecipient(), governance, "router.operatorPoolRecipient default");

        // Vaults and registry
        _eq(address(staking.ephToken()), address(eph), "staking.ephToken");
        _eq(staking.feeRouter(), address(router), "staking.feeRouter");
        _eq(staking.governance(), governance, "staking.governance");
        _eq(address(insurance.ephToken()), address(eph), "insurance.ephToken");
        _eq(insurance.bondRegistry(), address(bonds), "insurance.bondRegistry");
        _eq(insurance.feeRouter(), address(router), "insurance.feeRouter");
        _eq(insurance.governance(), governance, "insurance.governance");
        _eq(address(bonds.ephToken()), address(eph), "bonds.ephToken");
        _eq(address(bonds.insuranceVault()), address(insurance), "bonds.insuranceVault");
        _eq(bonds.governance(), governance, "bonds.governance");
        _eq(bonds.slasher(), governance, "bonds.slasher default");

        // Oracle
        _eq(address(oracle.stakingVault()), address(staking), "oracle.stakingVault");
        _eq(address(oracle.bondRegistry()), address(bonds), "oracle.bondRegistry");

        // Zap
        _eq(address(zap.poolManager()), address(pm), "zap.poolManager");
        _eq(address(zap.ephToken()), address(eph), "zap.ephToken");
        _eq(address(zap.stakingVault()), address(staking), "zap.stakingVault");
        _eq(address(zap.bondRegistry()), address(bonds), "zap.bondRegistry");
        _eq(zap.currency0(), address(0), "zap.currency0 is native ETH");
        _eq(zap.currency1(), address(eph), "zap.currency1 is EPH");
        _eq(zap.hooks(), LIVE_HOOK, "zap.hooks");
        _eq(uint256(zap.poolId()), uint256(keccak256(abi.encode(_key()))), "zap.poolId matches PoolKey");

        // Split immutables, exactly 50/40/10 and summing to 100 percent.
        _eq(uint256(router.operatorBps()), OP_BPS, "router.operatorBps 50 percent");
        _eq(uint256(router.stakerBps()), STAKER_BPS, "router.stakerBps 40 percent");
        _eq(uint256(router.insuranceBps()), INS_BPS, "router.insuranceBps 10 percent");
        _eq(
            uint256(router.operatorBps()) + router.stakerBps() + router.insuranceBps(),
            router.BPS_DENOMINATOR(),
            "split sums to 10000"
        );

        // Zero burn constants.
        _eq(uint256(router.SUPPLY_REDUCTION_BPS()), 0, "router.SUPPLY_REDUCTION_BPS == 0");
        _eq(uint256(zap.SUPPLY_REDUCTION_BPS()), 0, "zap.SUPPLY_REDUCTION_BPS == 0");

        // Wiring is set-once: a second call must revert AlreadySet even for governance.
        vm.startPrank(governance);
        _reverts(
            address(insurance),
            abi.encodeCall(insurance.setBondRegistry, (address(0x1234))),
            EphInsuranceReserveVault.AlreadySet.selector,
            "insurance.setBondRegistry is set-once"
        );
        _reverts(
            address(insurance),
            abi.encodeCall(insurance.setFeeRouter, (address(0x1234))),
            EphInsuranceReserveVault.AlreadySet.selector,
            "insurance.setFeeRouter is set-once"
        );
        _reverts(
            address(staking),
            abi.encodeCall(staking.setFeeRouter, (address(0x1234))),
            EphFeeYieldStakingVault.AlreadySet.selector,
            "staking.setFeeRouter is set-once"
        );
        vm.stopPrank();
    }

    function _verifyConstructorGuards() internal {
        vm.expectRevert(abi.encodeWithSelector(EphFeeRouter.SplitMustEqualDenominator.selector, 9_900));
        new EphFeeRouter(IERC20(address(eph)), address(staking), address(insurance), governance, 5_000, 4_000, 900);
        _ok(true, "router rejects split that does not sum to 10000");

        vm.expectRevert(EphFeeRouter.ZeroAddress.selector);
        new EphFeeRouter(IERC20(address(eph)), address(0), address(insurance), governance, 5_000, 4_000, 1_000);
        _ok(true, "router rejects zero staking vault");

        // Zap rejects a pool key whose currency1 is not the configured EPH token.
        IPoolManagerV4.PoolKey memory bad = _key();
        bad.currency1 = address(0xBEEF);
        vm.expectRevert(EphV4HookZap.InvalidPoolKey.selector);
        new EphV4HookZap(IPoolManagerV4(address(pm)), IERC20(address(eph)), staking, bonds, bad);
        _ok(true, "zap rejects pool key with wrong currency1");
    }

    // ----------------------------------------------------------- access controls

    function _verifyAccessControls() internal {
        vm.startPrank(stranger);
        bytes4 notGov = EphFeeRouter.NotGovernance.selector; // identical signature in every contract

        _reverts(address(router), abi.encodeCall(router.setBuybackZap, (stranger)), notGov, "router.setBuybackZap onlyGov");
        _reverts(
            address(router),
            abi.encodeCall(router.setOperatorPoolRecipient, (stranger)),
            notGov,
            "router.setOperatorPoolRecipient onlyGov"
        );
        _reverts(
            address(router), abi.encodeCall(router.transferGovernance, (stranger)), notGov, "router.transferGovernance onlyGov"
        );
        _reverts(
            address(router), abi.encodeCall(router.withdrawOperatorPool, ()), notGov, "router.withdrawOperatorPool restricted"
        );
        _reverts(address(staking), abi.encodeCall(staking.setFeeRouter, (stranger)), notGov, "staking.setFeeRouter onlyGov");
        _reverts(
            address(staking), abi.encodeCall(staking.transferGovernance, (stranger)), notGov, "staking.transferGovernance onlyGov"
        );
        _reverts(
            address(staking),
            abi.encodeCall(staking.notifyEphReward, (1 ether)),
            EphFeeYieldStakingVault.NotRewardNotifier.selector,
            "staking.notifyEphReward only router or gov"
        );
        _reverts(
            address(insurance), abi.encodeCall(insurance.setBondRegistry, (stranger)), notGov, "insurance.setBondRegistry onlyGov"
        );
        _reverts(address(insurance), abi.encodeCall(insurance.setGuardian, (stranger)), notGov, "insurance.setGuardian onlyGov");
        _reverts(
            address(insurance),
            abi.encodeCall(insurance.depositSlashed, (1 ether, bytes32(0))),
            EphInsuranceReserveVault.NotBondRegistry.selector,
            "insurance.depositSlashed only registry"
        );
        _reverts(
            address(insurance),
            abi.encodeCall(insurance.depositFeeReserve, (1 ether)),
            EphInsuranceReserveVault.NotFeeRouter.selector,
            "insurance.depositFeeReserve only router"
        );
        _reverts(
            address(insurance),
            abi.encodeCall(insurance.queueClaim, (stranger, 1 ether, false, bytes32(0))),
            EphInsuranceReserveVault.NotGuardianOrGovernance.selector,
            "insurance.queueClaim only guardian or gov"
        );
        _reverts(address(bonds), abi.encodeCall(bonds.setSlasher, (stranger)), notGov, "bonds.setSlasher onlyGov");
        _reverts(
            address(bonds),
            abi.encodeCall(bonds.setMinBond, (EphOperatorBondRegistry.OperatorRole.PIR_NODE, 1)),
            notGov,
            "bonds.setMinBond onlyGov"
        );
        _reverts(
            address(bonds),
            abi.encodeCall(bonds.slashOperator, (user, EphOperatorBondRegistry.OperatorRole.PIR_NODE, 1_000, bytes32(0))),
            EphOperatorBondRegistry.NotSlasher.selector,
            "bonds.slashOperator only slasher or gov"
        );
        _reverts(
            address(zap),
            abi.encodeCall(zap.unlockCallback, (abi.encode(uint256(1), uint256(1)))),
            EphV4HookZap.NotPoolManager.selector,
            "zap.unlockCallback only poolManager"
        );
        vm.stopPrank();

        // Even the pool manager cannot invoke the callback outside an in-flight unlock.
        vm.prank(address(pm));
        (bool ok, bytes memory ret) = address(zap).call(abi.encodeCall(zap.unlockCallback, (abi.encode(uint256(1), uint256(1)))));
        _ok(!ok && bytes4(ret) == EphV4HookZap.UnlockNotInProgress.selector, "zap.unlockCallback needs unlock pending");

        // Direct ETH to the zap is refused (only PoolManager refunds are accepted).
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        (ok, ret) = address(zap).call{value: 1 wei}("");
        _ok(!ok && bytes4(ret) == EphV4HookZap.DirectEthNotAccepted.selector, "zap rejects direct ETH");

        // Zap exposes no burn or privileged setter surface.
        _noSelector(address(zap), "burn(uint256)", "zap has no burn()");
        _noSelector(address(router), "burn(uint256)", "router has no burn()");
        _noSelector(address(staking), "burn(uint256)", "staking has no burn()");
        _noSelector(address(zap), "transferGovernance(address)", "zap has no governance (immutable wiring)");
    }

    // -------------------------------------------------- 50/40/10 and 0 percent burn

    function _verifySplitsAndZeroBurn() internal {
        // Seed one staker so staker rewards have weight.
        vm.startPrank(user);
        eph.approve(address(staking), type(uint256).max);
        staking.stake(5_000 ether, EphFeeYieldStakingVault.LockTier.LOCK_90D);
        vm.stopPrank();

        uint256 supplyBefore = eph.totalSupply();

        // splitOf, exact and with a rounding remainder that must land on insurance.
        (uint256 o, uint256 s, uint256 i) = router.splitOf(10_000 ether);
        _eq(o, 5_000 ether, "splitOf operators 50 percent");
        _eq(s, 4_000 ether, "splitOf stakers 40 percent");
        _eq(i, 1_000 ether, "splitOf insurance 10 percent");
        (o, s, i) = router.splitOf(10_001);
        _eq(o + s + i, 10_001, "splitOf dust fully accounted");
        _eq(i, 10_001 - 5_000 - 4_000, "splitOf dust goes to insurance");

        _splitEph();
        _splitEth();
        _slashAndBurnCheck(supplyBefore);
    }

    function _splitEph() internal {
        (uint256 o, uint256 s, uint256 i) = (0, 0, 0);
        // EPH route: 10_000 EPH.
        uint256 stakingEphBefore = eph.balanceOf(address(staking));
        uint256 insEphBefore = eph.balanceOf(address(insurance));
        uint256 routerEphBefore = eph.balanceOf(address(router));
        vm.startPrank(payer);
        eph.approve(address(router), type(uint256).max);
        router.routeEphFees(10_000 ether, EphFeeRouter.FeeSource.PRIVATE_X402);
        vm.stopPrank();
        _eq(router.operatorPoolEph(), 5_000 ether, "EPH route: operator pool 50 percent");
        _eq(eph.balanceOf(address(staking)) - stakingEphBefore, 4_000 ether, "EPH route: staking vault +40 percent");
        _eq(eph.balanceOf(address(insurance)) - insEphBefore, 1_000 ether, "EPH route: insurance +10 percent");
        _eq(eph.balanceOf(address(router)) - routerEphBefore, 5_000 ether, "EPH route: router holds only operator share");
        _eq(router.totalEphRouted(), 10_000 ether, "EPH route: totalEphRouted");
        _eq(insurance.totalFeeReserveEPH(), 1_000 ether, "EPH route: insurance accounting");

        // EPH route with odd amount: nothing lost, remainder to insurance.
        uint256 odd = 10_001 ether + 7 wei;
        (o, s, i) = router.splitOf(odd);
        uint256 opPoolBefore = router.operatorPoolEph();
        vm.prank(payer);
        router.routeEphFees(odd, EphFeeRouter.FeeSource.PIR_QUERY);
        _eq(router.operatorPoolEph() - opPoolBefore, o, "odd EPH route: operator share");
        _eq(o + s + i, odd, "odd EPH route: shares sum to input");

    }

    function _splitEth() internal {
        // ETH route: 10 ETH.
        uint256 stakingEthBefore = address(staking).balance;
        uint256 insEthBefore = address(insurance).balance;
        vm.deal(payer, 100 ether);
        vm.prank(payer);
        router.routeEthFees{value: 10 ether}(EphFeeRouter.FeeSource.STEALTH_SWEEP);
        _eq(router.operatorPoolEth(), 5 ether, "ETH route: operator pool 50 percent");
        _eq(address(staking).balance - stakingEthBefore, 4 ether, "ETH route: staking vault +40 percent");
        _eq(address(insurance).balance - insEthBefore, 1 ether, "ETH route: insurance +10 percent");
        _eq(address(router).balance, 5 ether, "ETH route: router holds only operator share");
        _eq(insurance.totalEthReserve(), 1 ether, "ETH route: insurance accounting");

        // Plain ETH transfer is routed as a stealth sweep with the same split.
        vm.prank(payer);
        (bool ok,) = address(router).call{value: 1 ether}("");
        _ok(ok, "plain ETH transfer to router succeeds");
        _eq(router.totalEthRouted(), 11 ether, "plain ETH counted in totalEthRouted");
        _eq(router.operatorPoolEth(), 5.5 ether, "plain ETH: operator share 50 percent");

        // Operator withdrawal pays out in full, and only to the configured recipient.
        uint256 govEph = eph.balanceOf(governance);
        uint256 govEth = governance.balance;
        uint256 poolEph = router.operatorPoolEph();
        uint256 poolEth = router.operatorPoolEth();
        vm.prank(governance);
        router.withdrawOperatorPool();
        _eq(eph.balanceOf(governance) - govEph, poolEph, "withdraw: EPH paid in full");
        _eq(governance.balance - govEth, poolEth, "withdraw: ETH paid in full");
        _eq(router.operatorPoolEph(), 0, "withdraw: EPH pool zeroed");
        _eq(router.operatorPoolEth(), 0, "withdraw: ETH pool zeroed");

    }

    function _slashAndBurnCheck(uint256 supplyBefore) internal {
        // Slash path: 100 percent of slashed EPH reaches insurance, none burned.
        vm.startPrank(user);
        eph.approve(address(bonds), type(uint256).max);
        bonds.bond(EphOperatorBondRegistry.OperatorRole.PIR_NODE, 5_000 ether);
        vm.stopPrank();
        uint256 insBeforeSlash = eph.balanceOf(address(insurance));
        vm.prank(governance);
        uint256 slashed =
            bonds.slashOperator(user, EphOperatorBondRegistry.OperatorRole.PIR_NODE, 2_000, keccak256("evidence"));
        _eq(slashed, 1_000 ether, "slash: 20 percent of 5000 EPH");
        _eq(eph.balanceOf(address(insurance)) - insBeforeSlash, slashed, "slash: 100 percent to insurance");
        _eq(insurance.totalSlashedEPH(), slashed, "slash: insurance accounting");

        // Zero burn: supply constant, nothing at the zero or dead address.
        _eq(eph.totalSupply(), supplyBefore, "totalSupply unchanged by routing and slashing");
        _eq(eph.totalSupply(), SUPPLY, "totalSupply equals genesis supply");
        _eq(eph.balanceOf(DEAD), 0, "no EPH at dead address");
        _eq(eph.balanceOf(address(0)), 0, "no EPH at zero address");
    }

    // ------------------------------------------------------------- hook zap paths

    function _verifyHookZapPaths() internal {
        uint256 supplyBefore = eph.totalSupply();
        uint256 deadline = block.timestamp + 1 hours;

        // Path A1: ETH -> EPH -> stake for user, 2 percent mock hook fee, zero residual.
        vm.deal(user, 10 ether);
        uint256 stakedBefore = staking.totalStakedOf(user);
        vm.prank(user);
        (uint256 ephOut,) = zap.zapEthAndStake{value: 1 ether}(EphFeeYieldStakingVault.LockTier.FLEXIBLE, 1, deadline);
        _eq(ephOut, uint256(1 ether) * 98 / 100 * 10_000_000, "zapEthAndStake: EPH out after 2 percent hook fee");
        _eq(staking.totalStakedOf(user) - stakedBefore, ephOut, "zapEthAndStake: staked for beneficiary");
        _zeroResidual("after zapEthAndStake");

        // Path A2: ETH -> EPH -> bond for user.
        uint256 bondedBefore = bonds.totalBondedOf(user);
        vm.prank(user);
        ephOut = zap.zapEthAndBond{value: 1 ether}(EphOperatorBondRegistry.OperatorRole.XMSS_WITNESS, 1, deadline);
        _eq(bonds.totalBondedOf(user) - bondedBefore, ephOut, "zapEthAndBond: bonded for operator");
        _zeroResidual("after zapEthAndBond");

        // Path B: router buyback, 50/40/10 applied to bought EPH.
        uint256 opBefore = router.operatorPoolEph();
        uint256 stakingBefore = eph.balanceOf(address(staking));
        uint256 insBefore = eph.balanceOf(address(insurance));
        vm.deal(payer, 5 ether);
        vm.prank(payer);
        uint256 bought = router.routeEthFeesWithBuyback{value: 2 ether}(EphFeeRouter.FeeSource.PRIVATE_X402, 1, deadline);
        (uint256 o, uint256 s, uint256 i) = router.splitOf(bought);
        _eq(router.operatorPoolEph() - opBefore, o, "buyback: operator share 50 percent");
        _eq(eph.balanceOf(address(staking)) - stakingBefore, s, "buyback: staking share 40 percent");
        _eq(eph.balanceOf(address(insurance)) - insBefore, i, "buyback: insurance share 10 percent");
        _eq(o * 2, bought - (bought % 2) , "buyback: operator is half of bought EPH (even amount)");
        _eq(o + s + i, bought, "buyback: shares sum to bought EPH");
        _zeroResidual("after buyback");

        // Zero burn across all zap paths.
        _eq(eph.totalSupply(), supplyBefore, "totalSupply unchanged by zap paths");
        _eq(eph.balanceOf(DEAD), 0, "no EPH at dead address after zaps");

        _zapGuards(deadline);
    }

    function _zapGuards(uint256 deadline) internal {
        // Slippage and deadline guards revert, they do not silently succeed.
        vm.prank(user);
        _revertsWithValue(
            address(zap),
            abi.encodeCall(zap.zapEthAndStake, (EphFeeYieldStakingVault.LockTier.FLEXIBLE, type(uint256).max, deadline)),
            1 ether,
            EphV4HookZap.InsufficientOutput.selector,
            "zap reverts when minEphOut is not met"
        );
        vm.prank(user);
        _revertsWithValue(
            address(zap),
            abi.encodeCall(zap.zapEthAndStake, (EphFeeYieldStakingVault.LockTier.FLEXIBLE, 1, block.timestamp - 1)),
            1 ether,
            EphV4HookZap.DeadlineExpired.selector,
            "zap reverts when deadline passed"
        );
    }

    function _verifyGovernanceHandoffLocked() internal {
        // Governance handoff works for the real owner and the old owner then loses rights.
        address next = address(0xBEEF1);
        vm.prank(governance);
        router.transferGovernance(next);
        _eq(router.governance(), governance, "router governance unchanged until accepted");
        vm.prank(next);
        router.acceptGovernance();
        _eq(router.governance(), next, "router governance handed off (2-step)");
        vm.prank(governance);
        (bool ok, bytes memory ret) = address(router).call(abi.encodeCall(router.setBuybackZap, (address(0x77))));
        _ok(!ok && bytes4(ret) == EphFeeRouter.NotGovernance.selector, "old governance loses router rights");
        // Restore for idempotence within this run.
        vm.prank(next);
        router.transferGovernance(governance);
        vm.prank(governance);
        router.acceptGovernance();
        _eq(router.governance(), governance, "router governance restored (2-step)");
    }

    // ------------------------------------------------------------------- helpers

    function _zeroResidual(string memory where_) internal {
        _eq(address(zap).balance, 0, string.concat("zap ETH residual zero ", where_));
        _eq(eph.balanceOf(address(zap)), 0, string.concat("zap EPH residual zero ", where_));
    }

    function _eq(uint256 a, uint256 b, string memory label) internal {
        if (a != b) {
            console2.log("FAIL", label);
            console2.log("  got     ", a);
            console2.log("  expected", b);
            revert(string.concat("VERIFY FAIL: ", label));
        }
        _ok(true, label);
    }

    function _eq(address a, address b, string memory label) internal {
        _eq(uint256(uint160(a)), uint256(uint160(b)), label);
    }

    function _ok(bool cond, string memory label) internal {
        if (!cond) {
            console2.log("FAIL", label);
            revert(string.concat("VERIFY FAIL: ", label));
        }
        checks++;
        console2.log("PASS", label);
    }

    /// @dev Calls from the currently active prank and requires a revert with `selector`.
    function _reverts(address target, bytes memory data, bytes4 selector, string memory label) internal {
        (bool ok, bytes memory ret) = target.call(data);
        _ok(!ok && ret.length >= 4 && bytes4(ret) == selector, label);
    }

    function _revertsWithValue(address target, bytes memory data, uint256 value, bytes4 selector, string memory label)
        internal
    {
        (bool ok, bytes memory ret) = target.call{value: value}(data);
        _ok(!ok && ret.length >= 4 && bytes4(ret) == selector, label);
    }

    function _noSelector(address target, string memory sig, string memory label) internal {
        (bool ok, bytes memory ret) = target.staticcall(abi.encodeWithSignature(sig, uint256(1)));
        // A missing function reverts with empty data (no fallback); a present one would not.
        _ok(!ok && ret.length == 0, label);
    }
}
