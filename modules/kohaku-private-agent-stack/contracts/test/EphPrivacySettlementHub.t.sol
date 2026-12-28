// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {EphPrivacySettlementHub as Hub} from "../src/EphPrivacySettlementHub.sol";
import {ISwapToEph} from "../src/interfaces/ISwapToEph.sol";

contract MockToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[to] += a;
        return true;
    }
}

/// @dev Swap hook holding $EPH inventory. Rate: 1 ETH = 2000 EPH, 1 USDC unit = 1 EPH unit.
contract MockSwap is ISwapToEph {
    MockToken public immutable eph;
    uint256 public rateEth = 2000;
    bool public starve;

    constructor(MockToken e) {
        eph = e;
    }

    function setStarve(bool s) external {
        starve = s;
    }

    function swapToEph(address assetIn, uint256 amountIn, uint256) external payable returns (uint256 out) {
        if (starve) return 0;
        out = assetIn == address(0) ? amountIn * rateEth : amountIn;
        eph.transfer(msg.sender, out);
    }
}

contract HubTest is Test {
    address constant EPH = 0xc1A5D2A623C44408553Fe720570530e1710b9F46;
    MockToken eph;
    MockToken usdc;
    MockSwap swap;
    Hub hub;

    address slasher = address(0x51A5);
    address relayer = address(0xE1);
    address pir = address(0xE2);
    address asp = address(0xE3);
    address payer = address(0x9A);
    uint256 aspSignerPk = 0xA5A5;
    address aspSigner;

    uint256 constant MIN_BOND = 1000 ether;

    function setUp() public {
        vm.warp(1_800_000_000);
        MockToken impl = new MockToken();
        vm.etch(EPH, address(impl).code);
        eph = MockToken(EPH);
        usdc = new MockToken();
        swap = new MockSwap(eph);
        eph.mint(address(swap), 1e30);
        hub = new Hub(ISwapToEph(address(swap)), slasher, MIN_BOND, 3 days, 1 days, 5000, 1000);
        aspSigner = vm.addr(aspSignerPk);
        for (uint256 i = 0; i < 3; i++) {
            address op = [relayer, pir, asp][i];
            eph.mint(op, 10_000 ether);
            vm.startPrank(op);
            eph.approve(address(hub), type(uint256).max);
            hub.bond(Hub.Role(i), 2000 ether, op == asp ? aspSigner : op);
            vm.stopPrank();
        }
        eph.mint(payer, 10_000 ether);
        vm.prank(payer);
        eph.approve(address(hub), type(uint256).max);
        usdc.mint(payer, 1e12);
        vm.prank(payer);
        usdc.approve(address(hub), type(uint256).max);
        vm.deal(payer, 100 ether);
    }

    function _conserved() internal view {
        assertEq(hub.hubBalance(), hub.accountedBalance(), "hub balance == accounted liabilities");
    }

    // ------------------------------------------------------------ bonds

    function test_ThreeRolesBonded() public view {
        assertTrue(hub.isActive(Hub.Role.Relayer, relayer));
        assertTrue(hub.isActive(Hub.Role.PirNode, pir));
        assertTrue(hub.isActive(Hub.Role.AspProver, asp));
        assertEq(hub.totalBonded(), 6000 ether);
        assertEq(hub.EPH(), EPH);
    }

    function test_UnbondDelayAndWithdraw() public {
        vm.prank(relayer);
        hub.requestUnbond(Hub.Role.Relayer);
        assertFalse(hub.isActive(Hub.Role.Relayer, relayer));
        vm.prank(relayer);
        vm.expectRevert(Hub.UnbondLocked.selector);
        hub.withdrawUnbond(Hub.Role.Relayer, relayer);
        vm.warp(block.timestamp + 3 days);
        uint256 before = eph.balanceOf(relayer);
        vm.prank(relayer);
        hub.withdrawUnbond(Hub.Role.Relayer, relayer);
        assertEq(eph.balanceOf(relayer) - before, 2000 ether);
        _conserved();
    }

    function test_BondBelowMinIsNotActive() public {
        address small = address(0x5A);
        eph.mint(small, 10 ether);
        vm.startPrank(small);
        eph.approve(address(hub), 10 ether);
        hub.bond(Hub.Role.PirNode, 10 ether, small);
        vm.stopPrank();
        assertFalse(hub.isActive(Hub.Role.PirNode, small));
    }

    // ------------------------------------------------------------ fees

    function test_FeeEphSplitYieldAndRewardForEveryKind() public {
        Hub.PrivateTxKind[3] memory kinds =
            [Hub.PrivateTxKind.AgentPayment, Hub.PrivateTxKind.PirQueryBatch, Hub.PrivateTxKind.StealthSweep];
        address[3] memory ops = [relayer, pir, asp];
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(payer);
            uint256 charged = hub.settleFeeEph(kinds[i], ops[i], 100 ether);
            assertEq(charged, 100 ether);
            assertEq(hub.rewardsOf(ops[i]), 40 ether);
        }
        assertEq(hub.stakingRewardVault(), 150 ether);
        assertEq(hub.insuranceVault(), 30 ether);
        assertEq(hub.totalFeesSettled(), 300 ether);
        _conserved();
    }

    function test_FeeNativeViaSwapHook() public {
        vm.prank(payer);
        uint256 charged = hub.settleFeeNative{value: 1 ether}(Hub.PrivateTxKind.AgentPayment, relayer, 1);
        assertEq(charged, 2000 ether);
        assertEq(hub.rewardsOf(relayer), 800 ether);
        assertEq(hub.stakingRewardVault(), 1000 ether);
        assertEq(hub.insuranceVault(), 200 ether);
        assertEq(address(hub).balance, 0, "no ETH stuck in hub");
        _conserved();
    }

    function test_FeeERC20ViaSwapHook() public {
        vm.prank(payer);
        uint256 charged = hub.settleFeeERC20(Hub.PrivateTxKind.PirQueryBatch, pir, address(usdc), 400e6, 1);
        assertEq(charged, 400e6);
        assertEq(hub.rewardsOf(pir), 160e6);
        assertEq(hub.stakingRewardVault(), 200e6);
        assertEq(hub.insuranceVault(), 40e6);
        assertEq(usdc.balanceOf(address(hub)), 0, "no USDC stuck in hub");
        _conserved();
    }

    function test_SwapSlippageAndStarvedHookRevert() public {
        vm.prank(payer);
        vm.expectRevert(Hub.InsufficientOutput.selector);
        hub.settleFeeNative{value: 1 ether}(Hub.PrivateTxKind.AgentPayment, relayer, 2001 ether);
        swap.setStarve(true);
        vm.prank(payer);
        vm.expectRevert(Hub.InsufficientOutput.selector);
        hub.settleFeeNative{value: 1 ether}(Hub.PrivateTxKind.AgentPayment, relayer, 0);
    }

    function test_FeeRequiresActiveOperatorOfServingRole() public {
        vm.prank(payer);
        vm.expectRevert(Hub.NotActive.selector);
        hub.settleFeeEph(Hub.PrivateTxKind.PirQueryBatch, relayer, 1 ether);
        vm.prank(pir);
        hub.requestUnbond(Hub.Role.PirNode);
        vm.prank(payer);
        vm.expectRevert(Hub.NotActive.selector);
        hub.settleFeeEph(Hub.PrivateTxKind.PirQueryBatch, pir, 1 ether);
    }

    function test_ClaimRewards() public {
        vm.prank(payer);
        hub.settleFeeEph(Hub.PrivateTxKind.StealthSweep, asp, 10 ether);
        uint256 before = eph.balanceOf(asp);
        vm.prank(asp);
        hub.claimRewards(asp);
        assertEq(eph.balanceOf(asp) - before, 4 ether);
        vm.prank(asp);
        vm.expectRevert(Hub.NothingToClaim.selector);
        hub.claimRewards(asp);
        _conserved();
    }

    function test_StakingYieldGrowsAcrossFees() public {
        uint256 last = hub.stakingRewardVault();
        for (uint256 i = 1; i <= 5; i++) {
            vm.prank(payer);
            hub.settleFeeEph(Hub.PrivateTxKind.AgentPayment, relayer, i * 1 ether);
            assertGe(hub.stakingRewardVault(), last);
            last = hub.stakingRewardVault();
        }
        assertEq(last, 7.5 ether);
        _conserved();
    }

    function test_StakerReceivesFeeYield() public {
        address staker = address(0x57A);
        eph.mint(staker, 2_000 ether);
        vm.startPrank(staker);
        eph.approve(address(hub), type(uint256).max);
        hub.stake(2_000 ether);
        vm.stopPrank();
        vm.prank(payer);
        hub.settleFeeEph(Hub.PrivateTxKind.AgentPayment, relayer, 100 ether);
        // Weight: staker 2000 + three operators 2000 each = 8000. Staker share of fee = 50.
        assertEq(hub.pendingStakingRewards(staker), 12.5 ether);
        vm.prank(staker);
        uint256 claimed = hub.claimStakingRewards(staker);
        assertEq(claimed, 12.5 ether);
        _conserved();
    }

    function test_PriorityQuotaAndTierDiscount() public {
        address staker = address(0x57A);
        eph.mint(staker, 2_000 ether);
        vm.startPrank(staker);
        eph.approve(address(hub), type(uint256).max);
        hub.stake(1_000 ether);
        vm.stopPrank();
        assertEq(hub.stakedTier(staker), 2);
        assertEq(hub.priorityQuota(staker), 8);
        assertEq(hub.inclusionPriority(staker), 2);
        for (uint256 i = 0; i < 8; i++) {
            vm.prank(staker);
            assertEq(hub.settleFeeEph(Hub.PrivateTxKind.AgentPayment, relayer, 100 ether), 0);
        }
        assertEq(hub.priorityQuota(staker), 0);
        uint256 before = eph.balanceOf(staker);
        vm.prank(staker);
        uint256 charged = hub.settleFeeEph(Hub.PrivateTxKind.AgentPayment, relayer, 100 ether);
        assertEq(charged, 75 ether);
        assertEq(before - eph.balanceOf(staker), 75 ether);
        _conserved();
    }

    function test_InsurancePaysGriefedUser() public {
        vm.prank(payer);
        hub.settleFeeEph(Hub.PrivateTxKind.AgentPayment, relayer, 100 ether);
        assertEq(hub.insuranceVault(), 10 ether);
        address victim = address(0x71C);
        vm.prank(slasher);
        hub.payInsurance(victim, 4 ether);
        assertEq(eph.balanceOf(victim), 4 ether);
        assertEq(hub.insuranceVault(), 6 ether);
        vm.expectRevert(Hub.NotSlasher.selector);
        hub.payInsurance(victim, 1 ether);
        _conserved();
    }

    // ------------------------------------------------------------ slashing

    function test_LivenessSlash() public {
        vm.expectRevert(Hub.StillLive.selector);
        hub.slashLiveness(Hub.Role.PirNode, pir);
        vm.warp(block.timestamp + 1 days + 1);
        uint256 s = hub.slashLiveness(Hub.Role.PirNode, pir);
        assertEq(s, 200 ether, "10 percent of 2000");
        assertEq(hub.bondOf(Hub.Role.PirNode, pir), 1800 ether);
        assertEq(hub.pendingWithdrawal(address(this)), 100 ether);
        assertEq(hub.insuranceVault(), 100 ether);
        vm.expectRevert(Hub.StillLive.selector);
        hub.slashLiveness(Hub.Role.PirNode, pir);
        _conserved();
    }

    function test_HeartbeatKeepsOperatorLive() public {
        vm.warp(block.timestamp + 1 days);
        vm.prank(pir);
        hub.heartbeat(Hub.Role.PirNode);
        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(Hub.StillLive.selector);
        hub.slashLiveness(Hub.Role.PirNode, pir);
    }

    function _sig(uint256 pk, bytes32 d) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, d);
        return abi.encodePacked(r, s, v);
    }

    function test_EquivocationSlashAndReplayRejected() public {
        bytes32 a = keccak256("root-a");
        bytes32 b = keccak256("root-b");
        bytes memory sa = _sig(aspSignerPk, hub.evidenceDigest(Hub.Role.AspProver, asp, 7, a));
        bytes memory sb = _sig(aspSignerPk, hub.evidenceDigest(Hub.Role.AspProver, asp, 7, b));
        address reporter = address(0xBEEF);
        uint256 s = hub.slashEquivocation(Hub.Role.AspProver, asp, 7, a, sa, b, sb, reporter);
        assertEq(s, 1000 ether);
        assertEq(hub.bondOf(Hub.Role.AspProver, asp), 1000 ether);
        assertEq(hub.pendingWithdrawal(reporter), 500 ether);
        vm.expectRevert(Hub.AlreadySlashed.selector);
        hub.slashEquivocation(Hub.Role.AspProver, asp, 7, a, sa, b, sb, reporter);
        _conserved();
    }

    function test_EquivocationRejectsBadEvidence() public {
        bytes32 a = keccak256("root-a");
        bytes memory sa = _sig(aspSignerPk, hub.evidenceDigest(Hub.Role.AspProver, asp, 7, a));
        vm.expectRevert(Hub.BadEvidence.selector);
        hub.slashEquivocation(Hub.Role.AspProver, asp, 7, a, sa, a, sa, address(0));
        bytes32 b = keccak256("root-b");
        bytes memory wrong = _sig(0xBAD, hub.evidenceDigest(Hub.Role.AspProver, asp, 7, b));
        vm.expectRevert(Hub.BadEvidence.selector);
        hub.slashEquivocation(Hub.Role.AspProver, asp, 7, a, sa, b, wrong, address(0));
    }

    function test_SlashDuringUnbondHitsExitingBalance() public {
        vm.prank(asp);
        hub.requestUnbond(Hub.Role.AspProver);
        bytes32 a = keccak256("x");
        bytes32 b = keccak256("y");
        bytes memory sa = _sig(aspSignerPk, hub.evidenceDigest(Hub.Role.AspProver, asp, 1, a));
        bytes memory sb = _sig(aspSignerPk, hub.evidenceDigest(Hub.Role.AspProver, asp, 1, b));
        hub.slashEquivocation(Hub.Role.AspProver, asp, 1, a, sa, b, sb, address(0xBEEF));
        (uint256 amt,) = hub.unbondOf(Hub.Role.AspProver, asp);
        assertEq(amt, 1000 ether);
        _conserved();
    }

    function test_AuthoritySlashBounds() public {
        vm.expectRevert(Hub.NotSlasher.selector);
        hub.slashByAuthority(Hub.Role.Relayer, relayer, 100, address(0));
        vm.prank(slasher);
        vm.expectRevert(Hub.BadParameter.selector);
        hub.slashByAuthority(Hub.Role.Relayer, relayer, 5001, address(0));
        vm.prank(slasher);
        uint256 s = hub.slashByAuthority(Hub.Role.Relayer, relayer, 2500, address(0));
        assertEq(s, 500 ether);
        _conserved();
    }

    function test_DirectEthRejected() public {
        vm.prank(payer);
        (bool ok,) = address(hub).call{value: 1 ether}("");
        assertFalse(ok);
    }

    // ------------------------------------------------------------ fuzz

    function testFuzz_FeeSplitConservation(uint96 fee, uint8 kindRaw) public {
        fee = uint96(bound(fee, 1, 1000 ether));
        Hub.PrivateTxKind kind = Hub.PrivateTxKind(kindRaw % 3);
        address op = kind == Hub.PrivateTxKind.PirQueryBatch ? pir : (kind == Hub.PrivateTxKind.StealthSweep ? asp : relayer);
        uint256 vaultBefore = hub.stakingRewardVault();
        vm.prank(payer);
        uint256 charged = hub.settleFeeEph(kind, op, fee);
        assertEq(charged, uint256(fee));
        uint256 operatorShare = (uint256(fee) * 4_000) / 10_000;
        uint256 insuranceShare = (uint256(fee) * 1_000) / 10_000;
        uint256 stakerShare = uint256(fee) - operatorShare - insuranceShare;
        assertEq(hub.rewardsOf(op), operatorShare);
        assertEq(hub.stakingRewardVault() - vaultBefore, stakerShare);
        assertEq(hub.insuranceVault(), insuranceShare);
        _conserved();
    }

    function testFuzz_SlashNeverExceedsBond(uint16 bps, uint96 extra) public {
        bps = uint16(bound(bps, 0, 5000));
        extra = uint96(bound(extra, 0, 5000 ether));
        if (extra != 0) {
            vm.prank(relayer);
            hub.bond(Hub.Role.Relayer, extra, address(0));
        }
        uint256 before = hub.bondOf(Hub.Role.Relayer, relayer);
        vm.prank(slasher);
        uint256 s = hub.slashByAuthority(Hub.Role.Relayer, relayer, bps, address(0xBEEF));
        assertLe(s, before);
        assertEq(hub.bondOf(Hub.Role.Relayer, relayer), before - s);
        _conserved();
    }

    function testFuzz_NativeFeeSwap(uint96 ethIn) public {
        ethIn = uint96(bound(ethIn, 1, 50 ether));
        vm.prank(payer);
        uint256 charged = hub.settleFeeNative{value: ethIn}(Hub.PrivateTxKind.StealthSweep, asp, 0);
        uint256 got = uint256(ethIn) * 2000;
        assertEq(charged, got);
        assertEq(hub.rewardsOf(asp), (got * 4_000) / 10_000);
        _conserved();
    }

    // ------------------------------------------------------------ gas

    function test_Gas_SettleFeeEph() public {
        vm.prank(payer);
        uint256 g = gasleft();
        hub.settleFeeEph(Hub.PrivateTxKind.AgentPayment, relayer, 100 ether);
        emit log_named_uint("gas settleFeeEph", g - gasleft());
    }

    function test_Gas_SettleFeeNative() public {
        vm.prank(payer);
        uint256 g = gasleft();
        hub.settleFeeNative{value: 1 ether}(Hub.PrivateTxKind.AgentPayment, relayer, 0);
        emit log_named_uint("gas settleFeeNative (mock hook)", g - gasleft());
    }

    function test_Gas_Bond() public {
        vm.prank(relayer);
        uint256 g = gasleft();
        hub.bond(Hub.Role.Relayer, 1 ether, address(0));
        emit log_named_uint("gas bond", g - gasleft());
    }

    function test_Gas_SlashEquivocation() public {
        bytes32 a = keccak256("root-a");
        bytes32 b = keccak256("root-b");
        bytes memory sa = _sig(aspSignerPk, hub.evidenceDigest(Hub.Role.AspProver, asp, 7, a));
        bytes memory sb = _sig(aspSignerPk, hub.evidenceDigest(Hub.Role.AspProver, asp, 7, b));
        uint256 g = gasleft();
        hub.slashEquivocation(Hub.Role.AspProver, asp, 7, a, sa, b, sb, address(0xBEEF));
        emit log_named_uint("gas slashEquivocation", g - gasleft());
    }
}
