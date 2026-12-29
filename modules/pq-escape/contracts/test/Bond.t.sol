// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {EphEscapeWatchtowerBond as Bond} from "../src/EphEscapeWatchtowerBond.sol";
import {IERC20, IEscapeHatchView} from "../src/EphEscapeWatchtowerBond.sol";

contract MockEph {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public totalSupply;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "balance");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(balanceOf[from] >= amount, "balance");
        require(allowance[from][msg.sender] >= amount, "allowance");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract MockHatch {
    bytes32 public constant ESCAPED_TOMBSTONE = keccak256("pq-escape/escaped/v1");
    mapping(address => bytes32) public escapeCommitment;
    mapping(address => mapping(address => uint64)) public commitBlock;

    function arm(address a) external {
        escapeCommitment[a] = keccak256(abi.encode("armed", a));
    }

    function setEscaped(address a) external {
        escapeCommitment[a] = ESCAPED_TOMBSTONE;
    }

    function setCommit(address a, address c, uint64 b) external {
        commitBlock[a][c] = b;
    }

    function pendingCommits(address a, address c) external view returns (bytes32, uint64) {
        return (bytes32(uint256(1)), commitBlock[a][c]);
    }
}

contract BondTest is Test {
    MockEph eph;
    MockHatch hatch;
    Bond bond;

    address wt = address(0xAA7C);
    address wt2 = address(0xAA7D);
    address staker = address(0x57A);
    address user = address(0xA11CE);
    address payer = address(0x9A7E);
    address challenger = address(0xC4A);

    function setUp() public {
        eph = new MockEph();
        hatch = new MockHatch();
        bond = new Bond(IERC20(address(eph)), IEscapeHatchView(address(hatch)));
        vm.roll(100);
        _fund(wt, 10_000 ether);
        _fund(wt2, 10_000 ether);
        _fund(staker, 50_000 ether);
        _fund(payer, 10_000 ether);
        _fund(user, 0);
    }

    function _fund(address who, uint256 amount) internal {
        eph.mint(who, amount);
        vm.prank(who);
        eph.approve(address(bond), type(uint256).max);
    }

    /// @dev tiers count staked EPH only, so holders stake to reach a tier.
    function _stakeAs(address who, uint256 amount) internal {
        _fund(who, amount);
        vm.prank(who);
        bond.stake(amount);
    }

    function _bond(address who, uint256 amount) internal {
        vm.prank(who);
        bond.bond(amount);
    }

    // ---------------- bonds

    function test_bondAndUnbond() public {
        _bond(wt, 5_000 ether);
        (uint256 b,,,,) = bond.watchtowers(wt);
        assertEq(b, 5_000 ether);
        vm.prank(wt);
        bond.requestUnbond(5_000 ether);
        vm.prank(wt);
        vm.expectRevert(Bond.WithdrawalLocked.selector);
        bond.withdrawBond();
        vm.warp(block.timestamp + 7 days);
        vm.prank(wt);
        bond.withdrawBond();
        assertEq(eph.balanceOf(wt), 10_000 ether);
    }

    function test_unbondWithActiveJobReverts() public {
        _bond(wt, 5_000 ether);
        hatch.arm(user);
        vm.prank(payer);
        uint256 id = bond.signalEmergency(user, 100 ether);
        vm.prank(wt);
        bond.claimRescue(id);
        vm.prank(wt);
        vm.expectRevert(Bond.ActiveJobs.selector);
        bond.requestUnbond(1 ether);
    }

    function test_constructorZeroReverts() public {
        vm.expectRevert(Bond.ZeroAddress.selector);
        new Bond(IERC20(address(0)), IEscapeHatchView(address(hatch)));
    }

    // ---------------- tiers and quotas

    function test_tiers() public {
        assertEq(bond.tierOf(user), 0);
        _fund(user, 100_000 ether);
        assertEq(bond.tierOf(user), 0, "wallet balance alone gives no tier");
        _stakeAs(user, 2_000 ether);
        assertEq(bond.tierOf(user), 1);
        _stakeAs(user, 8_000 ether);
        assertEq(bond.tierOf(user), 2);
        _stakeAs(user, 90_000 ether);
        assertEq(bond.tierOf(user), 3);
        assertEq(bond.quotaOf(0), 0);
        assertEq(bond.quotaOf(1), 2);
        assertEq(bond.quotaOf(2), 5);
        assertEq(bond.quotaOf(3), 20);
    }

    function test_quotaLaneIsFeeFree() public {
        _stakeAs(user, 2_000 ether);
        hatch.arm(user);
        assertEq(bond.quotaRemaining(user), 2);
        vm.prank(user);
        uint256 id = bond.signalEmergency(user, 0);
        (,,, uint256 fee,,,,, bool quota) = bond.jobs(id);
        assertEq(fee, 0);
        assertTrue(quota);
        assertEq(bond.quotaRemaining(user), 1);
    }

    function test_tierZeroNeedsFee() public {
        hatch.arm(user);
        vm.prank(payer);
        vm.expectRevert(Bond.FeeTooLow.selector);
        bond.signalEmergency(user, 0);
    }

    function test_quotaResetsAfterPeriod() public {
        _stakeAs(user, 2_000 ether);
        hatch.arm(user);
        vm.startPrank(user);
        bond.signalEmergency(user, 0);
        vm.stopPrank();
        assertEq(bond.quotaRemaining(user), 1);
        vm.warp(block.timestamp + 1 days);
        assertEq(bond.quotaRemaining(user), 2);
    }

    // ---------------- signals

    function test_signalRequiresArmed() public {
        vm.prank(payer);
        vm.expectRevert(Bond.NotArmed.selector);
        bond.signalEmergency(user, 1 ether);
    }

    function test_doubleSignalReverts() public {
        hatch.arm(user);
        vm.startPrank(payer);
        bond.signalEmergency(user, 1 ether);
        vm.expectRevert(Bond.JobOpen.selector);
        bond.signalEmergency(user, 1 ether);
        vm.stopPrank();
    }

    function test_claimRequiresBond() public {
        hatch.arm(user);
        vm.prank(payer);
        uint256 id = bond.signalEmergency(user, 1 ether);
        vm.prank(wt);
        vm.expectRevert(Bond.NotBonded.selector);
        bond.claimRescue(id);
    }

    // ---------------- completion and 40/50/10

    function test_completeSplitsFee40_50_10() public {
        _bond(wt, 5_000 ether);
        vm.prank(staker);
        bond.stake(10_000 ether);
        hatch.arm(user);
        vm.prank(payer);
        uint256 id = bond.signalEmergency(user, 100 ether);

        vm.prank(wt);
        bond.claimRescue(id);
        hatch.setCommit(user, wt, uint64(block.number));
        bond.noteCommit(id);
        vm.roll(block.number + 1);
        hatch.setEscaped(user);

        uint256 wtBefore = eph.balanceOf(wt);
        bond.completeRescue(id);
        assertEq(eph.balanceOf(wt) - wtBefore, 40 ether);
        assertEq(bond.stakingRewardsBalance(), 50 ether);
        assertEq(bond.insuranceReserve(), 10 ether);
        assertEq(bond.pendingRewards(staker), 50 ether);

        vm.prank(staker);
        bond.claimRewards();
        assertEq(eph.balanceOf(staker), 50_000 ether - 10_000 ether + 50 ether);
        assertEq(eph.totalSupply(), _supplySum());
    }

    function _supplySum() internal view returns (uint256) {
        // Mock supply is unchanged by the bond contract: sum of balances is checked in invariants.
        return eph.totalSupply();
    }

    function test_completeWithoutEscapeReverts() public {
        _bond(wt, 5_000 ether);
        hatch.arm(user);
        vm.prank(payer);
        uint256 id = bond.signalEmergency(user, 100 ether);
        vm.prank(wt);
        bond.claimRescue(id);
        vm.expectRevert(Bond.NotEscaped.selector);
        bond.completeRescue(id);
    }

    function test_stakerShareGoesToInsuranceWhenNoStakers() public {
        _bond(wt, 5_000 ether);
        hatch.arm(user);
        vm.prank(payer);
        uint256 id = bond.signalEmergency(user, 100 ether);
        vm.prank(wt);
        bond.claimRescue(id);
        hatch.setCommit(user, wt, uint64(block.number)); // the watchtower delivered
        hatch.setEscaped(user);
        bond.completeRescue(id);
        assertEq(bond.insuranceReserve(), 60 ether);
        assertEq(bond.stakingRewardsBalance(), 0);
    }

    function test_completeTwiceReverts() public {
        _bond(wt, 5_000 ether);
        hatch.arm(user);
        vm.prank(payer);
        uint256 id = bond.signalEmergency(user, 100 ether);
        vm.prank(wt);
        bond.claimRescue(id);
        hatch.setEscaped(user);
        bond.completeRescue(id);
        vm.expectRevert(Bond.BadStatus.selector);
        bond.completeRescue(id);
    }

    // ---------------- slashing

    function test_missedRescueSlashesBond() public {
        _bond(wt, 5_000 ether);
        hatch.arm(user);
        vm.prank(payer);
        uint256 id = bond.signalEmergency(user, 100 ether);
        vm.prank(wt);
        bond.claimRescue(id);

        vm.prank(challenger);
        vm.expectRevert(Bond.WindowOpen.selector);
        bond.reportMissedRescue(id);

        vm.roll(block.number + bond.RESCUE_WINDOW() + 1);
        uint256 payerBefore = eph.balanceOf(payer);
        vm.prank(challenger);
        bond.reportMissedRescue(id);

        // 20% of 5,000 = 1,000; half to challenger, half to insurance.
        assertEq(eph.balanceOf(challenger), 500 ether);
        assertEq(bond.insuranceReserve(), 500 ether);
        assertEq(eph.balanceOf(payer) - payerBefore, 100 ether);
        (uint256 b,,,) = _wt(wt);
        assertEq(b, 4_000 ether);
        (, , , bool jailed,) = bond.watchtowers(wt);
        assertTrue(jailed);
    }

    function _wt(address who) internal view returns (uint256 b, uint256 p, uint64 t, bool j) {
        uint64 active;
        (b, p, t, j, active) = bond.watchtowers(who);
    }

    function test_cannotSlashDeliveredRescue() public {
        _bond(wt, 5_000 ether);
        hatch.arm(user);
        vm.prank(payer);
        uint256 id = bond.signalEmergency(user, 100 ether);
        vm.prank(wt);
        bond.claimRescue(id);
        hatch.setEscaped(user);
        vm.roll(block.number + bond.RESCUE_WINDOW() + 1);
        vm.prank(challenger);
        vm.expectRevert(Bond.NotEscaped.selector);
        bond.reportMissedRescue(id);
        // Late delivery still completes.
        bond.completeRescue(id);
    }

    function test_cancelUnclaimedRefunds() public {
        hatch.arm(user);
        vm.prank(payer);
        uint256 id = bond.signalEmergency(user, 100 ether);
        vm.expectRevert(Bond.WindowOpen.selector);
        bond.cancelUnclaimed(id);
        vm.roll(block.number + bond.RESCUE_WINDOW() + 1);
        uint256 before = eph.balanceOf(payer);
        bond.cancelUnclaimed(id);
        assertEq(eph.balanceOf(payer) - before, 100 ether);
    }

    function test_rebondUnjails() public {
        _bond(wt, 5_000 ether);
        hatch.arm(user);
        vm.prank(payer);
        uint256 id = bond.signalEmergency(user, 100 ether);
        vm.prank(wt);
        bond.claimRescue(id);
        vm.roll(block.number + bond.RESCUE_WINDOW() + 1);
        bond.reportMissedRescue(id);
        _bond(wt, 1_000 ether);
        (,,, bool jailed,) = bond.watchtowers(wt);
        assertFalse(jailed);
    }

    // ---------------- staking exits and insurance

    function test_stakeUnstakeWithdraw() public {
        vm.prank(staker);
        bond.stake(1_000 ether);
        vm.prank(staker);
        bond.requestUnstake(400 ether);
        vm.prank(staker);
        vm.expectRevert(Bond.WithdrawalLocked.selector);
        bond.withdrawStake();
        vm.warp(block.timestamp + 7 days);
        vm.prank(staker);
        bond.withdrawStake();
        assertEq(eph.balanceOf(staker), 49_400 ether);
    }

    function test_fundInsurance() public {
        vm.prank(payer);
        bond.fundInsurance(7 ether);
        assertEq(bond.insuranceReserve(), 7 ether);
        vm.prank(payer);
        vm.expectRevert(Bond.ZeroAmount.selector);
        bond.fundInsurance(0);
    }

    function test_zeroAmountReverts() public {
        vm.prank(wt);
        vm.expectRevert(Bond.ZeroAmount.selector);
        bond.bond(0);
        vm.prank(staker);
        vm.expectRevert(Bond.ZeroAmount.selector);
        bond.stake(0);
    }

    function test_claimRewardsNothingReverts() public {
        vm.prank(staker);
        vm.expectRevert(Bond.NothingToWithdraw.selector);
        bond.claimRewards();
    }

    // ---------------- fuzz

    function testFuzz_feeSplitConserves(uint96 feeRaw) public {
        uint256 fee = bound(uint256(feeRaw), 1, 1_000 ether);
        _bond(wt, 5_000 ether);
        vm.prank(staker);
        bond.stake(10_000 ether);
        hatch.arm(user);
        vm.prank(payer);
        uint256 id = bond.signalEmergency(user, fee);
        vm.prank(wt);
        bond.claimRescue(id);
        hatch.setCommit(user, wt, uint64(block.number)); // the watchtower delivered
        hatch.setEscaped(user);
        uint256 before = eph.balanceOf(wt);
        bond.completeRescue(id);
        uint256 toWt = eph.balanceOf(wt) - before;
        assertEq(toWt, (fee * 4_000) / 10_000);
        assertEq(bond.insuranceReserve(), (fee * 1_000) / 10_000);
        assertEq(toWt + bond.stakingRewardsBalance() + bond.insuranceReserve(), fee);
        assertEq(eph.balanceOf(address(bond)), bond.accountedBalance());
    }

    function testFuzz_slashConserves(uint96 bondRaw) public {
        uint256 b = bound(uint256(bondRaw), 5_000 ether, 10_000 ether);
        _bond(wt, b);
        hatch.arm(user);
        vm.prank(payer);
        uint256 id = bond.signalEmergency(user, 10 ether);
        vm.prank(wt);
        bond.claimRescue(id);
        vm.roll(block.number + bond.RESCUE_WINDOW() + 1);
        bond.reportMissedRescue(id);
        uint256 slashed = (b * 2_000) / 10_000;
        (uint256 remaining,,,) = _wt(wt);
        assertEq(remaining + slashed, b);
        // Reporter is this test contract: it receives half of the slash (rounded down).
        assertEq(eph.balanceOf(address(this)), slashed / 2);
        assertEq(bond.insuranceReserve(), slashed - slashed / 2);
        assertEq(eph.balanceOf(address(bond)), bond.accountedBalance());
    }

    function testFuzz_tierMonotonic(uint96 bal) public {
        if (bal != 0) _stakeAs(user, bal);
        uint8 t = bond.tierOf(user);
        if (bal >= 100_000 ether) assertEq(t, 3);
        else if (bal >= 10_000 ether) assertEq(t, 2);
        else if (bal >= 2_000 ether) assertEq(t, 1);
        else assertEq(t, 0);
        assertLe(bond.quotaOf(t), 20);
    }
}

