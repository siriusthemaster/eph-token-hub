// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title EphXmssWitnessBond
/// @notice Supply-preserving witness registry for hash-based (XMSS / hypertree) stealth spending keys.
///
///         Witnesses watch leaf-index attestations of stateful hash-based keys across backups and
///         devices. Each witness must post a slashable $EPH bond. A holder asks the witness set to
///         attest a (keyId, leaf, digest) tuple; the attestation fee paid in $EPH is split
///         40% to the active witness pool, 50% to stakingRewardVault (fee yield for $EPH stakers)
///         and 10% to insuranceVault.
///
///         Equivocation: if a bonded witness signs two different digests for the same
///         (keyId, scheme, leaf) under the same chain and this contract, anyone may submit both
///         signatures. The witness bond is slashed by slashBps: 50% is credited to the reporter and
///         50% to insuranceVault (100% to insuranceVault when no reporter is given). Every slashed
///         unit stays inside the contract or is withdrawable by its credited owner, so total supply
///         is unchanged.
///
///         Holders who stake $EPH reach tiers at 2,000 / 10,000 / 100,000 $EPH and receive priority
///         witness attestations (zero-fee quota, granted once per highest tier reached) plus fee rebates.
///
///         staker yield uses a reward index with per-staker debt (claimStakerYield pays only what
///         accrued to the caller), and the witness pool is split by an equal-share index over the
///         on-chain active witness set (no caller-chosen list).
///
///         Accounting invariant: token balance of this contract equals
///           totalBonded + totalUnbonding + totalStaked + totalStakeUnbonding + activeWitnessPool
///           + stakingRewardVault + insuranceVault + totalPendingWithdrawal + totalWitnessClaimable.
interface IERC20Like {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

contract EphXmssWitnessBond {
    uint256 public constant BPS = 10_000;
    uint256 public constant WITNESS_FEE_BPS = 4_000;
    uint256 public constant STAKER_YIELD_BPS = 5_000;
    uint256 public constant INSURANCE_BPS = 1_000;
    uint256 public constant REPORTER_BPS = 5_000;

    uint256 public constant TIER1 = 2_000 ether;
    uint256 public constant TIER2 = 10_000 ether;
    uint256 public constant ACC = 1e18;

    struct Unbond {
        uint256 amount;
        uint256 unlockAt;
    }

    struct Attestation {
        bytes32 digest;
        address witness;
        uint64 recordedAt;
        bool exists;
    }

    IERC20Like public immutable token;
    uint256 public immutable minBond;
    uint256 public immutable unbondDelay;
    uint256 public immutable slashBps;

    mapping(address => uint256) public bondOf;
    mapping(address => Unbond) public unbondOf;
    mapping(address => bool) public slashedWitness;
    mapping(address => bool) public activeWitness;
    uint256 public activeWitnessCount;

    mapping(address => uint256) public witnessClaimable;

    mapping(address => uint256) public stakeOf;
    mapping(address => Unbond) public stakeUnbondOf;
    mapping(address => uint256) public priorityQuota;
    /// @notice Highest tier whose quota was already granted.
    mapping(address => uint256) public quotaTierGranted;

    /// @notice Staker reward index.
    uint256 public accYieldPerStake;
    uint256 public undistributedStakerYield;
    mapping(address => uint256) public stakerDebt;
    mapping(address => uint256) public stakerAccrued;

    /// @notice Equal-share witness index over the active set.
    uint256 public accPerWitness;
    mapping(address => uint256) public witnessDebt;

    /// keyId => scheme (0 = XMSS leaf, 1 = hypertree index) => leaf => witness => attestation
    mapping(bytes32 => mapping(uint8 => mapping(uint64 => mapping(address => Attestation)))) public attestationOf;
    /// keyId => scheme => leaf => first digest attested by any witness
    mapping(bytes32 => mapping(uint8 => mapping(uint64 => bytes32))) public firstDigestOf;
    mapping(bytes32 => uint256) public conflictsObserved;

    uint256 public totalBonded;
    uint256 public totalUnbonding;
    uint256 public totalStaked;
    uint256 public totalStakeUnbonding;
    uint256 public activeWitnessPool;
    uint256 public totalWitnessClaimable;
    uint256 public stakingRewardVault;
    uint256 public insuranceVault;
    uint256 public totalPendingWithdrawal;
    uint256 public totalFeesSettled;
    uint256 public totalSlashed;
    uint256 public totalSlashedToReporters;
    uint256 public totalSlashedToInsurance;
    uint256 private _locked = 1;
    mapping(address => uint256) public pendingWithdrawal;

    event WitnessBonded(address indexed witness, uint256 amount, uint256 bond);
    event WitnessUnbondStarted(address indexed witness, uint256 amount, uint256 unlockAt);
    event WitnessUnbondWithdrawn(address indexed witness, uint256 amount);
    event AttestationFeeSettled(
        address indexed holder, uint256 charged, uint256 toWitnesses, uint256 toStakers, uint256 toInsurance, bool priority
    );
    event LeafAttested(
        bytes32 indexed keyId, uint8 indexed scheme, uint64 indexed leaf, address witness, bytes32 digest, bool conflictsWithFirst
    );
    event WitnessSlashed(address indexed witness, address indexed reporter, uint256 slashed, uint256 toReporter, uint256 toInsurance);
    event Staked(address indexed holder, uint256 amount, uint256 tier);
    event StakeUnbondStarted(address indexed holder, uint256 amount, uint256 unlockAt);
    event StakeUnbondWithdrawn(address indexed holder, uint256 amount);
    event WitnessFeesClaimed(address indexed witness, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);
    event StakerYieldClaimed(address indexed holder, uint256 amount);

    error ZeroAmount();
    error ZeroAddress();
    error TransferFailed();
    error InsufficientBond();
    error UnbondPending();
    error NothingToWithdraw();
    error TooEarly();
    error InactiveWitness();
    error WitnessIsSlashed();
    error BadScheme();
    error BadSignature();
    error NoConflict();
    error AlreadySlashed();
    error BadSlash();
    error NothingStaked();
    error Reentrant();

    modifier nonReentrant() {
        if (_locked != 1) revert Reentrant();
        _locked = 2;
        _;
        _locked = 1;
    }

    constructor(address token_, uint256 minBond_, uint256 unbondDelay_, uint256 slashBps_) {
        if (token_ == address(0)) revert ZeroAddress();
        if (slashBps_ == 0 || slashBps_ > BPS) revert BadSlash();
        token = IERC20Like(token_);
        minBond = minBond_;
        unbondDelay = unbondDelay_;
        slashBps = slashBps_;
    }

    // ------------------------------------------------------------------ tiers

    function tierOf(address holder) public view returns (uint256) {
        uint256 s = stakeOf[holder];
        if (s >= 100_000 ether) return 3;
        if (s >= TIER2) return 2;
        if (s >= TIER1) return 1;
        return 0;
    }

    /// @notice Fee rebate in bps: tier 1 = 10%, tier 2 = 25%, tier 3 = 50%.
    function rebateBps(address holder) public view returns (uint256) {
        uint256 t = tierOf(holder);
        if (t == 3) return 5_000;
        if (t == 2) return 2_500;
        if (t == 1) return 1_000;
        return 0;
    }

    function priorityQuotaForTier(uint256 tier) public pure returns (uint256) {
        if (tier == 3) return 10;
        if (tier == 2) return 5;
        if (tier == 1) return 2;
        return 0;
    }

    // ------------------------------------------------------------------ witness bonds

    function bond(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (slashedWitness[msg.sender]) revert WitnessIsSlashed();
        _pull(msg.sender, amount);
        bondOf[msg.sender] += amount;
        totalBonded += amount;
        _refreshActive(msg.sender);
        emit WitnessBonded(msg.sender, amount, bondOf[msg.sender]);
    }

    function startUnbond(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (unbondOf[msg.sender].amount != 0) revert UnbondPending();
        if (bondOf[msg.sender] < amount) revert InsufficientBond();
        bondOf[msg.sender] -= amount;
        totalBonded -= amount;
        totalUnbonding += amount;
        unbondOf[msg.sender] = Unbond(amount, block.timestamp + unbondDelay);
        _refreshActive(msg.sender);
        emit WitnessUnbondStarted(msg.sender, amount, block.timestamp + unbondDelay);
    }

    /// @notice Unbonding collateral stays slashable until it is withdrawn.
    function withdrawUnbond() external nonReentrant {
        Unbond memory u = unbondOf[msg.sender];
        if (u.amount == 0) revert NothingToWithdraw();
        if (block.timestamp < u.unlockAt) revert TooEarly();
        delete unbondOf[msg.sender];
        totalUnbonding -= u.amount;
        _push(msg.sender, u.amount);
        emit WitnessUnbondWithdrawn(msg.sender, u.amount);
    }

    function _refreshActive(address w) internal {
        bool shouldBeActive = !slashedWitness[w] && bondOf[w] >= minBond && bondOf[w] != 0;
        if (shouldBeActive && !activeWitness[w]) {
            activeWitness[w] = true;
            activeWitnessCount += 1;
            witnessDebt[w] = accPerWitness;
        } else if (!shouldBeActive && activeWitness[w]) {
            _settleWitness(w);
            activeWitness[w] = false;
            activeWitnessCount -= 1;
        }
    }

    /// @dev Move the witness's equal share accrued while active from activeWitnessPool to witnessClaimable.
    function _settleWitness(address w) internal returns (uint256 owed) {
        if (!activeWitness[w]) return 0;
        owed = (accPerWitness - witnessDebt[w]) / ACC;
        witnessDebt[w] = accPerWitness - ((accPerWitness - witnessDebt[w]) % ACC);
        if (owed != 0) {
            activeWitnessPool -= owed;
            witnessClaimable[w] += owed;
            totalWitnessClaimable += owed;
        }
    }

    function pendingWitnessShare(address w) external view returns (uint256) {
        uint256 owed = activeWitness[w] ? (accPerWitness - witnessDebt[w]) / ACC : 0;
        return witnessClaimable[w] + owed;
    }

    // ------------------------------------------------------------------ staking

    function stake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _settleStaker(msg.sender);
        stakeOf[msg.sender] += amount;
        totalStaked += amount;
        stakerDebt[msg.sender] = (stakeOf[msg.sender] * accYieldPerStake) / ACC;
        // Yield that arrived while nobody was staked goes to the stake present now (never stranded).
        _syncUndistributed();
        uint256 now_ = tierOf(msg.sender);
        uint256 granted = quotaTierGranted[msg.sender];
        if (now_ > granted) {
            priorityQuota[msg.sender] += priorityQuotaForTier(now_) - priorityQuotaForTier(granted);
            quotaTierGranted[msg.sender] = now_;
        }
        _pull(msg.sender, amount);
        emit Staked(msg.sender, amount, now_);
    }

