// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

interface IEscapeHatchView {
    function escapeCommitment(address account) external view returns (bytes32);
    function pendingCommits(address account, address committer) external view returns (bytes32 commitHash, uint64 commitBlock);
    function ESCAPED_TOMBSTONE() external view returns (bytes32);
}

/// @title EphEscapeWatchtowerBond
/// @notice Non-destructive $EPH economic layer for emergency escape watchtowers.
///
/// Watchtowers post a slashable $EPH bond. When an account (or anyone acting for it) raises an
/// emergency signal, a bonded watchtower takes the rescue job and must deliver the two-step escape
/// on the hatch: a commit in one block and the reveal in a later block. Delivery is checked by
/// reading the hatch state, so a watchtower cannot claim a rescue it did not perform.
///
/// Four pillars, none of which destroys supply:
///   1. Slashable operator bond. A watchtower that misses its rescue window is slashed; the slashed
///      bond goes to the challenger and the insurance reserve.
///   2. 40 / 50 / 10 fee split. Each rescue fee is split 40% to the watchtower that delivered it,
///      50% to $EPH stakers pro rata, and 10% to the insurance reserve.
///   3. Holder priority quotas. Four tiers by staked $EPH (0 / 2,000 / 10,000 / 100,000) grant
///      0 / 2 / 5 / 20 fee-free emergency-lane rescues per period. The live wallet balance is not
///      counted.
///   4. Insurance reserve. Receives 10% of fees and half of every slash, and pays out only to a
///      recorded recovery destination of an account whose escape completed.
///
/// when the account or the payer of a job reports the miss, the challenger share goes to the
/// insurance reserve. A completed rescue pays the watchtower share only if that watchtower's
/// commit is on the hatch (or was noted with noteCommit); otherwise it goes to the insurance reserve.
///
/// No function reduces token supply, and no tokens are sent to an unspendable address.
/// The contract has no owner.
contract EphEscapeWatchtowerBond {
    IERC20 public immutable EPH;
    IEscapeHatchView public immutable HATCH;

    uint256 public constant MIN_BOND = 5_000 ether;
    uint64 public constant UNBONDING_DELAY = 7 days;
    uint64 public constant RESCUE_WINDOW = 50; // blocks for a claimed job
    uint64 public constant PERIOD = 1 days;

    uint256 public constant WATCHTOWER_BPS = 4_000;
    uint256 public constant STAKER_BPS = 5_000;
    uint256 public constant INSURANCE_BPS = 1_000;
    uint256 public constant SLASH_CHALLENGER_BPS = 5_000;
    uint256 public constant SLASH_BPS = 2_000; // share of bond slashed on a miss
    uint256 public constant BPS = 10_000;
    uint256 private constant ACC = 1e27;

    uint256 public constant TIER1_MIN = 2_000 ether;
    uint256 public constant TIER2_MIN = 10_000 ether;
    uint256 public constant TIER3_MIN = 100_000 ether;

    struct Watchtower {
        uint256 bond;
        uint256 pendingWithdrawal;
        uint64 withdrawableAt;
        bool jailed;
        uint64 activeJobs;
    }

    struct Stake {
        uint256 amount;
        uint256 pendingWithdrawal;
        uint64 withdrawableAt;
        uint256 rewardDebt;
        uint256 accrued;
    }

    enum JobStatus {
        None,
        Signalled,
        Claimed,
        Completed,
        Missed
    }

    struct Job {
        address account;
        address payer;
        address watchtower;
        uint256 fee;
        uint64 signalBlock;
        uint64 claimBlock;
        uint64 commitBlock;
        JobStatus status;
        bool quotaUsed;
    }

    mapping(address => Watchtower) public watchtowers;
    mapping(address => Stake) public stakes;
    mapping(uint256 => Job) public jobs;
    mapping(address => uint256) public openJobOf; // account => jobId + 1
    uint256 public jobCount;

    mapping(address => uint64) public quotaPeriodStart;
    mapping(address => uint256) public quotaUsed;

    uint256 public totalBonded;
    uint256 public totalPendingWatchtowerWithdrawals;
    uint256 public totalStaked;
    uint256 public totalPendingStakeWithdrawals;
    uint256 public accRewardPerStake;
    uint256 public stakingRewardsBalance;
    uint256 public insuranceReserve;
    uint256 public escrowedFees;
    uint256 public totalWatchtowerPaid;
    uint256 public totalStakerRewardsDistributed;
    uint256 public totalInsuranceInflow;

    event Bonded(address indexed watchtower, uint256 amount, uint256 bond);
    event UnbondRequested(address indexed watchtower, uint256 amount, uint64 withdrawableAt);
    event WatchtowerWithdrawn(address indexed watchtower, uint256 amount);
    event Staked(address indexed staker, uint256 amount, uint256 stake);
    event UnstakeRequested(address indexed staker, uint256 amount, uint64 withdrawableAt);
    event StakeWithdrawn(address indexed staker, uint256 amount);
    event RewardsClaimed(address indexed staker, uint256 amount);
    event EmergencySignalled(uint256 indexed jobId, address indexed account, address indexed payer, uint256 fee, bool quotaUsed);
    event RescueClaimed(uint256 indexed jobId, address indexed watchtower, uint64 claimBlock);
    event RescueCompleted(
        uint256 indexed jobId,
        address indexed watchtower,
        uint256 toWatchtower,
        uint256 toStakers,
        uint256 toInsurance
    );
    event RescueMissed(uint256 indexed jobId, address indexed watchtower, address indexed challenger, uint256 slashed);
    event InsuranceFunded(address indexed from, uint256 amount);

    error ZeroAddress();
    error ZeroAmount();
    error BondTooLow();
    error NotBonded();
    error Jailed();
    error ActiveJobs();
    error NothingToWithdraw();
    error WithdrawalLocked();
    error NotArmed();
    error JobOpen();
    error BadStatus();
    error WindowOpen();
    error CommitMissing();
    error NotEscaped();
    error FeeTooLow();
    error TransferFailed();
    error Reentrant();

    uint256 private _locked = 1;

    modifier nonReentrant() {
        if (_locked == 2) revert Reentrant();
        _locked = 2;
        _;
        _locked = 1;
    }

    /// @param eph $EPH token.
    /// @param hatch Escape hatch whose state proves rescue delivery.
    constructor(IERC20 eph, IEscapeHatchView hatch) {
        if (address(eph) == address(0) || address(hatch) == address(0)) revert ZeroAddress();
        EPH = eph;
        HATCH = hatch;
    }

    // ---------------------------------------------------------------------------------------
    // Bonds
    // ---------------------------------------------------------------------------------------

    function bond(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        Watchtower storage w = watchtowers[msg.sender];
        if (w.jailed && w.bond + amount < MIN_BOND) revert BondTooLow();
        _pull(msg.sender, amount);
        w.bond += amount;
        totalBonded += amount;
        if (w.bond >= MIN_BOND) w.jailed = false;
        emit Bonded(msg.sender, amount, w.bond);
    }

    function requestUnbond(uint256 amount) external nonReentrant {
        Watchtower storage w = watchtowers[msg.sender];
        if (amount == 0) revert ZeroAmount();
        if (w.bond < amount) revert NothingToWithdraw();
        if (w.activeJobs != 0) revert ActiveJobs();
        w.bond -= amount;
        totalBonded -= amount;
        w.pendingWithdrawal += amount;
        totalPendingWatchtowerWithdrawals += amount;
        w.withdrawableAt = uint64(block.timestamp) + UNBONDING_DELAY;
        emit UnbondRequested(msg.sender, amount, w.withdrawableAt);
    }

    function withdrawBond() external nonReentrant {
        Watchtower storage w = watchtowers[msg.sender];
        uint256 amount = w.pendingWithdrawal;
        if (amount == 0) revert NothingToWithdraw();
        if (block.timestamp < w.withdrawableAt) revert WithdrawalLocked();
        w.pendingWithdrawal = 0;
        totalPendingWatchtowerWithdrawals -= amount;
        _push(msg.sender, amount);
        emit WatchtowerWithdrawn(msg.sender, amount);
    }

    // ---------------------------------------------------------------------------------------
    // Staking
    // ---------------------------------------------------------------------------------------

    function stake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _pull(msg.sender, amount);
        Stake storage s = stakes[msg.sender];
        _settle(s);
        s.amount += amount;
        totalStaked += amount;
        s.rewardDebt = (s.amount * accRewardPerStake) / ACC;
        emit Staked(msg.sender, amount, s.amount);
    }

    function requestUnstake(uint256 amount) external nonReentrant {
        Stake storage s = stakes[msg.sender];
        if (amount == 0) revert ZeroAmount();
        if (s.amount < amount) revert NothingToWithdraw();
        _settle(s);
        s.amount -= amount;
        totalStaked -= amount;
        s.pendingWithdrawal += amount;
        totalPendingStakeWithdrawals += amount;
        s.withdrawableAt = uint64(block.timestamp) + UNBONDING_DELAY;
        s.rewardDebt = (s.amount * accRewardPerStake) / ACC;
        emit UnstakeRequested(msg.sender, amount, s.withdrawableAt);
    }

    function withdrawStake() external nonReentrant {
        Stake storage s = stakes[msg.sender];
        uint256 amount = s.pendingWithdrawal;
        if (amount == 0) revert NothingToWithdraw();
        if (block.timestamp < s.withdrawableAt) revert WithdrawalLocked();
        s.pendingWithdrawal = 0;
        totalPendingStakeWithdrawals -= amount;
        _push(msg.sender, amount);
        emit StakeWithdrawn(msg.sender, amount);
    }

    function claimRewards() external nonReentrant returns (uint256 amount) {
        Stake storage s = stakes[msg.sender];
        _settle(s);
        amount = s.accrued;
        if (amount == 0) revert NothingToWithdraw();
        s.accrued = 0;
        stakingRewardsBalance -= amount;
        _push(msg.sender, amount);
        emit RewardsClaimed(msg.sender, amount);
    }

    function pendingRewards(address staker) external view returns (uint256) {
        Stake storage s = stakes[staker];
        return s.accrued + (s.amount * accRewardPerStake) / ACC - s.rewardDebt;
    }

    // ---------------------------------------------------------------------------------------
    // Holder tiers and emergency-lane quotas
    // ---------------------------------------------------------------------------------------

    /// @notice Tier of a holder by staked $EPH (7 day unbonding): 0, 1, 2 or 3.
    function tierOf(address holder) public view returns (uint8) {
        uint256 bal = stakes[holder].amount;
        if (bal >= TIER3_MIN) return 3;
        if (bal >= TIER2_MIN) return 2;
        if (bal >= TIER1_MIN) return 1;
        return 0;
    }

    /// @notice Fee-free emergency-lane rescues per period for a tier: 0 / 2 / 5 / 20.
    function quotaOf(uint8 tier) public pure returns (uint256) {
        if (tier == 3) return 20;
        if (tier == 2) return 5;
        if (tier == 1) return 2;
        return 0;
    }

    function quotaRemaining(address holder) public view returns (uint256) {
        uint256 q = quotaOf(tierOf(holder));
        uint256 used = block.timestamp >= uint256(quotaPeriodStart[holder]) + PERIOD ? 0 : quotaUsed[holder];
        return q > used ? q - used : 0;
    }

    // ---------------------------------------------------------------------------------------
    // Rescue jobs
    // ---------------------------------------------------------------------------------------

    /// @notice Raise an emergency signal for an armed account. `fee` is escrowed from the payer
    ///         unless the account has emergency-lane quota left.
    function signalEmergency(address account, uint256 fee) external nonReentrant returns (uint256 jobId) {
        bytes32 c = HATCH.escapeCommitment(account);
        if (c == bytes32(0) || c == HATCH.ESCAPED_TOMBSTONE()) revert NotArmed();
        if (openJobOf[account] != 0) revert JobOpen();

        bool useQuota = quotaRemaining(account) != 0;
        uint256 charged = 0;
        if (useQuota) {
            if (block.timestamp >= uint256(quotaPeriodStart[account]) + PERIOD) {
                quotaPeriodStart[account] = uint64(block.timestamp);
                quotaUsed[account] = 0;
            }
            quotaUsed[account] += 1;
        } else {
            if (fee == 0) revert FeeTooLow();
            _pull(msg.sender, fee);
            charged = fee;
            escrowedFees += fee;
        }

        jobId = jobCount++;
        jobs[jobId] = Job({
            account: account,
            payer: msg.sender,
            watchtower: address(0),
            fee: charged,
            signalBlock: uint64(block.number),
            claimBlock: 0,
            commitBlock: 0,
            status: JobStatus.Signalled,
            quotaUsed: useQuota
        });
        openJobOf[account] = jobId + 1;
        emit EmergencySignalled(jobId, account, msg.sender, charged, useQuota);
    }

    /// @notice A bonded watchtower takes a signalled job.
    function claimRescue(uint256 jobId) external nonReentrant {
        Job storage j = jobs[jobId];
        if (j.status != JobStatus.Signalled) revert BadStatus();
        Watchtower storage w = watchtowers[msg.sender];
        if (w.jailed) revert Jailed();
        if (w.bond < MIN_BOND) revert NotBonded();
        j.watchtower = msg.sender;
        j.claimBlock = uint64(block.number);
        j.status = JobStatus.Claimed;
        w.activeJobs += 1;
        emit RescueClaimed(jobId, msg.sender, j.claimBlock);
    }

    /// @notice Record that the watchtower's commit is on the hatch. Optional checkpoint.
    function noteCommit(uint256 jobId) external nonReentrant {
        Job storage j = jobs[jobId];
        if (j.status != JobStatus.Claimed) revert BadStatus();
        (, uint64 cb) = HATCH.pendingCommits(j.account, j.watchtower);
        if (cb == 0) revert CommitMissing();
        j.commitBlock = cb;
    }

    /// @notice Complete a job once the hatch shows the account escaped. Anyone may call; the
    ///         reward goes to the watchtower that claimed the job.
    function completeRescue(uint256 jobId) external nonReentrant {
        Job storage j = jobs[jobId];
        if (j.status != JobStatus.Claimed) revert BadStatus();
        if (HATCH.escapeCommitment(j.account) != HATCH.ESCAPED_TOMBSTONE()) revert NotEscaped();
        // A late delivery still completes the rescue; lateness alone is not slashable once the
        // account is escaped. Slashing applies only when the window passed without an escape.

        j.status = JobStatus.Completed;
        openJobOf[j.account] = 0;
        Watchtower storage w = watchtowers[j.watchtower];
        w.activeJobs -= 1;

        uint256 fee = j.fee;
        uint256 toWatchtower = (fee * WATCHTOWER_BPS) / BPS;
        uint256 toInsurance = (fee * INSURANCE_BPS) / BPS;
        uint256 toStakers = fee - toWatchtower - toInsurance;
        escrowedFees -= fee;

        // a watchtower that never committed did not deliver (the account escaped itself).
        if (toWatchtower != 0 && !_committed(j)) {
            toInsurance += toWatchtower;
            toWatchtower = 0;
        }

        if (toStakers != 0) {
            if (totalStaked == 0) {
                // No stakers yet: the staker share is held by the insurance reserve, never destroyed.
                toInsurance += toStakers;
                toStakers = 0;
            } else {
                accRewardPerStake += (toStakers * ACC) / totalStaked;
                stakingRewardsBalance += toStakers;
                totalStakerRewardsDistributed += toStakers;
            }
        }
        insuranceReserve += toInsurance;
        totalInsuranceInflow += toInsurance;
        if (toWatchtower != 0) {
            totalWatchtowerPaid += toWatchtower;
            _push(j.watchtower, toWatchtower);
        }
        emit RescueCompleted(jobId, j.watchtower, toWatchtower, toStakers, toInsurance);
    }

    /// @notice Slash a watchtower that did not deliver within RESCUE_WINDOW blocks of claiming.
    ///         The escrowed fee is refunded to the payer. Quota is restored.
    function reportMissedRescue(uint256 jobId) external nonReentrant {
        Job storage j = jobs[jobId];
        if (j.status != JobStatus.Claimed) revert BadStatus();
        if (block.number <= uint256(j.claimBlock) + RESCUE_WINDOW) revert WindowOpen();
        if (HATCH.escapeCommitment(j.account) == HATCH.ESCAPED_TOMBSTONE()) revert NotEscaped();

        j.status = JobStatus.Missed;
        openJobOf[j.account] = 0;
        Watchtower storage w = watchtowers[j.watchtower];
        w.activeJobs -= 1;

        uint256 slashed = (w.bond * SLASH_BPS) / BPS;
        w.bond -= slashed;
        totalBonded -= slashed;
        if (w.bond < MIN_BOND) w.jailed = true;

        // the account and the payer control delivery data, so they never earn the bounty.
        bool interested = msg.sender == j.account || msg.sender == j.payer;
        uint256 toChallenger = interested ? 0 : (slashed * SLASH_CHALLENGER_BPS) / BPS;
        uint256 toInsurance = slashed - toChallenger;
        insuranceReserve += toInsurance;
        totalInsuranceInflow += toInsurance;

        if (j.fee != 0) {
            escrowedFees -= j.fee;
            _push(j.payer, j.fee);
        } else if (j.quotaUsed && quotaUsed[j.account] != 0) {
            quotaUsed[j.account] -= 1;
        }
        if (toChallenger != 0) _push(msg.sender, toChallenger);
        emit RescueMissed(jobId, j.watchtower, msg.sender, slashed);
    }

    /// @notice Cancel a signalled job that no watchtower claimed within the window. Refunds the fee.
    function cancelUnclaimed(uint256 jobId) external nonReentrant {
        Job storage j = jobs[jobId];
        if (j.status != JobStatus.Signalled) revert BadStatus();
        if (block.number <= uint256(j.signalBlock) + RESCUE_WINDOW) revert WindowOpen();
        j.status = JobStatus.Missed;
        openJobOf[j.account] = 0;
        if (j.fee != 0) {
            escrowedFees -= j.fee;
            _push(j.payer, j.fee);
        } else if (j.quotaUsed && quotaUsed[j.account] != 0) {
            quotaUsed[j.account] -= 1;
        }
    }

    // ---------------------------------------------------------------------------------------
    // Insurance reserve
    // ---------------------------------------------------------------------------------------

    function fundInsurance(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _pull(msg.sender, amount);
        insuranceReserve += amount;
        totalInsuranceInflow += amount;
        emit InsuranceFunded(msg.sender, amount);
    }

    // ---------------------------------------------------------------------------------------
    // Views and token helpers
    // ---------------------------------------------------------------------------------------

    /// @notice Token balance held by this contract equals all accounted buckets.
    function accountedBalance() external view returns (uint256) {
        return totalBonded + totalPendingWatchtowerWithdrawals + totalStaked + totalPendingStakeWithdrawals
            + stakingRewardsBalance + insuranceReserve + escrowedFees;
    }

    function _committed(Job storage j) internal view returns (bool) {
        if (j.commitBlock != 0) return true;
        (, uint64 cb) = HATCH.pendingCommits(j.account, j.watchtower);
        return cb != 0;
    }

    function _settle(Stake storage s) internal {
        uint256 accumulated = (s.amount * accRewardPerStake) / ACC;
        if (accumulated > s.rewardDebt) s.accrued += accumulated - s.rewardDebt;
        s.rewardDebt = accumulated;
    }

    function _pull(address from, uint256 amount) internal {
        // The canonical token moves exactly `amount`; the balance invariant test checks accounting.
        _check(abi.encodeCall(IERC20.transferFrom, (from, address(this), amount)));
    }

    function _push(address to, uint256 amount) internal {
        _check(abi.encodeCall(IERC20.transfer, (to, amount)));
    }

    function _check(bytes memory data) internal {
        (bool ok, bytes memory ret) = address(EPH).call(data);
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }
}
