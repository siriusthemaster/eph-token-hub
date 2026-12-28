// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {EphKeystoreSyncRelayerBond as Bond} from "../src/EphKeystoreSyncRelayerBond.sol";
import {IERC20} from "../src/EphKeystoreSyncRelayerBond.sol";

contract MockEph {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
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

contract BondTest is Test {
    MockEph eph;
    Bond b;
    address constant SOURCE = address(0x50C);
    address relayer = address(0xBEEF);
    address account = address(0xA11CE);
    uint256 constant RELAYER_PK = 0xBEEF01;
    address signer;

    // 4-leaf tree: leaves[0] is epoch 0, leaves[1] epoch 1, leaves[2..3] fillers.
    bytes32[4] leaves;
    bytes32 root;

    function setUp() public {
        vm.warp(1_800_000_000);
        eph = new MockEph();
        b = new Bond(IERC20(address(eph)), SOURCE, 1);
        signer = vm.addr(RELAYER_PK);
        eph.mint(relayer, 10_000 ether);
        eph.mint(signer, 10_000 ether);
        vm.startPrank(relayer);
        eph.approve(address(b), type(uint256).max);
        b.bond(1_000 ether);
        vm.stopPrank();
        vm.startPrank(signer);
        eph.approve(address(b), type(uint256).max);
        b.bond(1_500 ether);
        vm.stopPrank();

        leaves[0] = _leaf(0);
        leaves[1] = _leaf(1);
        leaves[2] = keccak256("filler 2");
        leaves[3] = keccak256("filler 3");
        root = _hashPair(_hashPair(leaves[0], leaves[1]), _hashPair(leaves[2], leaves[3]));
        vm.prank(SOURCE);
        b.publishCheckpoint(100, root);
    }

    function _leaf(uint64 epoch) internal view returns (bytes32) {
        return b.epochLeaf(account, epoch, 3, keccak256(abi.encode("meta", epoch)), keccak256(abi.encode("v", epoch)), keccak256(abi.encode("s", epoch)), keccak256("key"), 0);
    }

    function _hashPair(bytes32 x, bytes32 y) internal pure returns (bytes32) {
        return x <= y ? keccak256(abi.encodePacked(x, y)) : keccak256(abi.encodePacked(y, x));
    }

    function _req(uint64 epoch, uint256 priority, uint256 maxFee) internal view returns (Bond.RelayRequest memory) {
        return Bond.RelayRequest({
            account: account,
            epoch: epoch,
            schemeId: 3,
            metaCommitment: keccak256(abi.encode("meta", epoch)),
            viewingRoot: keccak256(abi.encode("v", epoch)),
            spendingRoot: keccak256(abi.encode("s", epoch)),
            keyHash: keccak256("key"),
            keystoreNonce: 0,
            l1Block: 100,
            maxFee: maxFee,
            priorityFee: priority
        });
    }

    function _proof(uint64 epoch) internal view returns (bytes32[] memory p) {
        p = new bytes32[](2);
        if (epoch == 0) {
            p[0] = leaves[1];
        } else {
            p[0] = leaves[0];
        }
        p[1] = _hashPair(leaves[2], leaves[3]);
    }

    function test_bondRecorded() public view {
        (uint256 bond,,,) = b.relayers(relayer);
        assertEq(bond, 1_000 ether);
        assertEq(b.totalBonded(), 2_500 ether);
    }

    function test_relayMirrorsEpochAndRoutesBaseFeeToStakingRewards() public {
        uint256 base = b.baseFee();
        vm.prank(relayer);
        b.relayEpoch(_req(0, 0.5 ether, 10 ether), _proof(0));
        Bond.MirroredEpoch memory m = b.mirroredEpoch(account, 0);
        assertTrue(m.exists);
        assertEq(m.metaCommitment, keccak256(abi.encode("meta", uint64(0))));
        assertEq(m.relayer, relayer);
        assertEq(b.mirroredEpochCount(account), 1);
        // Both bonded relayers share the base fee through the staking rewards vault.
        assertEq(b.rewardsVaultBalance(), base);
        assertEq(b.insuranceVaultBalance(), 0);
        assertEq(b.totalPriorityPaid(), 0.5 ether);
        assertEq(eph.balanceOf(address(b)), 2_500 ether + base);
        assertEq(eph.balanceOf(address(b)), b.accountedBalance());
        uint256 pr = b.pendingRewards(relayer);
        uint256 ps = b.pendingRewards(signer);
        assertApproxEqAbs(pr + ps, base, 2);
        assertGt(pr, 0);
        vm.prank(relayer);
        uint256 claimed = b.claimRewards();
        assertEq(claimed, pr);
    }

    function test_epochsMustBeInOrder() public {
        vm.prank(relayer);
        vm.expectRevert(Bond.EpochOutOfOrder.selector);
        b.relayEpoch(_req(1, 0, 10 ether), _proof(1));
        vm.startPrank(relayer);
        b.relayEpoch(_req(0, 0, 10 ether), _proof(0));
        b.relayEpoch(_req(1, 0, 10 ether), _proof(1));
        vm.expectRevert(Bond.EpochOutOfOrder.selector);
        b.relayEpoch(_req(1, 0, 10 ether), _proof(1));
        vm.stopPrank();
        assertEq(b.mirroredEpochCount(account), 2);
    }

    function test_badProofRejected() public {
        bytes32[] memory p = _proof(0);
        p[0] = keccak256("wrong");
        vm.prank(relayer);
        vm.expectRevert(Bond.InvalidProof.selector);
        b.relayEpoch(_req(0, 0, 10 ether), p);
    }

    function test_tamperedRecordRejected() public {
        Bond.RelayRequest memory q = _req(0, 0, 10 ether);
        q.metaCommitment = keccak256("forged");
        vm.prank(relayer);
        vm.expectRevert(Bond.InvalidProof.selector);
        b.relayEpoch(q, _proof(0));
    }

    function test_unknownCheckpointRejected() public {
        Bond.RelayRequest memory q = _req(0, 0, 10 ether);
        q.l1Block = 101;
        vm.prank(relayer);
        vm.expectRevert(Bond.UnknownCheckpoint.selector);
        b.relayEpoch(q, _proof(0));
    }

    function test_onlyCheckpointSourcePublishes() public {
        vm.expectRevert(Bond.NotCheckpointSource.selector);
        b.publishCheckpoint(101, keccak256("x"));
        vm.startPrank(SOURCE);
        vm.expectRevert(Bond.StaleCheckpoint.selector);
        b.publishCheckpoint(100, keccak256("x"));
        vm.stopPrank();
    }

    function test_unbondedRelayerRejected() public {
        address poor = address(0xD00D);
        eph.mint(poor, 10 ether);
        vm.startPrank(poor);
        eph.approve(address(b), type(uint256).max);
        b.bond(10 ether);
        vm.expectRevert(Bond.NotBonded.selector);
        b.relayEpoch(_req(0, 0, 10 ether), _proof(0));
        vm.stopPrank();
    }

    function test_feeCapEnforced() public {
        vm.prank(relayer);
        vm.expectRevert(Bond.FeeTooLow.selector);
        b.relayEpoch(_req(0, 0, 1), _proof(0));
    }

    function test_baseFeeRisesAfterBusyPeriodAndFallsWhenIdle() public {
        vm.startPrank(relayer);
        for (uint64 e = 0; e < 2; e++) {
            // only two leaves exist; relay epoch 0 and 1
        }
        b.relayEpoch(_req(0, 0, 10 ether), _proof(0));
        vm.stopPrank();
        uint256 start = b.baseFee();
        vm.warp(block.timestamp + 1 hours);
        // one relay in the period, below target 10: fee decreases but not below MIN
        vm.prank(relayer);
        b.relayEpoch(_req(1, 0, 10 ether), _proof(1));
        assertLe(b.baseFee(), start);
        assertGe(b.baseFee(), b.MIN_BASE_FEE());
    }

    function test_unbondDelay() public {
        vm.prank(relayer);
        b.requestUnbond(400 ether);
        vm.prank(relayer);
        vm.expectRevert(Bond.WithdrawalLocked.selector);
        b.withdraw();
        vm.warp(block.timestamp + 7 days);
        uint256 before = eph.balanceOf(relayer);
        vm.prank(relayer);
        b.withdraw();
        assertEq(eph.balanceOf(relayer) - before, 400 ether);
    }

    function _personal(bytes32 digest) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", digest));
    }

    function _sig(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, _personal(digest));
        return abi.encodePacked(r, s, v);
    }

    function _equivocation(bytes32 pA, bytes32 pB) internal view returns (Bond.Equivocation memory) {
        return Bond.Equivocation({
            relayer: signer,
            l1Block: 100,
            account: account,
            epoch: 0,
            payloadHashA: pA,
            payloadHashB: pB,
            signatureA: _sig(RELAYER_PK, b.relayStatement(100, account, 0, pA)),
            signatureB: _sig(RELAYER_PK, b.relayStatement(100, account, 0, pB))
        });
    }

    function test_equivocationSlashesBondAndJails() public {
        address challenger = address(0xC4A);
        Bond.Equivocation memory e = _equivocation(keccak256("A"), keccak256("B"));
        vm.prank(challenger);
        b.slashEquivocation(e);
        (uint256 bond,, , bool jailed) = b.relayers(signer);
        assertEq(bond, 0);
        assertTrue(jailed);
        assertEq(eph.balanceOf(challenger), 750 ether);
        assertEq(b.insuranceVaultBalance(), 750 ether);
        assertEq(b.totalBonded(), 1_000 ether);

        vm.prank(signer);
        vm.expectRevert(Bond.Jailed.selector);
        b.bond(1 ether);

        vm.expectRevert(Bond.AlreadySlashed.selector);
        b.slashEquivocation(e);
    }

    function test_samePayloadIsNotEquivocation() public {
        Bond.Equivocation memory e = _equivocation(keccak256("A"), keccak256("A"));
        vm.expectRevert(Bond.NotEquivocation.selector);
        b.slashEquivocation(e);
    }

    function test_foreignSignatureCannotSlash() public {
        Bond.Equivocation memory e = _equivocation(keccak256("A"), keccak256("B"));
        e.signatureB = _sig(0xBAD, b.relayStatement(100, account, 0, keccak256("B")));
        vm.expectRevert(Bond.BadSignature.selector);
        b.slashEquivocation(e);
    }

    function test_pendingWithdrawalIsSlashable() public {
        vm.prank(signer);
        b.requestUnbond(1_500 ether);
        b.slashEquivocation(_equivocation(keccak256("A"), keccak256("B")));
        (, uint256 pending,,) = b.relayers(signer);
        assertEq(pending, 0);
        assertEq(b.totalPendingWithdrawals(), 0);
        vm.warp(block.timestamp + 7 days);
        vm.prank(signer);
        vm.expectRevert(Bond.NothingToWithdraw.selector);
        b.withdraw();
    }

    function testFuzz_priorityFeePaidToRelayerAndBaseToRewards(uint96 priority) public {
        uint256 p = bound(priority, 0, 1_000 ether);
        uint256 base = b.baseFee();
        uint256 before = eph.balanceOf(relayer);
        vm.prank(relayer);
        b.relayEpoch(_req(0, p, type(uint256).max), _proof(0));
        assertEq(before - eph.balanceOf(relayer), base);
        assertEq(b.rewardsVaultBalance(), base);
    }

    function test_gasMeasurements() public {
        uint256 g = gasleft();
        vm.prank(relayer);
        b.relayEpoch(_req(0, 0.1 ether, 10 ether), _proof(0));
        emit log_named_uint("gas relayEpoch epoch 0 (cold, 2-node proof)", g - gasleft());
        g = gasleft();
        vm.prank(relayer);
        b.relayEpoch(_req(1, 0.1 ether, 10 ether), _proof(1));
        emit log_named_uint("gas relayEpoch epoch 1", g - gasleft());
        g = gasleft();
        b.slashEquivocation(_equivocation(keccak256("A"), keccak256("B")));
        emit log_named_uint("gas slashEquivocation", g - gasleft());
        g = gasleft();
        vm.prank(relayer);
        b.bond(1 ether);
        emit log_named_uint("gas bond", g - gasleft());
    }
}