    function startStakeUnbond(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (stakeUnbondOf[msg.sender].amount != 0) revert UnbondPending();
        if (stakeOf[msg.sender] < amount) revert InsufficientBond();
        _settleStaker(msg.sender);
        stakeOf[msg.sender] -= amount;
        stakerDebt[msg.sender] = (stakeOf[msg.sender] * accYieldPerStake) / ACC;
        totalStaked -= amount;
        totalStakeUnbonding += amount;
        stakeUnbondOf[msg.sender] = Unbond(amount, block.timestamp + unbondDelay);
        emit StakeUnbondStarted(msg.sender, amount, block.timestamp + unbondDelay);
    }

    function withdrawStakeUnbond() external nonReentrant {
        Unbond memory u = stakeUnbondOf[msg.sender];
        if (u.amount == 0) revert NothingToWithdraw();
        if (block.timestamp < u.unlockAt) revert TooEarly();
        delete stakeUnbondOf[msg.sender];
        totalStakeUnbonding -= u.amount;
        _push(msg.sender, u.amount);
        emit StakeUnbondWithdrawn(msg.sender, u.amount);
    }

    // ------------------------------------------------------------------ attestation fees

    /// @notice Pay for a witness attestation of a leaf index. Tier priority quota makes it free.
    function payAttestationFee(uint256 fee) external nonReentrant returns (uint256 charged) {
        if (fee == 0) revert ZeroAmount();
        if (activeWitnessCount == 0) revert InactiveWitness();
        bool priority = false;
        if (priorityQuota[msg.sender] > 0) {
            priorityQuota[msg.sender] -= 1;
            charged = 0;
            priority = true;
        } else {
            charged = fee - (fee * rebateBps(msg.sender)) / BPS;
        }
        if (charged != 0) _pull(msg.sender, charged);
        uint256 toWitnesses = (charged * WITNESS_FEE_BPS) / BPS;
        uint256 toInsurance = (charged * INSURANCE_BPS) / BPS;
        uint256 toStakers = charged - toWitnesses - toInsurance;
        activeWitnessPool += toWitnesses;
        // equal share for every witness active now; floor dust stays in activeWitnessPool
        if (toWitnesses != 0) accPerWitness += (toWitnesses * ACC) / activeWitnessCount;
        _distributeToStakers(toStakers);
        insuranceVault += toInsurance;
        totalFeesSettled += charged;
        emit AttestationFeeSettled(msg.sender, charged, toWitnesses, toStakers, toInsurance, priority);
    }

