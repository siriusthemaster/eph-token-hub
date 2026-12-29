// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/// @title EphKeystoreSyncRelayerBond
/// @notice Economic layer for syncing versioned keystore stealth epoch records from Ethereum L1 to
///         an L2. Relayers post a slashable EPH bond. To mirror an epoch record, a relayer proves
///         that the record's leaf belongs to an L1 state root published by the configured L1
///         checkpoint source.
///
///         Fee routing (fees are never destroyed or sent to an unspendable address):
///         1. The EIP-1559 style base fee of each sync goes to the staking rewards vault and is
///            distributed pro rata to active EPH stakers and bonded relayers, who claim it.
///         2. EPH holders that stake or bond at or above a tier threshold get a fee rebate, and a
///            per-period priority quota of syncs that skip the base fee entirely.
///         3. Slashed collateral is split between the honest challenger and the slashing insurance
///            vault.
///
/// @dev Trust model. The checkpoint source is the L2's view of L1 state roots, for example the
///      rollup L1 block oracle. This contract does not verify L1 consensus. A record is accepted
///      only with a Merkle proof against a published root, so a bonded relayer cannot invent a
///      record. Slashing covers equivocation: one relayer signing two different payloads for the
///      same L1 block, account and epoch.
///
///      The contract has no owner.
contract EphKeystoreSyncRelayerBond {
    IERC20 public immutable EPH;
    address public immutable CHECKPOINT_SOURCE;
    uint64 public immutable L1_CHAIN_ID;

    uint256 public constant MIN_BOND = 1_000 ether;
    uint64 public constant UNBONDING_DELAY = 7 days;
    uint256 public constant SLASH_CHALLENGER_BPS = 5_000;
    uint256 public constant BPS = 10_000;
    uint256 private constant ACC_PRECISION = 1e27;

    uint256 public constant TARGET_RELAYS_PER_PERIOD = 10;
    uint64 public constant PERIOD = 1 hours;
    uint256 public constant BASE_FEE_CHANGE_DENOMINATOR = 8;
    uint256 public constant MIN_BASE_FEE = 0.001 ether;

    // Holder tiers, measured on stake + bond of the paying relayer.
    uint256 public constant TIER1_MIN = 2_000 ether;
    uint256 public constant TIER2_MIN = 10_000 ether;
    uint256 public constant TIER3_MIN = 100_000 ether;

    struct Relayer {
        uint256 bond;
        uint256 pendingWithdrawal;
        uint64 withdrawableAt;
        bool jailed;
    }

    struct Stake {
        uint256 amount;
        uint256 pendingWithdrawal;
        uint64 withdrawableAt;
    }

    struct MirroredEpoch {
        bytes32 metaCommitment;
        bytes32 viewingRoot;
        bytes32 spendingRoot;
        bytes32 keyHash;
        uint64 keystoreNonce;
        uint64 l1Block;
        uint8 schemeId;
        bool exists;
        address relayer;
    }

    struct RelayRequest {
        address account;
        uint64 epoch;
        uint8 schemeId;
        bytes32 metaCommitment;
        bytes32 viewingRoot;
        bytes32 spendingRoot;
        bytes32 keyHash;
        uint64 keystoreNonce;
        uint64 l1Block;
        uint256 maxFee;
        uint256 priorityFee;
    }

    struct Equivocation {
        address relayer;
        uint64 l1Block;
        address account;
        uint64 epoch;
        bytes32 payloadHashA;
        bytes32 payloadHashB;
        bytes signatureA;
        bytes signatureB;
    }

    mapping(address relayer => Relayer) public relayers;
    mapping(address staker => Stake) public stakes;
    mapping(uint64 l1Block => bytes32 stateRoot) public l1StateRoots;
    mapping(address account => mapping(uint64 epoch => MirroredEpoch)) private _mirrored;
    mapping(address account => uint64) public mirroredEpochCount;
    mapping(bytes32 slot => bool) public slashedSlot;

    // Staking rewards vault accounting (reward weight = active stake + active bond).
    mapping(address account => uint256) public rewardWeight;
    mapping(address account => uint256) public rewardDebt;
    mapping(address account => uint256) public accruedRewards;
    uint256 public totalRewardWeight;
    uint256 public accRewardPerWeight;
    uint256 public rewardsVaultBalance;
    uint256 public totalRewardsClaimed;

    // Priority quota usage per holder.
    mapping(address holder => uint64) public quotaPeriodStart;
    mapping(address holder => uint256) public quotaUsed;

    uint256 public totalBonded;
    uint256 public totalPendingWithdrawals;
    uint256 public totalStaked;
    uint256 public totalPendingStakeWithdrawals;
    uint256 public insuranceVaultBalance;
    uint256 public totalRebated;
    /// @notice Sum of declared priority tips. The relayer is the payer and the payee of its own tip,
    ///         so no tokens move for it.
    uint256 public totalPriorityPaid;

    uint256 public baseFee = MIN_BASE_FEE;
    uint64 public periodStart;
    uint256 public relaysInPeriod;

    event CheckpointPublished(uint64 indexed l1Block, bytes32 stateRoot);
    event Bonded(address indexed relayer, uint256 amount, uint256 bond);
    event UnbondRequested(address indexed relayer, uint256 amount, uint64 withdrawableAt);
    event Withdrawn(address indexed relayer, uint256 amount);
    event Staked(address indexed staker, uint256 amount, uint256 stake);
    event UnstakeRequested(address indexed staker, uint256 amount, uint64 withdrawableAt);
    event StakeWithdrawn(address indexed staker, uint256 amount);
    event RewardsFunded(uint256 amount, uint256 toInsurance);
    event RewardsClaimed(address indexed account, uint256 amount);
    event EpochMirrored(
        address indexed account,
        uint64 indexed epoch,
        address indexed relayer,
        uint64 l1Block,
        bytes32 metaCommitment,
        uint256 baseFeeCharged,
        uint256 rebate,
        uint256 priorityFeePaid,
        uint8 tier,
        bool quotaUsed
    );
    event BaseFeeUpdated(uint256 previousBaseFee, uint256 newBaseFee, uint256 relaysInPeriod);
    event InsuranceFunded(uint256 amount);
    event Slashed(
        address indexed relayer, address indexed challenger, uint256 slashed, uint256 toChallenger, uint256 toInsurance
    );

    error NotCheckpointSource();
    error StaleCheckpoint();
    error UnknownCheckpoint();
    error InvalidProof();
    error NotBonded();
    error Jailed();
    error NothingToWithdraw();
    error WithdrawalLocked();
    error EpochOutOfOrder();
    error FeeTooLow();
    error BadSignature();
    error NotEquivocation();
    error AlreadySlashed();
    error TransferFailed();
    error ZeroAddress();
    error ZeroAmount();
    error Reentrant();

    uint256 private _locked = 1;

    modifier nonReentrant() {
        if (_locked != 1) revert Reentrant();
        _locked = 2;
        _;
        _locked = 1;
    }

    /// @param eph EPH token. Canonical deployment: 0xc1A5D2A623C44408553Fe720570530e1710b9F46.
    constructor(IERC20 eph, address checkpointSource, uint64 l1ChainId) {
        if (address(eph) == address(0) || checkpointSource == address(0)) revert ZeroAddress();
        EPH = eph;
        CHECKPOINT_SOURCE = checkpointSource;
        L1_CHAIN_ID = l1ChainId;
        periodStart = uint64(block.timestamp);
    }

    // ---------------------------------------------------------------------------------------
    // Checkpoints
    // ---------------------------------------------------------------------------------------

    /// @notice Publish the L1 state root for an L1 block. A block can be published only once.
    function publishCheckpoint(uint64 l1Block, bytes32 stateRoot) external {
        if (msg.sender != CHECKPOINT_SOURCE) revert NotCheckpointSource();
        if (stateRoot == bytes32(0) || l1StateRoots[l1Block] != bytes32(0)) revert StaleCheckpoint();
        l1StateRoots[l1Block] = stateRoot;
        emit CheckpointPublished(l1Block, stateRoot);
    }

    // ---------------------------------------------------------------------------------------
    // Bonds (relayers)
    // ---------------------------------------------------------------------------------------

    function bond(uint256 amount) external nonReentrant {
        Relayer storage rel = relayers[msg.sender];
        if (rel.jailed) revert Jailed();
        if (amount == 0) revert ZeroAmount();
        _settle(msg.sender);
        rel.bond += amount;
        totalBonded += amount;
        _syncWeight(msg.sender);
        _pull(msg.sender, amount);
        emit Bonded(msg.sender, amount, rel.bond);
    }

    /// @notice Start unbonding. The amount stays slashable until the delay passes, and earns no rewards.
    function requestUnbond(uint256 amount) external nonReentrant {
        Relayer storage rel = relayers[msg.sender];
        if (amount == 0 || amount > rel.bond) revert NothingToWithdraw();
        _settle(msg.sender);
        rel.bond -= amount;
        rel.pendingWithdrawal += amount;
        rel.withdrawableAt = uint64(block.timestamp) + UNBONDING_DELAY;
        totalBonded -= amount;
        totalPendingWithdrawals += amount;
        _syncWeight(msg.sender);
        emit UnbondRequested(msg.sender, amount, rel.withdrawableAt);
    }

    function withdraw() external nonReentrant {
        Relayer storage rel = relayers[msg.sender];
        uint256 amount = rel.pendingWithdrawal;
        if (amount == 0) revert NothingToWithdraw();
        if (block.timestamp < rel.withdrawableAt) revert WithdrawalLocked();
        rel.pendingWithdrawal = 0;
        totalPendingWithdrawals -= amount;
        _push(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    // ---------------------------------------------------------------------------------------
    // Staking (EPH holders)
    // ---------------------------------------------------------------------------------------

    /// @notice Stake EPH to earn a share of sync base fees and to qualify for holder tiers.
    function stake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _settle(msg.sender);
        stakes[msg.sender].amount += amount;
        totalStaked += amount;
        _syncWeight(msg.sender);
        _pull(msg.sender, amount);
        emit Staked(msg.sender, amount, stakes[msg.sender].amount);
    }

    function requestUnstake(uint256 amount) external nonReentrant {
        Stake storage st = stakes[msg.sender];
        if (amount == 0 || amount > st.amount) revert NothingToWithdraw();
        _settle(msg.sender);
        st.amount -= amount;
        st.pendingWithdrawal += amount;
        st.withdrawableAt = uint64(block.timestamp) + UNBONDING_DELAY;
        totalStaked -= amount;
        totalPendingStakeWithdrawals += amount;
        _syncWeight(msg.sender);
        emit UnstakeRequested(msg.sender, amount, st.withdrawableAt);
    }

    function withdrawStake() external nonReentrant {
        Stake storage st = stakes[msg.sender];
        uint256 amount = st.pendingWithdrawal;
        if (amount == 0) revert NothingToWithdraw();
        if (block.timestamp < st.withdrawableAt) revert WithdrawalLocked();
        st.pendingWithdrawal = 0;
        totalPendingStakeWithdrawals -= amount;
        _push(msg.sender, amount);
        emit StakeWithdrawn(msg.sender, amount);
    }

    /// @notice Claim staking rewards earned from sync base fees.
    function claimRewards() external nonReentrant returns (uint256 amount) {
        _settle(msg.sender);
        amount = accruedRewards[msg.sender];
        if (amount == 0) revert ZeroAmount();
        accruedRewards[msg.sender] = 0;
        rewardsVaultBalance -= amount;
        totalRewardsClaimed += amount;
        _push(msg.sender, amount);
        emit RewardsClaimed(msg.sender, amount);
    }

    function pendingRewards(address account) external view returns (uint256) {
        uint256 accumulated = (rewardWeight[account] * accRewardPerWeight) / ACC_PRECISION;
        uint256 fresh = accumulated > rewardDebt[account] ? accumulated - rewardDebt[account] : 0;
        return accruedRewards[account] + fresh;
    }

    // ---------------------------------------------------------------------------------------
    // Holder tiers
    // ---------------------------------------------------------------------------------------

    /// @notice Tier of an EPH holder from its active stake plus active bond.
    function holderTier(address holder) public view returns (uint8) {
        uint256 h = stakes[holder].amount + relayers[holder].bond;
        if (h >= TIER3_MIN) return 3;
        if (h >= TIER2_MIN) return 2;
        if (h >= TIER1_MIN) return 1;
        return 0;
    }

    /// @notice Base-fee rebate in basis points for a tier.
    function rebateBps(uint8 tier) public pure returns (uint256) {
        if (tier == 1) return 1_000;
        if (tier == 2) return 2_500;
        if (tier == 3) return 5_000;
        return 0;
    }

    /// @notice Priority quota: syncs per period that skip the base fee, by tier.
    function priorityQuota(uint8 tier) public pure returns (uint256) {
        if (tier == 1) return 2;
        if (tier == 2) return 5;
        if (tier == 3) return 10;
        return 0;
    }

    /// @notice Remaining priority quota of a holder in the current period.
    function quotaRemaining(address holder) public view returns (uint256) {
        uint256 quota = priorityQuota(holderTier(holder));
        if (block.timestamp >= uint256(quotaPeriodStart[holder]) + PERIOD) return quota;
        uint256 used = quotaUsed[holder];
        return used >= quota ? 0 : quota - used;
    }

    // ---------------------------------------------------------------------------------------
    // Relay
    // ---------------------------------------------------------------------------------------

    /// @notice Mirror the next epoch record of `q.account` from L1, proven against a published root.
    ///         The relayer pays the sync fee in EPH, minus its holder rebate or priority quota.
    /// @dev Epochs must be mirrored in order from 0, so the L2 copy never has gaps.
    function relayEpoch(RelayRequest calldata q, bytes32[] calldata proof) external nonReentrant {
        Relayer storage rel = relayers[msg.sender];
        if (rel.jailed) revert Jailed();
        if (rel.bond < MIN_BOND) revert NotBonded();

        bytes32 root = l1StateRoots[q.l1Block];
        if (root == bytes32(0)) revert UnknownCheckpoint();
        bytes32 leaf = epochLeaf(
            q.account, q.epoch, q.schemeId, q.metaCommitment, q.viewingRoot, q.spendingRoot, q.keyHash, q.keystoreNonce
        );
        if (!verifyProof(proof, root, leaf)) revert InvalidProof();

        uint64 count = mirroredEpochCount[q.account];
        if (q.epoch != count) revert EpochOutOfOrder();

        _updateBaseFee();
        uint256 base = baseFee;

        uint8 tier = holderTier(msg.sender);
        bool usedQuota = false;
        uint256 rebate = 0;
        if (quotaRemaining(msg.sender) > 0) {
            if (block.timestamp >= uint256(quotaPeriodStart[msg.sender]) + PERIOD) {
                quotaPeriodStart[msg.sender] = uint64(block.timestamp);
                quotaUsed[msg.sender] = 0;
            }
            quotaUsed[msg.sender] += 1;
            usedQuota = true;
            rebate = base;
        } else {
            rebate = (base * rebateBps(tier)) / BPS;
        }
        uint256 charged = base - rebate;
        uint256 fee = charged + q.priorityFee;
        if (fee > q.maxFee) revert FeeTooLow();

        _mirrored[q.account][q.epoch] = MirroredEpoch({
            metaCommitment: q.metaCommitment,
            viewingRoot: q.viewingRoot,
            spendingRoot: q.spendingRoot,
            keyHash: q.keyHash,
            keystoreNonce: q.keystoreNonce,
            l1Block: q.l1Block,
            schemeId: q.schemeId,
            exists: true,
            relayer: msg.sender
        });
        mirroredEpochCount[q.account] = count + 1;
        relaysInPeriod += 1;
        totalRebated += rebate;
        totalPriorityPaid += q.priorityFee;

        // the priority fee is a tip to the relaying msg.sender, who is also the payer, so
        // it is checked against maxFee and recorded in totalPriorityPaid but not moved on chain.
        if (charged != 0) _pull(msg.sender, charged);
        _fundRewards(charged);
        emit EpochMirrored(
            q.account, q.epoch, msg.sender, q.l1Block, q.metaCommitment, charged, rebate, q.priorityFee, tier, usedQuota
        );
    }

    /// @dev Credit the staking rewards vault. If nobody is staking or bonded, the fee goes to the
    ///      insurance vault instead of being stranded. Rounding dust also goes to insurance.
    function _fundRewards(uint256 amount) private {
        if (amount == 0) return;
        if (totalRewardWeight == 0) {
            insuranceVaultBalance += amount;
            emit InsuranceFunded(amount);
            return;
        }
        uint256 increment = (amount * ACC_PRECISION) / totalRewardWeight;
        uint256 distributed = (increment * totalRewardWeight) / ACC_PRECISION;
        accRewardPerWeight += increment;
        rewardsVaultBalance += distributed;
        emit RewardsFunded(distributed, amount - distributed);
        if (amount > distributed) {
            insuranceVaultBalance += amount - distributed;
            emit InsuranceFunded(amount - distributed);
        }
    }

    /// @dev EIP-1559 style update, at most once per period, from the relays of the finished period.
    function _updateBaseFee() private {
        if (uint64(block.timestamp) - periodStart < PERIOD) return;
        uint256 previous = baseFee;
        uint256 used = relaysInPeriod;
        if (used > TARGET_RELAYS_PER_PERIOD) {
            baseFee = previous + (previous * (used - TARGET_RELAYS_PER_PERIOD)) / TARGET_RELAYS_PER_PERIOD
                / BASE_FEE_CHANGE_DENOMINATOR;
        } else if (used < TARGET_RELAYS_PER_PERIOD) {
            uint256 delta = (previous * (TARGET_RELAYS_PER_PERIOD - used)) / TARGET_RELAYS_PER_PERIOD
                / BASE_FEE_CHANGE_DENOMINATOR;
            baseFee = previous > delta + MIN_BASE_FEE ? previous - delta : MIN_BASE_FEE;
        }
        relaysInPeriod = 0;
        periodStart = uint64(block.timestamp);
        emit BaseFeeUpdated(previous, baseFee, used);
    }

    // ---------------------------------------------------------------------------------------
    // Slashing
    // ---------------------------------------------------------------------------------------

    /// @notice Digest a relayer signs (EIP-191 personal message) to promise a payload.
    function relayStatement(uint64 l1Block, address account, uint64 epoch, bytes32 payloadHash)
        public
        view
        returns (bytes32)
    {
        return keccak256(
            abi.encode(
                "EphKeystoreSyncRelayerBond/statement/v1",
                block.chainid,
                address(this),
                L1_CHAIN_ID,
                l1Block,
                account,
                epoch,
                payloadHash
            )
        );
    }

    /// @notice Slash a relayer that signed two different payloads for the same L1 block, account
    ///         and epoch. Half of its bond and pending withdrawal goes to the honest challenger,
    ///         half to the slashing insurance vault. The relayer is jailed.
    function slashEquivocation(Equivocation calldata e) external nonReentrant {
        if (e.payloadHashA == e.payloadHashB) revert NotEquivocation();
        if (e.relayer == address(0)) revert BadSignature();
        bytes32 stA = relayStatement(e.l1Block, e.account, e.epoch, e.payloadHashA);
        bytes32 stB = relayStatement(e.l1Block, e.account, e.epoch, e.payloadHashB);
        if (_recoverPersonal(stA, e.signatureA) != e.relayer || _recoverPersonal(stB, e.signatureB) != e.relayer) {
            revert BadSignature();
        }
        bytes32 slot = keccak256(abi.encode(e.relayer, e.l1Block, e.account, e.epoch));
        if (slashedSlot[slot]) revert AlreadySlashed();
        slashedSlot[slot] = true;

        Relayer storage rel = relayers[e.relayer];
        _settle(e.relayer);
        uint256 fromBond = rel.bond;
        uint256 fromPending = rel.pendingWithdrawal;
        uint256 slashed = fromBond + fromPending;
        rel.bond = 0;
        rel.pendingWithdrawal = 0;
        rel.jailed = true;
        totalBonded -= fromBond;
        totalPendingWithdrawals -= fromPending;
        _syncWeight(e.relayer);

        uint256 toChallenger = (slashed * SLASH_CHALLENGER_BPS) / BPS;
        uint256 toInsurance = slashed - toChallenger;
        insuranceVaultBalance += toInsurance;
        if (toChallenger != 0) _push(msg.sender, toChallenger);
        emit InsuranceFunded(toInsurance);
        emit Slashed(e.relayer, msg.sender, slashed, toChallenger, toInsurance);
    }

    // ---------------------------------------------------------------------------------------
    // Reward accounting
    // ---------------------------------------------------------------------------------------

    function _settle(address account) private {
        uint256 accumulated = (rewardWeight[account] * accRewardPerWeight) / ACC_PRECISION;
        if (accumulated > rewardDebt[account]) accruedRewards[account] += accumulated - rewardDebt[account];
        rewardDebt[account] = accumulated;
    }

    function _syncWeight(address account) private {
        uint256 old = rewardWeight[account];
        uint256 next = stakes[account].amount + relayers[account].bond;
        rewardWeight[account] = next;
        totalRewardWeight = totalRewardWeight + next - old;
        rewardDebt[account] = (next * accRewardPerWeight) / ACC_PRECISION;
    }

    // ---------------------------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------------------------

    function mirroredEpoch(address account, uint64 epoch) external view returns (MirroredEpoch memory) {
        return _mirrored[account][epoch];
    }

    /// @notice Leaf of one epoch record. Double hashed so a leaf cannot be confused with an inner node.
    function epochLeaf(
        address account,
        uint64 epoch,
        uint8 schemeId,
        bytes32 metaCommitment,
        bytes32 viewingRoot,
        bytes32 spendingRoot,
        bytes32 keyHash,
        uint64 keystoreNonce
    ) public pure returns (bytes32) {
        return keccak256(
            bytes.concat(
                keccak256(
                    abi.encode(
                        "stealth/epoch-leaf/v1",
                        account,
                        epoch,
                        schemeId,
                        metaCommitment,
                        viewingRoot,
                        spendingRoot,
                        keyHash,
                        keystoreNonce
                    )
                )
            )
        );
    }

    /// @notice Sorted-pair Merkle proof verification.
    function verifyProof(bytes32[] calldata proof, bytes32 root, bytes32 leaf) public pure returns (bool) {
        bytes32 h = leaf;
        for (uint256 i = 0; i < proof.length; i++) {
            bytes32 p = proof[i];
            h = h <= p ? keccak256(abi.encodePacked(h, p)) : keccak256(abi.encodePacked(p, h));
        }
        return h == root;
    }

    /// @notice EPH held by the contract, split by accounting bucket.
    function accountedBalance() external view returns (uint256) {
        return totalBonded + totalPendingWithdrawals + totalStaked + totalPendingStakeWithdrawals + rewardsVaultBalance
            + insuranceVaultBalance;
    }

    // ---------------------------------------------------------------------------------------
    // Token helpers
    // ---------------------------------------------------------------------------------------

    function _pull(address from, uint256 amount) private {
        if (amount == 0) return;
        _check(abi.encodeCall(IERC20.transferFrom, (from, address(this), amount)));
    }

    function _push(address to, uint256 amount) private {
        _check(abi.encodeCall(IERC20.transfer, (to, amount)));
    }

    function _check(bytes memory data) private {
        (bool ok, bytes memory ret) = address(EPH).call(data);
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _recoverPersonal(bytes32 digest, bytes calldata signature) private pure returns (address) {
        if (signature.length != 65) return address(0);
        bytes32 r = bytes32(signature[0:32]);
        bytes32 s = bytes32(signature[32:64]);
        uint8 v = uint8(signature[64]);
        if (v < 27) v += 27;
        if (v != 27 && v != 28) return address(0);
        if (uint256(s) > 0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0) return address(0);
        return ecrecover(keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", digest)), v, r, s);
    }
}
