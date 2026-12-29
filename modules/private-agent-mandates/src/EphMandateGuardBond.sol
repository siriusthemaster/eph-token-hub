// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/// @title EphMandateGuardBond
/// @notice Supply-preserving economic layer for private policy-bound agent mandates. Two operator roles
///         post a slashable EPH bond and earn fees for serving mandate traffic:
///           - PolicyProver: builds mandate witnesses (policy openings, allowlist and ASP proofs),
///           - MandateRelayer: submits mandate payments and kill-switch transactions.
///
///         An operator is slashed when it relays or proves a payment for a revoked keystore epoch, or a
///         payment whose ASP Proof-of-Innocence root is not the valid root. Evidence is the operator's
///         own signature over the relay attestation plus the mandate state published by the registered
///         mandate owner.
///
///         every published mandate state gets a version number and a publish time. The
///         operator signs the state version it relied on and the time it relayed. A challenge only
///         slashes when the signed version itself forbids the payment, or when a later version that
///         forbids it was published at least STATE_GRACE before the signed relay time. A state change
///         published after the service can never slash it. When the challenger is the mandate owner
///         its challenger share goes to the insurance reserve.
///
///         Four pillars, none of which reduces token supply:
///         1. Slashable operator bond. Slashed collateral goes half to the challenger, half to the
///            insurance reserve.
///         2. 40 / 50 / 10 fee split: 40% to the serving operator, 50% to EPH stakers and bonded
///            operators pro rata, 10% to the insurance reserve.
///         3. Holder priority quotas. Four institutional tiers by EPH held in stake or bond:
///            Standard (0), Bronze (2,000), Silver (10,000), Gold (100,000). Each tier gets a
///            per-period quota of mandate operations relayed without the protocol fee, plus priority.
///         4. Insurance reserve, paid to victims of slashed operators by the reserve manager.
///
///         Accounting: the EPH balance of this contract equals totalBonded + totalUnbonding + totalStaked
///         + totalStakeUnbonding + operatorRewards + stakingRewardVault + insuranceReserve
///         + pendingWithdrawals.
contract EphMandateGuardBond {
    IERC20 public immutable EPH;
    address public immutable SLASHER;
    address public immutable RESERVE_MANAGER;

    uint256 public constant BPS = 10_000;
    uint256 public constant OPERATOR_FEE_BPS = 4_000;
    uint256 public constant STAKER_FEE_BPS = 5_000;
    uint256 public constant INSURANCE_FEE_BPS = 1_000;
    uint256 public constant SLASH_CHALLENGER_BPS = 5_000;
    /// @notice Time an operator has to observe a newly published mandate state.
    uint256 public constant STATE_GRACE = 10 minutes;
    uint256 private constant ACC = 1e27;
    uint256 private constant HALF_N = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    uint256 public constant TIER_BRONZE = 2_000 ether;
    uint256 public constant TIER_SILVER = 10_000 ether;
    uint256 public constant TIER_GOLD = 100_000 ether;

    uint256 public immutable MIN_BOND;
    uint256 public immutable UNBONDING_DELAY;
    uint256 public immutable SLASH_BPS;
    uint256 public immutable PROTOCOL_FEE;
    uint256 public immutable QUOTA_PERIOD;

    enum Role {
        PolicyProver,
        MandateRelayer
    }

    enum Tier {
        Standard,
        Bronze,
        Silver,
        Gold
    }

    struct Unbond {
        uint256 amount;
        uint256 unlockTime;
    }

    struct MandateState {
        address owner;
        uint64 epoch;
        uint64 revokedAtEpoch; // 0 if never revoked
        bool revoked;
        bytes32 aspRoot;
        bool exists;
    }

    /// @notice Immutable copy of a published mandate state version.
    struct StateSnapshot {
        uint64 epoch;
        bool revoked;
        bytes32 aspRoot;
        uint64 publishedAt;
    }

    /// @notice The state version an attestation relied on and the operator-signed relay time.
    struct AttestationContext {
        uint64 stateVersion;
        uint64 relayedAt;
    }

    struct Attestation {
        address operator;
        Role role;
        bytes32 mandateId;
        uint64 epoch;
        bytes32 aspRoot;
        bytes32 paymentRef;
        bool challenged;
        bool exists;
    }

    mapping(Role => mapping(address => uint256)) public bondOf;
    mapping(Role => mapping(address => Unbond)) public unbondOf;
    mapping(Role => mapping(address => uint256)) public operatorRewards;

    mapping(address => uint256) public stakeOf;
    mapping(address => Unbond) public stakeUnbondOf;
    mapping(address => uint256) public rewardDebt;
    mapping(address => uint256) public accruedRewards;
    mapping(address => uint256) public quotaUsed;
    mapping(address => uint256) public quotaPeriodStart;
    mapping(address => uint256) public pendingWithdrawal;

    mapping(bytes32 => MandateState) public mandateState;
    mapping(bytes32 => Attestation) public attestations;
    mapping(bytes32 => AttestationContext) public attestationContext;
    /// @notice Latest state version per mandate (0 = never published).
    mapping(bytes32 => uint64) public stateVersion;
    mapping(bytes32 => mapping(uint64 => StateSnapshot)) public stateAt;

    uint256 public totalBonded;
    uint256 public totalUnbonding;
    uint256 public totalStaked;
    uint256 public totalStakeUnbonding;
    uint256 public operatorRewardsTotal;
    uint256 public stakingRewardVault;
    uint256 public insuranceReserve;
    uint256 public pendingWithdrawals;
    uint256 public totalRewardWeight;
    uint256 public accRewardPerWeight;
    uint256 public totalFees;
    uint256 public totalSlashed;
    uint256 public totalInsurancePaid;

    uint256 private _lock = 1;

    event Bonded(Role indexed role, address indexed operator, uint256 amount, uint256 bond);
    event UnbondRequested(Role indexed role, address indexed operator, uint256 amount, uint256 unlockTime);
    event UnbondWithdrawn(Role indexed role, address indexed operator, address to, uint256 amount);
    event Staked(address indexed account, uint256 amount, uint256 stake);
    event StakeUnbondRequested(address indexed account, uint256 amount, uint256 unlockTime);
    event StakeWithdrawn(address indexed account, address to, uint256 amount);
    event MandateStatePublished(bytes32 indexed mandateId, address indexed owner, uint64 epoch, bool revoked, bytes32 aspRoot);
    event RelayAttested(bytes32 indexed attestationId, address indexed operator, Role role, bytes32 indexed mandateId, uint64 epoch, bytes32 aspRoot);
    event FeePaid(address indexed holder, address indexed operator, Role role, uint256 fee, uint256 operatorShare, uint256 stakerShare, uint256 insuranceShare, bool quotaUsed);
    event OperatorSlashed(bytes32 indexed attestationId, address indexed operator, Role role, address indexed challenger, uint256 amount, bytes32 reason);
    event RewardsClaimed(address indexed account, address to, uint256 amount);
    event InsurancePaid(address indexed victim, uint256 amount);
    event Withdrawn(address indexed account, address to, uint256 amount);

    error ZeroAmount();
    error ZeroAddress();
    error BadParameter();
    error BelowMinBond();
    error UnbondPending();
    error NoUnbond();
    error UnbondLocked();
    error TransferFailed();
    error NotSlasher();
    error NotReserveManager();
    error NotMandateOwner();
    error UnknownMandate();
    error BadSignature();
    error UnknownAttestation();
    error AlreadyChallenged();
    error NoFault();
    error InsufficientReserve();
    error NothingToClaim();
    error Reentrant();
    error NotHolder();
    error EpochWentBackwards();

    bytes32 public constant ATTESTATION_TYPEHASH = keccak256(
        "MandateRelayAttestation(address operator,uint8 role,bytes32 mandateId,uint64 epoch,bytes32 aspRoot,bytes32 paymentRef,uint64 stateVersion,uint64 relayedAt)"
    );
    bytes32 public constant DOMAIN_TYPEHASH = keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    bytes32 public constant REASON_REVOKED_EPOCH = keccak256("revoked-keystore-epoch");
    bytes32 public constant REASON_INVALID_ASP = keccak256("invalid-asp-root");

    constructor(
        IERC20 eph,
        address slasher,
        address reserveManager,
        uint256 minBond,
        uint256 unbondingDelay,
        uint256 slashBps,
        uint256 protocolFee,
        uint256 quotaPeriod
    ) {
        if (address(eph) == address(0) || slasher == address(0) || reserveManager == address(0)) revert ZeroAddress();
        if (minBond == 0 || unbondingDelay == 0 || quotaPeriod == 0 || protocolFee == 0) revert BadParameter();
        if (slashBps == 0 || slashBps > BPS) revert BadParameter();
        EPH = eph;
        SLASHER = slasher;
        RESERVE_MANAGER = reserveManager;
        MIN_BOND = minBond;
        UNBONDING_DELAY = unbondingDelay;
        SLASH_BPS = slashBps;
        PROTOCOL_FEE = protocolFee;
        QUOTA_PERIOD = quotaPeriod;
    }

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrant();
        _lock = 2;
        _;
        _lock = 1;
    }

    // ------------------------------------------------------------------ tiers and quotas
    function tierOf(address account) public view returns (Tier) {
        uint256 held = stakeOf[account] + bondOf[Role.PolicyProver][account] + bondOf[Role.MandateRelayer][account];
        if (held >= TIER_GOLD) return Tier.Gold;
        if (held >= TIER_SILVER) return Tier.Silver;
        if (held >= TIER_BRONZE) return Tier.Bronze;
        return Tier.Standard;
    }

    /// @notice Mandate operations per quota period relayed without the protocol fee.
    function quotaOf(Tier tier) public pure returns (uint256) {
        if (tier == Tier.Gold) return 1_000;
        if (tier == Tier.Silver) return 200;
        if (tier == Tier.Bronze) return 50;
        return 0;
    }

    function quotaRemaining(address account) public view returns (uint256) {
        uint256 quota = quotaOf(tierOf(account));
        if (block.timestamp >= quotaPeriodStart[account] + QUOTA_PERIOD) return quota;
        uint256 used = quotaUsed[account];
        return used >= quota ? 0 : quota - used;
    }

    // ------------------------------------------------------------------ bonds
    function bond(Role role, uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (unbondOf[role][msg.sender].amount != 0) revert UnbondPending();
        _settle(msg.sender);
        _pull(msg.sender, amount);
        uint256 newBond = bondOf[role][msg.sender] + amount;
        if (newBond < MIN_BOND) revert BelowMinBond();
        bondOf[role][msg.sender] = newBond;
        totalBonded += amount;
        totalRewardWeight += amount;
        _updateDebt(msg.sender);
        emit Bonded(role, msg.sender, amount, newBond);
    }

    function requestUnbond(Role role) external nonReentrant {
        uint256 amount = bondOf[role][msg.sender];
        if (amount == 0) revert ZeroAmount();
        if (unbondOf[role][msg.sender].amount != 0) revert UnbondPending();
        _settle(msg.sender);
        bondOf[role][msg.sender] = 0;
        totalBonded -= amount;
        totalRewardWeight -= amount;
        unbondOf[role][msg.sender] = Unbond({amount: amount, unlockTime: block.timestamp + UNBONDING_DELAY});
        totalUnbonding += amount;
        _updateDebt(msg.sender);
        emit UnbondRequested(role, msg.sender, amount, block.timestamp + UNBONDING_DELAY);
    }

    function withdrawUnbond(Role role, address to) external nonReentrant {
        if (to == address(0) || to == address(this)) revert ZeroAddress();
        Unbond memory u = unbondOf[role][msg.sender];
        if (u.amount == 0) revert NoUnbond();
        if (block.timestamp < u.unlockTime) revert UnbondLocked();
        delete unbondOf[role][msg.sender];
        totalUnbonding -= u.amount;
        _push(to, u.amount);
        emit UnbondWithdrawn(role, msg.sender, to, u.amount);
    }

    // ------------------------------------------------------------------ staking
    function stake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (stakeUnbondOf[msg.sender].amount != 0) revert UnbondPending();
        _settle(msg.sender);
        _pull(msg.sender, amount);
        stakeOf[msg.sender] += amount;
        totalStaked += amount;
        totalRewardWeight += amount;
        _updateDebt(msg.sender);
        emit Staked(msg.sender, amount, stakeOf[msg.sender]);
    }

    function requestStakeUnbond() external nonReentrant {
        uint256 amount = stakeOf[msg.sender];
        if (amount == 0) revert ZeroAmount();
        if (stakeUnbondOf[msg.sender].amount != 0) revert UnbondPending();
        _settle(msg.sender);
        stakeOf[msg.sender] = 0;
        totalStaked -= amount;
        totalRewardWeight -= amount;
        stakeUnbondOf[msg.sender] = Unbond({amount: amount, unlockTime: block.timestamp + UNBONDING_DELAY});
        totalStakeUnbonding += amount;
        _updateDebt(msg.sender);
        emit StakeUnbondRequested(msg.sender, amount, block.timestamp + UNBONDING_DELAY);
    }

    function withdrawStakeUnbond(address to) external nonReentrant {
        if (to == address(0) || to == address(this)) revert ZeroAddress();
        Unbond memory u = stakeUnbondOf[msg.sender];
        if (u.amount == 0) revert NoUnbond();
        if (block.timestamp < u.unlockTime) revert UnbondLocked();
        delete stakeUnbondOf[msg.sender];
        totalStakeUnbonding -= u.amount;
        _push(to, u.amount);
        emit StakeWithdrawn(msg.sender, to, u.amount);
    }

    // ------------------------------------------------------------------ mandate state
    /// @notice The mandate owner publishes the current keystore epoch, revocation flag and valid ASP root.
    function publishMandateState(bytes32 mandateId, uint64 epoch, bool revoked, bytes32 aspRoot) external {
        MandateState storage s = mandateState[mandateId];
        if (s.exists && s.owner != msg.sender) revert NotMandateOwner();
        if (s.exists && epoch < s.epoch) revert EpochWentBackwards();
        if (!s.exists) {
            s.exists = true;
            s.owner = msg.sender;
        }
        s.epoch = epoch;
        if (revoked && !s.revoked) {
            s.revoked = true;
            s.revokedAtEpoch = epoch;
        }
        s.aspRoot = aspRoot;
        uint64 v = stateVersion[mandateId] + 1;
        stateVersion[mandateId] = v;
        stateAt[mandateId][v] =
            StateSnapshot({epoch: epoch, revoked: s.revoked, aspRoot: aspRoot, publishedAt: uint64(block.timestamp)});
        emit MandateStatePublished(mandateId, msg.sender, epoch, s.revoked, aspRoot);
    }

    // ------------------------------------------------------------------ attestations
    function attestationDigest(
        address operator,
        Role role,
        bytes32 mandateId,
        uint64 epoch,
        bytes32 aspRoot,
        bytes32 paymentRef,
        uint64 stateVersion_,
        uint64 relayedAt
    ) public view returns (bytes32) {
        bytes32 domain = keccak256(abi.encode(DOMAIN_TYPEHASH, keccak256("EphMandateGuardBond"), keccak256("1"), block.chainid, address(this)));
        bytes32 structHash = keccak256(
            abi.encode(
                ATTESTATION_TYPEHASH, operator, uint8(role), mandateId, epoch, aspRoot, paymentRef, stateVersion_, relayedAt
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    /// @notice Records an operator-signed relay attestation so it can be challenged later.
    /// @param stateVersion_ the mandate state version the operator relied on (0 if none).
    /// @param relayedAt operator-signed relay time; must not be in the future.
    function attestRelay(
        address operator,
        Role role,
        bytes32 mandateId,
        uint64 epoch,
        bytes32 aspRoot,
        bytes32 paymentRef,
        uint64 stateVersion_,
        uint64 relayedAt,
        bytes calldata signature
    ) external returns (bytes32 attestationId) {
        if (relayedAt > block.timestamp) revert BadParameter();
        bytes32 digest =
            attestationDigest(operator, role, mandateId, epoch, aspRoot, paymentRef, stateVersion_, relayedAt);
        if (_recover(digest, signature) != operator) revert BadSignature();
        attestationId = keccak256(abi.encode(digest));
        if (attestations[attestationId].exists) revert AlreadyChallenged();
        attestations[attestationId] = Attestation({
            operator: operator,
            role: role,
            mandateId: mandateId,
            epoch: epoch,
            aspRoot: aspRoot,
            paymentRef: paymentRef,
            challenged: false,
            exists: true
        });
        attestationContext[attestationId] = AttestationContext({stateVersion: stateVersion_, relayedAt: relayedAt});
        emit RelayAttested(attestationId, operator, role, mandateId, epoch, aspRoot);
    }

    /// @notice Permissionless challenge against the signed state version and the latest version.
    function challengeAttestation(bytes32 attestationId) external nonReentrant {
        _challenge(attestationId, stateVersion[attestations[attestationId].mandateId]);
    }

    /// @notice Permissionless challenge against the signed state version and a chosen later version.
    function challengeAttestation(bytes32 attestationId, uint64 laterVersion) external nonReentrant {
        _challenge(attestationId, laterVersion);
    }

    /// @dev Fault if (1) the version the operator signed already forbids the payment, or (2) a later
    ///      version that forbids it was published at least STATE_GRACE before the signed relay time.
    ///      A revoked state accepts no payment in any epoch.
    function _challenge(bytes32 attestationId, uint64 laterVersion) internal {
        Attestation storage a = attestations[attestationId];
        if (!a.exists) revert UnknownAttestation();
        if (a.challenged) revert AlreadyChallenged();
        MandateState storage s = mandateState[a.mandateId];
        if (!s.exists) revert UnknownMandate();
        AttestationContext memory c = attestationContext[attestationId];

        bytes32 reason;
        if (c.stateVersion != 0) {
            StateSnapshot memory named = stateAt[a.mandateId][c.stateVersion];
            if (named.publishedAt != 0 && named.publishedAt <= c.relayedAt) reason = _forbids(named, a);
        }
        if (reason == bytes32(0) && laterVersion > c.stateVersion && laterVersion <= stateVersion[a.mandateId]) {
            StateSnapshot memory later = stateAt[a.mandateId][laterVersion];
            if (uint256(later.publishedAt) + STATE_GRACE <= c.relayedAt) reason = _forbids(later, a);
        }
        if (reason == bytes32(0)) revert NoFault();
        a.challenged = true;
        _slash(a.role, a.operator, msg.sender, attestationId, reason, msg.sender == s.owner);
    }

    function _forbids(StateSnapshot memory st, Attestation storage a) internal view returns (bytes32) {
        if (st.revoked || a.epoch != st.epoch) return REASON_REVOKED_EPOCH;
        if (a.aspRoot != st.aspRoot) return REASON_INVALID_ASP;
        return bytes32(0);
    }

    /// @notice Slasher-attested fault path for faults proven off-chain (kept for the dispute process).
    function slashBySlasher(Role role, address operator, address challenger, bytes32 reason) external nonReentrant {
        if (msg.sender != SLASHER) revert NotSlasher();
        if (challenger == address(0)) revert ZeroAddress();
        _slash(role, operator, challenger, bytes32(0), reason, false);
    }

    function _slash(
        Role role,
        address operator,
        address challenger,
        bytes32 attestationId,
        bytes32 reason,
        bool challengerShareToInsurance
    ) internal {
        _settle(operator);
        uint256 bonded = bondOf[role][operator];
        uint256 unbonding = unbondOf[role][operator].amount;
        uint256 total = bonded + unbonding;
        uint256 amount = (total * SLASH_BPS) / BPS;
        if (amount == 0) revert ZeroAmount();

        // take from active bond first, then from unbonding
        uint256 fromBond = amount > bonded ? bonded : amount;
        uint256 fromUnbonding = amount - fromBond;
        if (fromBond != 0) {
            bondOf[role][operator] = bonded - fromBond;
            totalBonded -= fromBond;
            totalRewardWeight -= fromBond;
        }
        if (fromUnbonding != 0) {
            unbondOf[role][operator].amount = unbonding - fromUnbonding;
            totalUnbonding -= fromUnbonding;
        }
        uint256 toChallenger = challengerShareToInsurance ? 0 : (amount * SLASH_CHALLENGER_BPS) / BPS;
        uint256 toInsurance = amount - toChallenger;
        insuranceReserve += toInsurance;
        totalSlashed += amount;
        if (toChallenger != 0) {
            pendingWithdrawal[challenger] += toChallenger;
            pendingWithdrawals += toChallenger;
        }
        _updateDebt(operator);
        emit OperatorSlashed(attestationId, operator, role, challenger, amount, reason);
    }

    // ------------------------------------------------------------------ fees
    /// @notice Pays the protocol fee for one mandate operation served by `operator`.
    ///         Holders with remaining priority quota pay no fee for this operation.
    function payMandateFee(Role role, address operator, address holder) external nonReentrant {
        if (bondOf[role][operator] < MIN_BOND) revert BelowMinBond();
        if (holder != msg.sender) revert NotHolder();
        bool useQuota = quotaRemaining(holder) > 0;
        if (useQuota) {
            if (block.timestamp >= quotaPeriodStart[holder] + QUOTA_PERIOD) {
                quotaPeriodStart[holder] = block.timestamp;
                quotaUsed[holder] = 0;
            }
            quotaUsed[holder] += 1;
            emit FeePaid(holder, operator, role, 0, 0, 0, 0, true);
            return;
        }
        uint256 fee = PROTOCOL_FEE;
        _pull(msg.sender, fee);
        uint256 operatorShare = (fee * OPERATOR_FEE_BPS) / BPS;
        uint256 insuranceShare = (fee * INSURANCE_FEE_BPS) / BPS;
        uint256 stakerShare = fee - operatorShare - insuranceShare;
        operatorRewards[role][operator] += operatorShare;
        operatorRewardsTotal += operatorShare;
        insuranceReserve += insuranceShare;
        _distributeToStakers(stakerShare);
        totalFees += fee;
        emit FeePaid(holder, operator, role, fee, operatorShare, stakerShare, insuranceShare, false);
    }

    function _distributeToStakers(uint256 amount) internal {
        if (totalRewardWeight == 0) {
            // no stakers yet: the staker slice is held in the insurance reserve until weight exists
            insuranceReserve += amount;
            return;
        }
        stakingRewardVault += amount;
        accRewardPerWeight += (amount * ACC) / totalRewardWeight;
    }

    // ------------------------------------------------------------------ rewards and withdrawals
    function _weight(address account) internal view returns (uint256) {
        return stakeOf[account] + bondOf[Role.PolicyProver][account] + bondOf[Role.MandateRelayer][account];
    }

    function _settle(address account) internal {
        uint256 pending = (_weight(account) * accRewardPerWeight) / ACC;
        uint256 debt = rewardDebt[account];
        if (pending > debt) accruedRewards[account] += pending - debt;
    }

    function _updateDebt(address account) internal {
        rewardDebt[account] = (_weight(account) * accRewardPerWeight) / ACC;
    }

    function claimRewards(address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0) || to == address(this)) revert ZeroAddress();
        _settle(msg.sender);
        amount = accruedRewards[msg.sender];
        if (amount == 0) revert NothingToClaim();
        accruedRewards[msg.sender] = 0;
        stakingRewardVault -= amount;
        _updateDebt(msg.sender);
        _push(to, amount);
        emit RewardsClaimed(msg.sender, to, amount);
    }

    function claimOperatorRewards(Role role, address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0) || to == address(this)) revert ZeroAddress();
        amount = operatorRewards[role][msg.sender];
        if (amount == 0) revert NothingToClaim();
        operatorRewards[role][msg.sender] = 0;
        operatorRewardsTotal -= amount;
        _push(to, amount);
        emit RewardsClaimed(msg.sender, to, amount);
    }

    function withdraw(address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0) || to == address(this)) revert ZeroAddress();
        amount = pendingWithdrawal[msg.sender];
        if (amount == 0) revert NothingToClaim();
        pendingWithdrawal[msg.sender] = 0;
        pendingWithdrawals -= amount;
        _push(to, amount);
        emit Withdrawn(msg.sender, to, amount);
    }

    function payInsurance(address victim, uint256 amount) external nonReentrant {
        if (msg.sender != RESERVE_MANAGER) revert NotReserveManager();
        if (victim == address(0) || victim == address(this)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (amount > insuranceReserve) revert InsufficientReserve();
        insuranceReserve -= amount;
        totalInsurancePaid += amount;
        _push(victim, amount);
        emit InsurancePaid(victim, amount);
    }

    function accountedBalance() public view returns (uint256) {
        return totalBonded + totalUnbonding + totalStaked + totalStakeUnbonding + operatorRewardsTotal + stakingRewardVault
            + insuranceReserve + pendingWithdrawals + accruedRewardsTotal();
    }

    /// @dev accruedRewards are part of stakingRewardVault until claimed, so they are not added twice.
    function accruedRewardsTotal() public pure returns (uint256) {
        return 0;
    }

    // ------------------------------------------------------------------ token helpers
    function _pull(address from, uint256 amount) internal {
        if (!EPH.transferFrom(from, address(this), amount)) revert TransferFailed();
    }

    function _push(address to, uint256 amount) internal {
        if (!EPH.transfer(to, amount)) revert TransferFailed();
    }

    function _recover(bytes32 digest, bytes calldata sig) internal pure returns (address) {
        if (sig.length != 65) return address(0);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := calldataload(sig.offset)
            s := calldataload(add(sig.offset, 32))
            v := byte(0, calldataload(add(sig.offset, 64)))
        }
        if (uint256(s) > HALF_N) return address(0);
        if (v < 27) v += 27;
        if (v != 27 && v != 28) return address(0);
        return ecrecover(digest, v, r, s);
    }
}