    /// @notice Witness pulls its equal share of every fee paid while it was active. A witness that
    ///         left the active set keeps the share it earned before leaving.
    function claimWitnessShare() external nonReentrant returns (uint256 amount) {
        _settleWitness(msg.sender);
        amount = witnessClaimable[msg.sender];
        if (amount == 0) revert ZeroAmount();
        witnessClaimable[msg.sender] = 0;
        totalWitnessClaimable -= amount;
        _push(msg.sender, amount);
        emit WitnessFeesClaimed(msg.sender, amount);
    }

    /// @notice Settle the listed witnesses' index shares into witnessClaimable. Any caller and any list:
    ///         each witness only ever receives its own equal share.
    function distributeWitnessPool(address[] calldata witnesses) external nonReentrant returns (uint256 distributed) {
        uint256 n = witnesses.length;
        if (n == 0) revert ZeroAmount();
        for (uint256 i = 0; i < n; i++) {
            distributed += _settleWitness(witnesses[i]);
        }
    }

    /// @notice Staker claims the yield accrued to its own stake.
    function claimStakerYield() external nonReentrant returns (uint256 amount) {
        if (stakeOf[msg.sender] == 0 && stakerAccrued[msg.sender] == 0) revert NothingStaked();
        _settleStaker(msg.sender);
        amount = stakerAccrued[msg.sender];
        if (amount == 0) revert ZeroAmount();
        stakerAccrued[msg.sender] = 0;
        stakingRewardVault -= amount;
        _push(msg.sender, amount);
        emit StakerYieldClaimed(msg.sender, amount);
    }

