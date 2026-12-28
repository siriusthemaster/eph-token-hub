// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {EphKeystoreSyncRelayerBond as Bond} from "../src/EphKeystoreSyncRelayerBond.sol";
import {IERC20} from "../src/EphKeystoreSyncRelayerBond.sol";
import {MockEph} from "./Bond.t.sol";

/// @dev Fee routing: staking rewards vault, holder rebate and priority quota, slashing insurance vault.
contract FeeRoutingTest is Test {
    MockEph eph;
    Bond b;
    address constant SOURCE = address(0x50C);
    address relayer = address(0xBEEF); // bonds 1,000: tier 0
    address bigRelayer = address(0xB16); // bonds 10,000: tier 2
    address staker = address(0x57A);
    address account = address(0xA11CE);
    bytes32[4] leaves;
    bytes32 root;
    address[] mirrored;

    function setUp() public {
        vm.warp(1_800_000_000);
        eph = new MockEph();
        b = new Bond(IERC20(address(eph)), SOURCE, 1);
        _fund(relayer, 1_000 ether, true);
        _fund(bigRelayer, 10_000 ether, true);
        _fund(staker, 5_000 ether, false);
        _publishTree();
    }

    function _fund(address who, uint256 amount, bool asBond) internal {
        eph.mint(who, amount + 1_000 ether);
        vm.startPrank(who);
        eph.approve(address(b), type(uint256).max);
        if (asBond) b.bond(amount);
        else b.stake(amount);
        vm.stopPrank();
    }

    /// @dev Publishes a tree whose leaves are epochs 0 and 1 of every account used in tests.
    function _publishTree() internal {
        leaves[0] = _leaf(account, 0);
        leaves[1] = _leaf(account, 1);
        leaves[2] = keccak256("filler 2");
        leaves[3] = keccak256("filler 3");
        root = _pair(_pair(leaves[0], leaves[1]), _pair(leaves[2], leaves[3]));
        vm.prank(SOURCE);
        b.publishCheckpoint(100, root);
    }

    function _leaf(address acct, uint64 epoch) internal view returns (bytes32) {
        return b.epochLeaf(acct, epoch, 3, keccak256(abi.encode("meta", epoch)), keccak256(abi.encode("v", epoch)), keccak256(abi.encode("s", epoch)), keccak256("key"), 0);
    }

    function _pair(bytes32 x, bytes32 y) internal pure returns (bytes32) {
        return x <= y ? keccak256(abi.encodePacked(x, y)) : keccak256(abi.encodePacked(y, x));
    }

    function _req(address acct, uint64 epoch) internal pure returns (Bond.RelayRequest memory) {
        return Bond.RelayRequest({
            account: acct,
            epoch: epoch,
            schemeId: 3,
            metaCommitment: keccak256(abi.encode("meta", epoch)),
            viewingRoot: keccak256(abi.encode("v", epoch)),
            spendingRoot: keccak256(abi.encode("s", epoch)),
            keyHash: keccak256("key"),
            keystoreNonce: 0,
            l1Block: 100,
            maxFee: type(uint256).max,
            priorityFee: 0
        });
    }

    function _proof(uint64 epoch) internal view returns (bytes32[] memory p) {
        p = new bytes32[](2);
        p[0] = epoch == 0 ? leaves[1] : leaves[0];
        p[1] = _pair(leaves[2], leaves[3]);
    }

    function _relay(address who, uint64 epoch) internal {
        vm.prank(who);
        b.relayEpoch(_req(account, epoch), _proof(epoch));
    }

    function test_tiersAndRebates() public view {
        assertEq(b.holderTier(relayer), 0);
        assertEq(b.holderTier(bigRelayer), 2);
        assertEq(b.holderTier(staker), 1, "stake alone qualifies for a tier");
        assertEq(b.rebateBps(0), 0);
        assertEq(b.rebateBps(1), 1_000);
        assertEq(b.rebateBps(2), 2_500);
        assertEq(b.rebateBps(3), 5_000);
        assertEq(b.priorityQuota(2), 5);
    }

    function test_baseFeeGoesToStakersAndBondedOperatorsProRata() public {
        uint256 base = b.baseFee();
        _relay(relayer, 0);
        assertEq(b.rewardsVaultBalance(), base);
        // weights: relayer 1,000 + bigRelayer 10,000 + staker 5,000 = 16,000
        assertApproxEqAbs(b.pendingRewards(relayer), base * 1_000 / 16_000, 2);
        assertApproxEqAbs(b.pendingRewards(bigRelayer), base * 10_000 / 16_000, 2);
        assertApproxEqAbs(b.pendingRewards(staker), base * 5_000 / 16_000, 2);

        uint256 before = eph.balanceOf(staker);
        vm.prank(staker);
        uint256 claimed = b.claimRewards();
        assertEq(eph.balanceOf(staker) - before, claimed);
        assertEq(b.pendingRewards(staker), 0);
        assertEq(eph.balanceOf(address(b)), b.accountedBalance());
    }

    function test_priorityQuotaSkipsBaseFeeThenRebateApplies() public {
        // tier 2 quota is 5 syncs per period. Use distinct accounts so each relay is epoch 0.
        uint256 base = b.baseFee();
        for (uint160 i = 0; i < 5; i++) {
            address acct = address(0x1000 + i);
            bytes32 leaf = _leaf(acct, 0);
            bytes32[] memory p = new bytes32[](1);
            p[0] = keccak256("sibling");
            bytes32 r = _pair(leaf, p[0]);
            vm.prank(SOURCE);
            b.publishCheckpoint(200 + uint64(i), r);
            Bond.RelayRequest memory q = _req(acct, 0);
            q.l1Block = 200 + uint64(i);
            uint256 vaultBefore = b.rewardsVaultBalance();
            vm.prank(bigRelayer);
            b.relayEpoch(q, p);
            assertEq(b.rewardsVaultBalance(), vaultBefore, "quota sync pays no base fee");
            assertEq(b.mirroredEpoch(acct, 0).relayer, bigRelayer);
        }
        assertEq(b.quotaRemaining(bigRelayer), 0);

        // Next sync: tier 2 rebate of 25 percent.
        uint256 vaultBefore2 = b.rewardsVaultBalance();
        uint256 balBefore = eph.balanceOf(bigRelayer);
        _relay(bigRelayer, 0);
        uint256 rebate = base * 2_500 / 10_000;
        assertEq(balBefore - eph.balanceOf(bigRelayer), base - rebate);
        assertApproxEqAbs(b.rewardsVaultBalance() - vaultBefore2, base - rebate, 1);
        assertEq(b.totalRebated(), 5 * base + rebate);

        // Quota resets after a period.
        vm.warp(block.timestamp + 1 hours);
        assertEq(b.quotaRemaining(bigRelayer), 5);
    }

    function test_tierZeroPaysFullBaseFee() public {
        uint256 base = b.baseFee();
        uint256 before = eph.balanceOf(relayer);
        _relay(relayer, 0);
        assertEq(before - eph.balanceOf(relayer), base);
        assertEq(b.quotaRemaining(relayer), 0);
    }

    function test_unstakedTokensStopEarning() public {
        _relay(relayer, 0);
        vm.prank(staker);
        b.requestUnstake(5_000 ether);
        uint256 pending = b.pendingRewards(staker);
        _relay(relayer, 1);
        assertEq(b.pendingRewards(staker), pending, "pending unstake earns nothing");
        vm.prank(staker);
        vm.expectRevert(Bond.WithdrawalLocked.selector);
        b.withdrawStake();
        vm.warp(block.timestamp + 7 days);
        vm.prank(staker);
        b.withdrawStake();
        assertEq(eph.balanceOf(address(b)), b.accountedBalance());
    }

    function test_claimWithoutRewardsReverts() public {
        vm.prank(staker);
        vm.expectRevert(Bond.ZeroAmount.selector);
        b.claimRewards();
    }

    function test_gasRouting() public {
        uint256 g = gasleft();
        vm.prank(staker);
        b.stake(1 ether);
        emit log_named_uint("gas stake", g - gasleft());
        g = gasleft();
        _relay(bigRelayer, 0);
        emit log_named_uint("gas relayEpoch with tier quota", g - gasleft());
        g = gasleft();
        _relay(relayer, 1);
        emit log_named_uint("gas relayEpoch tier 0 to rewards vault", g - gasleft());
        g = gasleft();
        vm.prank(staker);
        b.claimRewards();
        emit log_named_uint("gas claimRewards", g - gasleft());
    }
}