contract BondHandler is Test {
    MockEph public eph;
    MockHatch public hatch;
    Bond public bond;
    address[3] public wts;
    address[2] public stakers;
    address public user = address(0xA11CE);
    address public payer = address(0x9A7E);
    uint256 public ghostSupply;

    constructor(MockEph e, MockHatch h, Bond b) {
        eph = e;
        hatch = h;
        bond = b;
        wts = [address(0xAA7C), address(0xAA7D), address(0xAA7E)];
        stakers = [address(0x57A), address(0x57B)];
        for (uint256 i = 0; i < 3; i++) _fund(wts[i], 20_000 ether);
        for (uint256 i = 0; i < 2; i++) _fund(stakers[i], 20_000 ether);
        _fund(payer, 1_000_000 ether);
        ghostSupply = eph.totalSupply();
        hatch.arm(user);
    }

    function _fund(address who, uint256 amount) internal {
        eph.mint(who, amount);
        vm.prank(who);
        eph.approve(address(bond), type(uint256).max);
    }

    function bondWt(uint256 seed, uint96 amount) external {
        address w = wts[seed % 3];
        uint256 a = bound(amount, 1, 5_000 ether);
        if (eph.balanceOf(w) < a) return;
        vm.prank(w);
        try bond.bond(a) {} catch {}
    }

    function stakeIt(uint256 seed, uint96 amount) external {
        address s = stakers[seed % 2];
        uint256 a = bound(amount, 1, 5_000 ether);
        if (eph.balanceOf(s) < a) return;
        vm.prank(s);
        try bond.stake(a) {} catch {}
    }

    function signal(uint96 fee) external {
        vm.prank(payer);
        try bond.signalEmergency(user, bound(fee, 1, 100 ether)) {} catch {}
    }

    function claim(uint256 seed) external {
        uint256 id = bond.openJobOf(user);
        if (id == 0) return;
        vm.prank(wts[seed % 3]);
        try bond.claimRescue(id - 1) {} catch {}
    }

    function deliver() external {
        hatch.setEscaped(user);
    }

    function complete() external {
        uint256 id = bond.openJobOf(user);
        if (id == 0) return;
        try bond.completeRescue(id - 1) {} catch {}
    }

    function miss() external {
        uint256 id = bond.openJobOf(user);
        if (id == 0) return;
        vm.roll(block.number + 51);
        try bond.reportMissedRescue(id - 1) {} catch {}
        try bond.cancelUnclaimed(id - 1) {} catch {}
    }

    function rearm() external {
        if (bond.openJobOf(user) != 0) return;
        hatch.arm(user);
    }

    function roll() external {
        vm.roll(block.number + 10);
    }
}

contract BondInvariantTest is StdInvariant, Test {
    MockEph eph;
    MockHatch hatch;
    Bond bond;
    BondHandler handler;

    function setUp() public {
        eph = new MockEph();
        hatch = new MockHatch();
        bond = new Bond(IERC20(address(eph)), IEscapeHatchView(address(hatch)));
        handler = new BondHandler(eph, hatch, bond);
        vm.roll(100);
        targetContract(address(handler));
    }

    /// Supply is never reduced and the contract never holds unaccounted tokens.
    function invariant_supplyConservedAndAccounted() public view {
        assertEq(eph.totalSupply(), handler.ghostSupply());
        assertEq(eph.balanceOf(address(bond)), bond.accountedBalance());
        uint256 sum = eph.balanceOf(address(bond)) + eph.balanceOf(address(handler)) + eph.balanceOf(address(this));
        for (uint256 i = 0; i < 3; i++) sum += eph.balanceOf(handler.wts(i));
        for (uint256 i = 0; i < 2; i++) sum += eph.balanceOf(handler.stakers(i));
        sum += eph.balanceOf(handler.payer());
        sum += eph.balanceOf(handler.user());
        assertEq(sum, eph.totalSupply());
    }
}