    function pendingStakerYield(address holder) external view returns (uint256) {
        uint256 accumulated = (stakeOf[holder] * accYieldPerStake) / ACC;
        uint256 debt = stakerDebt[holder];
        return stakerAccrued[holder] + (accumulated > debt ? accumulated - debt : 0);
    }

    function _distributeToStakers(uint256 amount) internal {
        if (amount == 0) return;
        stakingRewardVault += amount;
        if (totalStaked == 0) {
            undistributedStakerYield += amount;
            return;
        }
        accYieldPerStake += (amount * ACC) / totalStaked;
    }

    function _syncUndistributed() internal {
        if (totalStaked == 0 || undistributedStakerYield == 0) return;
        uint256 pool = undistributedStakerYield;
        undistributedStakerYield = 0;
        accYieldPerStake += (pool * ACC) / totalStaked;
    }

    function _settleStaker(address holder) internal {
        uint256 accumulated = (stakeOf[holder] * accYieldPerStake) / ACC;
        uint256 debt = stakerDebt[holder];
        if (accumulated > debt) stakerAccrued[holder] += accumulated - debt;
        stakerDebt[holder] = accumulated;
    }

    // ------------------------------------------------------------------ attestations and slashing

    function attestationDigest(bytes32 keyId, uint8 scheme, uint64 leaf, bytes32 digest) public view returns (bytes32) {
        return keccak256(
            abi.encode(
                "EphXmssWitnessBond/attestation/v1", block.chainid, address(this), keyId, scheme, leaf, digest
            )
        );
    }