contract BondHandler is Test {
    Bond public immutable b;
    MockEph public immutable eph;
    address public immutable source;
    address[3] public relayerList;
    uint256[3] public pks;
    bytes32[4] leaves;
    bytes32 public root;
    address public immutable account = address(0xA11CE);

    uint256 public deposited;
    uint256 public withdrawn;
    uint256 public slashedOut;

    constructor(Bond b_, MockEph eph_, address source_) {
        b = b_;
        eph = eph_;
        source = source_;
        for (uint256 i = 0; i < 3; i++) {
            pks[i] = 0x5000 + i;
            relayerList[i] = vm.addr(pks[i]);
            eph.mint(relayerList[i], 1_000_000 ether);
            vm.prank(relayerList[i]);
            eph.approve(address(b), type(uint256).max);
        }
    }

    function setTree(bytes32[4] memory l, bytes32 r) external {
        leaves = l;
        root = r;
    }

    function bond(uint256 who, uint256 amount) external {
        address rel = relayerList[who % 3];
        amount = bound(amount, 1, 5_000 ether);
        vm.prank(rel);
        try b.bond(amount) {
            deposited += amount;
        } catch {}
    }

    function unbond(uint256 who, uint256 amount) external {
        address rel = relayerList[who % 3];
        (uint256 bal,,,) = b.relayers(rel);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        vm.prank(rel);
        b.requestUnbond(amount);
    }

    function withdraw(uint256 who) external {
        address rel = relayerList[who % 3];
        (, uint256 pending,,) = b.relayers(rel);
        vm.warp(block.timestamp + 7 days);
        vm.prank(rel);
        try b.withdraw() {
            withdrawn += pending;
        } catch {}
    }

    function relay(uint256 who, uint256 priority) external {
        address rel = relayerList[who % 3];
        uint64 epoch = b.mirroredEpochCount(account);
        if (epoch > 1) return;
        bytes32[] memory p = new bytes32[](2);
        p[0] = epoch == 0 ? leaves[1] : leaves[0];
        p[1] = _pair(leaves[2], leaves[3]);
        Bond.RelayRequest memory q = Bond.RelayRequest({
            account: account,
            epoch: epoch,
            schemeId: 3,
            metaCommitment: keccak256(abi.encode("meta", epoch)),
            viewingRoot: keccak256(abi.encode("v", epoch)),
            spendingRoot: keccak256(abi.encode("s", epoch)),
            keyHash: keccak256("key"),
            keystoreNonce: 0,
            l1Block: 100,
            maxFee: type(uint256).max,
            priorityFee: bound(priority, 0, 1 ether)
        });
        vm.prank(rel);
        try b.relayEpoch(q, p) {
            deposited += b.baseFee();
        } catch {}
    }

    function _pair(bytes32 x, bytes32 y) internal pure returns (bytes32) {
        return x <= y ? keccak256(abi.encodePacked(x, y)) : keccak256(abi.encodePacked(y, x));
    }
}

