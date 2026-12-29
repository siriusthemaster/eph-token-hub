// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IERC20 {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/// @title EphLeanPcsAggregatorBond
/// @notice Supply-preserving $EPH economic layer for leanPCS proof aggregators and gas-note batchers.
/// @dev Four pillars, none of which reduces $EPH supply:
///      1. Slashable operator bond: aggregators and batchers lock $EPH; proven misbehavior
///         (invalid aggregate accepted, omitted committed batch while capacity remained, or a
///         gas-note batch settled with a mismatched proof reference) moves part of the bond into
///         the protocol-owned insurance reserve.
///      2. 40/50/10 fee split: every aggregation fee is routed 40% to the staker yield vault,
///         50% to the serving operator, 10% to the insurance reserve.
///      3. Holder priority quotas: a 4-tier oracle keyed by 0 / 2,000 / 10,000 / 100,000 $EPH
///         held in stake, bond or unbonding bond (never the live wallet balance) grants per-period
///         priority aggregation slots and fee discounts.
///      4. Insurance reserve: slashed collateral and the reserve slice accumulate in a
///         protocol-owned reserve that can compensate harmed users.
///      Every token movement is a transfer between accounted buckets held by this contract.
///      slash is restricted to the immutable SLASHER (the deployer in this reference, like
///      RESERVE_ADMIN; a production deployment points it at a fault-proof verifier).
contract EphLeanPcsAggregatorBond {
    address public constant EPH = 0xc1A5D2A623C44408553Fe720570530e1710b9F46;
    uint256 public constant BPS = 10_000;
    uint256 public constant STAKER_FEE_BPS = 4_000;
    uint256 public constant OPERATOR_FEE_BPS = 5_000;
    uint256 public constant INSURANCE_RESERVE_BPS = 1_000;

    uint256 public constant MIN_BOND = 1_000 ether;
    uint256 public constant SLASH_BPS = 2_500;
    uint256 public constant UNBOND_DELAY = 3 days;
    uint256 public constant STAKE_LOCK = 1 days;
    uint256 public constant QUOTA_PERIOD = 1 days;
    uint256 public constant ACC = 1e18;

    // 4-tier holder priority aggregation quota oracle thresholds.
    uint256 public constant TIER1_HOLDING = 2_000 ether;
    uint256 public constant TIER2_HOLDING = 10_000 ether;
    uint256 public constant TIER3_HOLDING = 100_000 ether;

    enum Role {
        None,
        Aggregator,
        GasNoteBatcher
    }

    struct Operator {
        uint256 bond;
        uint256 feesAccrued;
        uint256 unbonding;
        uint256 unbondReadyAt;
        Role role;
        bool active;
    }

    mapping(address => Operator) public operators;
    mapping(bytes32 => bool) public slashedEvidence;

    mapping(address => uint256) public stakeOf;
    mapping(address => uint256) public stakeUnlockAt;
    mapping(address => uint256) public rewardDebt;
    mapping(address => uint256) public accruedStakingRewards;
    /// @notice Priority quota bookkeeping: period index + 1 of the last use, and uses in that period.
    mapping(address => uint256) public quotaPeriodOf;
    mapping(address => uint256) public quotaUsedInPeriod;

    uint256 public totalBonded;
    uint256 public totalUnbonding;
    uint256 public totalStaked;
    uint256 public totalOperatorFeesAccrued;
    uint256 public totalRewardWeight;
    uint256 public accRewardPerWeight;
    uint256 public undistributedYield;
    /// @notice $EPH fee yield reserved for stakers and bonded operators, including rounding remainder.
    uint256 public stakingRewardVault;
    /// @notice Protocol-owned insurance reserve: reserve slice of fees plus slashed collateral.
    uint256 public insuranceReserve;
    uint256 public totalSlashed;
    uint256 public totalFeesRouted;
    uint256 public totalCompensated;

    error NotActiveOperator();
    error BondTooSmall();
    error BadRole();
    error TransferFailed();
    error AlreadySlashed();
    error InvalidEvidence();
    error NothingToWithdraw();
    error ZeroAmount();
    error StakeLocked();
    error InsufficientStake();
    error BadRecipient();
    error UnbondPending();
    error UnbondNotReady();
    error NoUnbond();
    error CompensationExceedsReserve();
    error Reentrant();
    error NotSlasher();

    event OperatorRegistered(address indexed operator, Role role, uint256 bond);
    event UnbondStarted(address indexed operator, uint256 amount, uint256 readyAt);
    event UnbondCompleted(address indexed operator, uint256 amount);
    event Staked(address indexed account, uint256 amount, uint256 stake);
    event Unstaked(address indexed account, uint256 amount, uint256 stake);
    event FeeRouted(
        address indexed operator,
        address indexed payer,
        uint256 quotedFee,
        uint256 chargedFee,
        uint256 stakerShare,
        uint256 operatorShare,
        uint256 insuranceShare
    );
    event Slashed(address indexed operator, bytes32 indexed evidenceId, uint256 amount);
    event StakingRewardClaimed(address indexed account, uint256 amount);
    event QuotaGranted(address indexed account, uint8 tier, uint256 quota);
    event InsurancePaid(address indexed recipient, uint256 amount);

    uint256 private _locked = 1;

    modifier nonReentrant() {
        if (_locked != 1) revert Reentrant();
        _locked = 2;
        _;
        _locked = 1;
    }

    // ---------------------------------------------------------------------
    // Pillar 1: slashable operator bond
    // ---------------------------------------------------------------------

    function registerOperator(Role role, uint256 amount) external nonReentrant {
        if (role != Role.Aggregator && role != Role.GasNoteBatcher) revert BadRole();
        Operator storage op = operators[msg.sender];
        if (op.unbonding != 0) revert UnbondPending();
        if (op.bond + amount < MIN_BOND) revert BondTooSmall();
        _settle(msg.sender);
        _pull(msg.sender, amount);
        op.bond += amount;
        op.role = role;
        op.active = true;
        totalBonded += amount;
        totalRewardWeight += amount;
        _syncUndistributed();
        _updateDebt(msg.sender);
        emit OperatorRegistered(msg.sender, role, op.bond);
    }

    /// @notice Start unbonding. The operator stops serving but the bond stays slashable until withdrawal.
    function startUnbond() external {
        Operator storage op = operators[msg.sender];
        if (!op.active) revert NotActiveOperator();
        _settle(msg.sender);
        op.active = false;
        op.unbonding = op.bond;
        op.bond = 0;
        op.unbondReadyAt = block.timestamp + UNBOND_DELAY;
        totalBonded -= op.unbonding;
        totalUnbonding += op.unbonding;
        totalRewardWeight -= op.unbonding;
        _updateDebt(msg.sender);
        emit UnbondStarted(msg.sender, op.unbonding, op.unbondReadyAt);
    }

    function completeUnbond() external nonReentrant {
        Operator storage op = operators[msg.sender];
        if (op.unbonding == 0) revert NoUnbond();
        if (block.timestamp < op.unbondReadyAt) revert UnbondNotReady();
        uint256 amount = op.unbonding;
        op.unbonding = 0;
        op.role = Role.None;
        totalUnbonding -= amount;
        _push(msg.sender, amount);
        emit UnbondCompleted(msg.sender, amount);
    }

    /// @notice Slash on proven misbehavior. Slashed collateral moves to the insurance reserve.
    ///         Unbonding collateral remains slashable during the unbonding delay.
    ///         Only SLASHER may call.
    function slash(address operator, bytes32 evidenceId, bool provenMisbehavior) external {
        if (msg.sender != SLASHER) revert NotSlasher();
        Operator storage op = operators[operator];
        if (op.bond + op.unbonding == 0) revert NotActiveOperator();
        if (!provenMisbehavior || evidenceId == bytes32(0)) revert InvalidEvidence();
        if (slashedEvidence[evidenceId]) revert AlreadySlashed();
        slashedEvidence[evidenceId] = true;

        uint256 fromBond = (op.bond * SLASH_BPS) / BPS;
        uint256 fromUnbonding = (op.unbonding * SLASH_BPS) / BPS;
        if (fromBond != 0) {
            _settle(operator);
            op.bond -= fromBond;
            totalBonded -= fromBond;
            totalRewardWeight -= fromBond;
            _updateDebt(operator);
        }
        if (fromUnbonding != 0) {
            op.unbonding -= fromUnbonding;
            totalUnbonding -= fromUnbonding;
        }
        uint256 amount = fromBond + fromUnbonding;
        totalSlashed += amount;
        insuranceReserve += amount;
        emit Slashed(operator, evidenceId, amount);
    }

    // ---------------------------------------------------------------------
    // Staking
    // ---------------------------------------------------------------------

    function stake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _settle(msg.sender);
        _pull(msg.sender, amount);
        stakeOf[msg.sender] += amount;
        totalStaked += amount;
        totalRewardWeight += amount;
        stakeUnlockAt[msg.sender] = block.timestamp + STAKE_LOCK;
        _syncUndistributed();
        _updateDebt(msg.sender);
        emit Staked(msg.sender, amount, stakeOf[msg.sender]);
    }

    function unstake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (amount > stakeOf[msg.sender]) revert InsufficientStake();
        if (block.timestamp < stakeUnlockAt[msg.sender]) revert StakeLocked();
        _settle(msg.sender);
        stakeOf[msg.sender] -= amount;
        totalStaked -= amount;
        totalRewardWeight -= amount;
        _updateDebt(msg.sender);
        _push(msg.sender, amount);
        emit Unstaked(msg.sender, amount, stakeOf[msg.sender]);
    }

    // ---------------------------------------------------------------------
    // Pillar 2: 40/50/10 fee routing
    // ---------------------------------------------------------------------

    /// @notice Route an aggregation fee quoted in $EPH for a bonded operator.
    function routeFee(address operator, uint256 fee) external nonReentrant returns (uint256 charged) {
        if (!operators[operator].active) revert NotActiveOperator();
        if (fee == 0) revert ZeroAmount();
        charged = _charge(msg.sender, fee);
        if (charged != 0) _pull(msg.sender, charged);

        uint256 stakerShare = (charged * STAKER_FEE_BPS) / BPS;
        uint256 insuranceShare = (charged * INSURANCE_RESERVE_BPS) / BPS;
        uint256 operatorShare = charged - stakerShare - insuranceShare;

        if (operatorShare != 0) {
            operators[operator].feesAccrued += operatorShare;
            totalOperatorFeesAccrued += operatorShare;
        }
        if (insuranceShare != 0) insuranceReserve += insuranceShare;
        if (stakerShare != 0) _distribute(stakerShare);
        totalFeesRouted += charged;
        emit FeeRouted(operator, msg.sender, fee, charged, stakerShare, operatorShare, insuranceShare);
    }

    function withdrawOperatorFees() external nonReentrant {
        uint256 amount = operators[msg.sender].feesAccrued;
        if (amount == 0) revert NothingToWithdraw();
        operators[msg.sender].feesAccrued = 0;
        totalOperatorFeesAccrued -= amount;
        _push(msg.sender, amount);
    }

    function claimStakingRewards() external nonReentrant returns (uint256 amount) {
        _settle(msg.sender);
        amount = accruedStakingRewards[msg.sender];
        if (amount == 0) revert NothingToWithdraw();
        accruedStakingRewards[msg.sender] = 0;
        stakingRewardVault -= amount;
        _push(msg.sender, amount);
        emit StakingRewardClaimed(msg.sender, amount);
    }

    // ---------------------------------------------------------------------
    // Pillar 3: 4-tier holder priority aggregation quota oracle
    // ---------------------------------------------------------------------

    /// @notice Holding counted by the oracle: stake + bond + unbonding bond. The live wallet balance is
    ///         not counted: it can be borrowed for one block and reused across addresses.
    function countedHolding(address account) public view returns (uint256) {
        Operator storage op = operators[account];
        return stakeOf[account] + op.bond + op.unbonding;
    }

    /// @notice Tier 0: below 2,000. Tier 1: >= 2,000. Tier 2: >= 10,000. Tier 3: >= 100,000 $EPH.
    function priorityTier(address account) public view returns (uint8) {
        uint256 h = countedHolding(account);
        if (h >= TIER3_HOLDING) return 3;
        if (h >= TIER2_HOLDING) return 2;
        if (h >= TIER1_HOLDING) return 1;
        return 0;
    }

    /// @notice Priority aggregation slots per QUOTA_PERIOD for a tier.
    function quotaForTier(uint8 tier) public pure returns (uint256) {
        if (tier == 3) return 256;
        if (tier == 2) return 64;
        if (tier == 1) return 8;
        return 0;
    }

    /// @notice Fee discount in bps for a tier.
    function discountForTier(uint8 tier) public pure returns (uint256) {
        if (tier == 3) return 5_000;
        if (tier == 2) return 2_500;
        if (tier == 1) return 1_000;
        return 0;
    }

    /// @notice Oracle view: tier, remaining priority quota and discount for a holder.
    function quotaOracle(address account) external view returns (uint8 tier, uint256 quota, uint256 discountBps) {
        tier = priorityTier(account);
        quota = priorityQuota(account);
        discountBps = discountForTier(tier);
    }

    /// @notice Priority slots left in the current QUOTA_PERIOD for the account's current tier.
    ///         a per-period counter that no stake or public call refills.
    function priorityQuota(address account) public view returns (uint256) {
        uint256 allowed = quotaForTier(priorityTier(account));
        uint256 used = quotaPeriodOf[account] == _quotaPeriod() ? quotaUsedInPeriod[account] : 0;
        return allowed > used ? allowed - used : 0;
    }

    /// @notice Kept for interface compatibility. The quota is a per-period view now, so this only
    ///         returns the remaining quota and changes no state.
    function refreshQuota(address account) external view returns (uint256) {
        return priorityQuota(account);
    }

    // ---------------------------------------------------------------------
    // Pillar 4: insurance reserve
    // ---------------------------------------------------------------------

    /// @notice Pay compensation from the protocol-owned insurance reserve.
    /// @dev Restricted to the deployer of this reference; a production deployment would gate this
    ///      behind governance or a fraud-proof challenge outcome.
    address public immutable RESERVE_ADMIN;
    /// @notice Only this address may slash.
    address public immutable SLASHER;

    constructor() {
        RESERVE_ADMIN = msg.sender;
        SLASHER = msg.sender;
    }

    error NotReserveAdmin();

    function compensateFromReserve(address recipient, uint256 amount) external nonReentrant {
        if (msg.sender != RESERVE_ADMIN) revert NotReserveAdmin();
        if (amount == 0) revert ZeroAmount();
        if (amount > insuranceReserve) revert CompensationExceedsReserve();
        insuranceReserve -= amount;
        totalCompensated += amount;
        _push(recipient, amount);
        emit InsurancePaid(recipient, amount);
    }

    // ---------------------------------------------------------------------
    // Accounting
    // ---------------------------------------------------------------------

    function rewardWeight(address account) public view returns (uint256) {
        return stakeOf[account] + operators[account].bond;
    }

    function pendingStakingRewards(address account) external view returns (uint256) {
        uint256 accumulated = (rewardWeight(account) * accRewardPerWeight) / ACC;
        uint256 pending = accumulated > rewardDebt[account] ? accumulated - rewardDebt[account] : 0;
        return accruedStakingRewards[account] + pending;
    }

    /// @notice Sum of all accounted buckets.
    function accountedBalance() public view returns (uint256) {
        return totalBonded + totalUnbonding + totalStaked + totalOperatorFeesAccrued + stakingRewardVault
            + insuranceReserve;
    }

    function contractBalance() public view returns (uint256) {
        return IERC20(EPH).balanceOf(address(this));
    }

    function _charge(address payer, uint256 quoted) private returns (uint256 charged) {
        uint8 tier = priorityTier(payer);
        if (tier >= 1 && priorityQuota(payer) > 0) {
            _useQuota(payer);
            return 0;
        }
        uint256 discount = discountForTier(tier);
        charged = quoted - (quoted * discount) / BPS;
    }

    function _quotaPeriod() private view returns (uint256) {
        return block.timestamp / QUOTA_PERIOD + 1;
    }

    function _useQuota(address account) private {
        uint256 p = _quotaPeriod();
        if (quotaPeriodOf[account] != p) {
            quotaPeriodOf[account] = p;
            quotaUsedInPeriod[account] = 0;
        }
        quotaUsedInPeriod[account] += 1;
    }

    function _distribute(uint256 amount) private {
        stakingRewardVault += amount;
        if (totalRewardWeight == 0) {
            undistributedYield += amount;
            return;
        }
        uint256 pool = amount + undistributedYield;
        undistributedYield = 0;
        accRewardPerWeight += (pool * ACC) / totalRewardWeight;
    }

    function _syncUndistributed() private {
        if (totalRewardWeight == 0 || undistributedYield == 0) return;
        uint256 pool = undistributedYield;
        undistributedYield = 0;
        accRewardPerWeight += (pool * ACC) / totalRewardWeight;
    }

    function _settle(address account) private {
        uint256 accumulated = (rewardWeight(account) * accRewardPerWeight) / ACC;
        if (accumulated > rewardDebt[account]) {
            accruedStakingRewards[account] += accumulated - rewardDebt[account];
        }
        rewardDebt[account] = accumulated;
    }

    function _updateDebt(address account) private {
        rewardDebt[account] = (rewardWeight(account) * accRewardPerWeight) / ACC;
    }

    function _pull(address from, uint256 amount) private {
        if (!IERC20(EPH).transferFrom(from, address(this), amount)) revert TransferFailed();
    }

    function _push(address to, uint256 amount) private {
        if (to == address(0) || to == address(this)) revert BadRecipient();
        if (!IERC20(EPH).transfer(to, amount)) revert TransferFailed();
    }
}