    /// @notice Record a witness attestation. The witness must be active and sign the attestation digest.
    function attestLeaf(bytes32 keyId, uint8 scheme, uint64 leaf, bytes32 digest, bytes calldata signature) external nonReentrant {
        if (scheme > 1) revert BadScheme();
        if (digest == bytes32(0)) revert ZeroAmount();
        if (!activeWitness[msg.sender]) revert InactiveWitness();
        if (_recover(attestationDigest(keyId, scheme, leaf, digest), signature) != msg.sender) revert BadSignature();

        Attestation storage a = attestationOf[keyId][scheme][leaf][msg.sender];
        if (a.exists) {
            // Same witness repeating its own digest is idempotent. A different digest is equivocation,
            // which is proven separately through slashEquivocation with both signatures.
            return;
        }
        a.digest = digest;
        a.witness = msg.sender;
        a.recordedAt = uint64(block.timestamp);
        a.exists = true;

        bytes32 first = firstDigestOf[keyId][scheme][leaf];
        bool conflict = false;
        if (first == bytes32(0)) {
            firstDigestOf[keyId][scheme][leaf] = digest;
        } else if (first != digest) {
            conflict = true;
            conflictsObserved[keyId] += 1;
        }
        emit LeafAttested(keyId, scheme, leaf, msg.sender, digest, conflict);
    }

    /// @notice Slash a witness that signed two distinct digests for the same (keyId, scheme, leaf).
    ///         50% of the slashed amount goes to the reporter, 50% to insuranceVault.
    function slashEquivocation(
        address witness,
        bytes32 keyId,
        uint8 scheme,
        uint64 leaf,
        bytes32 digestA,
        bytes calldata sigA,
        bytes32 digestB,
        bytes calldata sigB
    ) external nonReentrant returns (uint256 slashed) {
        if (scheme > 1) revert BadScheme();
        if (digestA == digestB || digestA == bytes32(0) || digestB == bytes32(0)) revert NoConflict();
        if (slashedWitness[witness]) revert AlreadySlashed();
        if (_recover(attestationDigest(keyId, scheme, leaf, digestA), sigA) != witness) revert BadSignature();
        if (_recover(attestationDigest(keyId, scheme, leaf, digestB), sigB) != witness) revert BadSignature();

        uint256 collateral = bondOf[witness] + unbondOf[witness].amount;
        if (collateral == 0) revert InsufficientBond();
        // a share that rounds to zero is not escalated to the whole collateral.
        slashed = (collateral * slashBps) / BPS;

        uint256 fromBond = slashed > bondOf[witness] ? bondOf[witness] : slashed;
        bondOf[witness] -= fromBond;
        totalBonded -= fromBond;
        uint256 fromUnbond = slashed - fromBond;
        if (fromUnbond != 0) {
            unbondOf[witness].amount -= fromUnbond;
            totalUnbonding -= fromUnbond;
        }

        uint256 toReporter = (slashed * REPORTER_BPS) / BPS;
        uint256 toInsurance = slashed - toReporter;
        if (toReporter != 0) {
            pendingWithdrawal[msg.sender] += toReporter;
            totalPendingWithdrawal += toReporter;
        }
        insuranceVault += toInsurance;
        totalSlashed += slashed;
        totalSlashedToReporters += toReporter;
        totalSlashedToInsurance += toInsurance;

        slashedWitness[witness] = true;
        _refreshActive(witness);
        emit WitnessSlashed(witness, msg.sender, slashed, toReporter, toInsurance);
    }

    function withdrawPending() external nonReentrant {
        uint256 amount = pendingWithdrawal[msg.sender];
        if (amount == 0) revert NothingToWithdraw();
        pendingWithdrawal[msg.sender] = 0;
        totalPendingWithdrawal -= amount;
        _push(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function accounted() public view returns (uint256) {
        return totalBonded + totalUnbonding + totalStaked + totalStakeUnbonding + activeWitnessPool + stakingRewardVault
            + insuranceVault + totalPendingWithdrawal + totalWitnessClaimable;
    }

    // ------------------------------------------------------------------ token helpers

    /// @dev The configured token is the fixed $EPH ERC-20, which has no transfer fee and no callbacks.
    function _pull(address from, uint256 amount) internal {
        if (!token.transferFrom(from, address(this), amount)) revert TransferFailed();
    }

    function _push(address to, uint256 amount) internal {
        if (!token.transfer(to, amount)) revert TransferFailed();
    }

    function _recover(bytes32 digest, bytes calldata sig) internal pure returns (address) {
        if (sig.length != 65) return address(0);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(sig.offset)
            s := calldataload(add(sig.offset, 32))
            v := byte(0, calldataload(add(sig.offset, 64)))
        }
        if (v < 27) v += 27;
        if (v != 27 && v != 28) return address(0);
        if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) return address(0);
        return ecrecover(digest, v, r, s);
    }
}