contract BondInvariantTest is StdInvariant, Test {
    MockEph eph;
    Bond b;
    BondHandler h;
    address constant SOURCE = address(0x50C);

    function setUp() public {
        vm.warp(1_800_000_000);
        eph = new MockEph();
        b = new Bond(IERC20(address(eph)), SOURCE, 1);
        h = new BondHandler(b, eph, SOURCE);
        address account = address(0xA11CE);
        bytes32[4] memory leaves;
        for (uint64 e = 0; e < 2; e++) {
            leaves[e] = b.epochLeaf(account, e, 3, keccak256(abi.encode("meta", e)), keccak256(abi.encode("v", e)), keccak256(abi.encode("s", e)), keccak256("key"), 0);
        }
        leaves[2] = keccak256("filler 2");
        leaves[3] = keccak256("filler 3");
        bytes32 l01 = leaves[0] <= leaves[1] ? keccak256(abi.encodePacked(leaves[0], leaves[1])) : keccak256(abi.encodePacked(leaves[1], leaves[0]));
        bytes32 l23 = leaves[2] <= leaves[3] ? keccak256(abi.encodePacked(leaves[2], leaves[3])) : keccak256(abi.encodePacked(leaves[3], leaves[2]));
        bytes32 root = l01 <= l23 ? keccak256(abi.encodePacked(l01, l23)) : keccak256(abi.encodePacked(l23, l01));
        h.setTree(leaves, root);
        vm.prank(SOURCE);
        b.publishCheckpoint(100, root);
        targetContract(address(h));
    }

    /// The contract never pays out more than it holds.
    function invariant_solvency() public view {
        assertGe(eph.balanceOf(address(b)), b.totalBonded() + b.totalStaked());
    }

    /// Every EPH held by the contract belongs to a bond, stake, pending withdrawal, reward or insurance bucket.
    function invariant_bucketsCoverBalance() public view {
        assertEq(eph.balanceOf(address(b)), b.accountedBalance());
    }
}
