// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IERC20 {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/// @title Eph8141PaymasterBond
/// @notice Supply-preserving economic layer for native EIP-8141 stealth paymasters and FOCIL inclusion sponsors.
/// @dev Paymasters stake slashable $EPH at 0xc1A5D2A623C44408553Fe720570530e1710b9F46.
///      A proven omission of a committed inclusion-list intent, while the block still had capacity,
///      slashes the sponsor bond into the insurance vault.
///      Each sponsorship fee is split, without reducing supply, into:
///        - the serving bonded operator,
///        - stakingRewardVault, distributed to active $EPH stakers and bonded operators,
///        - a reserve slice of insuranceVault.
///      Wallets, dApps and agent swarms that stake $EPH unlock a staked tier, a fee discount,
///      a per-period zero-fee sponsorship quota and a priority FOCIL/8141 inclusion tier.
///      slashing is restricted to the immutable SLASHER (the deployer in this reference; a
///      production deployment points it at a fault-proof verifier). Sponsors exit through a
///      delayed unregister that stays slashable, and the insurance vault has a governed payout.
contract Eph8141PaymasterBond {
    address public constant EPH = 0xc1A5D2A623C44408553Fe720570530e1710b9F46;
    uint256 public constant BPS = 10_000;
    uint256 public constant MIN_BOND = 1_000 ether;
    uint256 public constant SLASH_BPS = 2_500;
    uint256 public constant OPERATOR_FEE_BPS = 4_000;
    uint256 public constant STAKER_YIELD_BPS = 5_000;
    uint256 public constant INSURANCE_RESERVE_BPS = 1_000;
    uint256 public constant ACC = 1e18;
    uint256 public constant STAKE_LOCK = 1 days;
    uint256 public constant UNBOND_DELAY = 3 days;
    uint256 public constant QUOTA_PERIOD = 1 days;

    uint256 public constant TIER1_STAKE = 100 ether;
    uint256 public constant TIER2_STAKE = 1_000 ether;
    uint256 public constant TIER3_STAKE = 10_000 ether;
    uint256 public constant TIER4_STAKE = 100_000 ether;

    struct Sponsor {
        uint256 bond;
        uint256 feesAccrued;
        bool registered;
    }

    /// @notice Only this address may slash. Set to the deployer, like RESERVE_ADMIN.
    address public immutable SLASHER;
    /// @notice Only this address may pay out of the insurance vault.
    address public immutable RESERVE_ADMIN;

    mapping(address => Sponsor) public sponsors;
    /// @notice Sponsor collateral that is leaving. Still slashable until withdrawn.
    mapping(address => uint256) public unbondingOf;
    mapping(address => uint256) public unbondReadyAt;
    /// @notice Zero-fee quota bookkeeping: period index + 1 of the last use, and uses in that period.
    mapping(address => uint256) public quotaPeriodOf;
    mapping(address => uint256) public quotaUsedInPeriod;
    mapping(bytes32 => bool) public slashedEvidence;

    mapping(address => uint256) public stakeOf;
    mapping(address => uint256) public stakeUnlockAt;
    mapping(address => uint256) public rewardDebt;
    mapping(address => uint256) public accruedStakingRewards;

    uint256 public totalBonded;
    uint256 public totalUnbonding;
    uint256 public totalInsurancePaid;
    uint256 public totalStaked;
    uint256 public totalOperatorFeesAccrued;
    uint256 public totalRewardWeight;
    uint256 public accRewardPerWeight;
    uint256 public undistributedYield;
    /// @notice $EPH fee-yield reserved for active stakers and bonded operators, including rounding dust.
    uint256 public stakingRewardVault;
    /// @notice Protocol-owned slashing insurance and liquidity reserve. Paid out only by RESERVE_ADMIN.
    uint256 public insuranceVault;
    uint256 public totalSlashed;
    uint256 public totalFeesSettled;

    error NotRegistered();
    error BondTooSmall();
    error TransferFailed();
    error AlreadySlashed();
    error InvalidEvidence();
    error NothingToWithdraw();
    error ZeroAmount();
    error StakeLocked();
    error InsufficientStake();
    error BadRecipient();
    error NotSlasher();
    error NotReserveAdmin();
    error UnbondPending();
    error UnbondNotReady();
    error NoUnbond();
    error ExceedsInsurance();

    event Registered(address indexed sponsor, uint256 bond);
    event Staked(address indexed account, uint256 amount, uint256 stake);
    event Unstaked(address indexed account, uint256 amount, uint256 stake);
    event FeeRouted(
        address indexed sponsor,
        address indexed payer,
        uint256 quotedFee,
        uint256 chargedFee,
        uint256 operatorShare,
        uint256 stakerShare,
        uint256 insuranceShare
    );
    event Slashed(address indexed sponsor, bytes32 indexed evidenceId, uint256 amount);
    event StakingRewardClaimed(address indexed account, uint256 amount);
    event UnregisterStarted(address indexed sponsor, uint256 amount, uint256 readyAt);
    event UnregisterCompleted(address indexed sponsor, uint256 amount);
    event InsurancePaid(address indexed recipient, uint256 amount);

    constructor() {
        SLASHER = msg.sender;
        RESERVE_ADMIN = msg.sender;
    }

    function register(uint256 amount) external {
        if (amount < MIN_BOND) revert BondTooSmall();
        if (unbondingOf[msg.sender] != 0) revert UnbondPending();
        _settle(msg.sender);
        _pull(msg.sender, amount);
        sponsors[msg.sender].bond += amount;
        sponsors[msg.sender].registered = true;
        totalBonded += amount;
        totalRewardWeight += amount;
        _syncUndistributed();
        _updateDebt(msg.sender);
        emit Registered(msg.sender, amount);
    }

    /// @notice Stop sponsoring and start the exit. The collateral stays slashable for UNBOND_DELAY.
    function startUnregister() external {
        Sponsor storage sp = sponsors[msg.sender];
        if (!sp.registered) revert NotRegistered();
        _settle(msg.sender);
        uint256 amount = sp.bond;
        sp.bond = 0;
        sp.registered = false;
        totalBonded -= amount;
        totalRewardWeight -= amount;
        unbondingOf[msg.sender] = amount;
        totalUnbonding += amount;
        unbondReadyAt[msg.sender] = block.timestamp + UNBOND_DELAY;
        _updateDebt(msg.sender);
        emit UnregisterStarted(msg.sender, amount, block.timestamp + UNBOND_DELAY);
    }

    function completeUnregister() external {
        uint256 amount = unbondingOf[msg.sender];
        if (amount == 0) revert NoUnbond();
        if (block.timestamp < unbondReadyAt[msg.sender]) revert UnbondNotReady();
        unbondingOf[msg.sender] = 0;
        totalUnbonding -= amount;
        _push(msg.sender, amount);
        emit UnregisterCompleted(msg.sender, amount);
    }

    /// @notice Governed insurance outflow (compensation of harmed users). Never burns.
    function payInsurance(address recipient, uint256 amount) external {
        if (msg.sender != RESERVE_ADMIN) revert NotReserveAdmin();
        if (amount == 0) revert ZeroAmount();
        if (amount > insuranceVault) revert ExceedsInsurance();
        insuranceVault -= amount;
        totalInsurancePaid += amount;
        _push(recipient, amount);
        emit InsurancePaid(recipient, amount);
    }

    /// @notice Stake $EPH to earn fee-yield and unlock a priority privacy tier.
    function stake(uint256 amount) external {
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

    /// @notice Withdraw staked $EPH after the stake lock. Bonded paymaster collateral is separate.
    function unstake(uint256 amount) external {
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

    /// @notice Settle a sponsorship fee quoted in $EPH.
    ///         The payer's staked tier can discount the charge, and a remaining priority quota
    ///         can make this sponsorship zero-fee. The charged amount is distributed to the
    ///         serving operator, the staking reward vault and the insurance reserve.
    function settleFee(address sponsor, uint256 fee) external returns (uint256 charged) {
        if (!sponsors[sponsor].registered) revert NotRegistered();
        if (fee == 0) revert InvalidEvidence();
        charged = _charge(msg.sender, fee);
        if (charged != 0) _pull(msg.sender, charged);

        uint256 operatorShare = (charged * OPERATOR_FEE_BPS) / BPS;
        uint256 insuranceShare = (charged * INSURANCE_RESERVE_BPS) / BPS;
        uint256 stakerShare = charged - operatorShare - insuranceShare;

        if (operatorShare != 0) {
            sponsors[sponsor].feesAccrued += operatorShare;
            totalOperatorFeesAccrued += operatorShare;
        }
        if (insuranceShare != 0) insuranceVault += insuranceShare;
        if (stakerShare != 0) _distribute(stakerShare);
        totalFeesSettled += charged;
        emit FeeRouted(sponsor, msg.sender, fee, charged, operatorShare, stakerShare, insuranceShare);
    }

    /// @notice Slash on proven censorship: committed intent, omitted, valid, and capacity remained.
    ///         Only SLASHER may call. Active and unbonding collateral are both slashable.
    ///         The slashed collateral moves to insuranceVault.
    function slash(address sponsor, bytes32 evidenceId, bool omittedWithCapacity) external {
        if (msg.sender != SLASHER) revert NotSlasher();
        if (sponsors[sponsor].bond + unbondingOf[sponsor] == 0) revert NotRegistered();
        if (!omittedWithCapacity || evidenceId == bytes32(0)) revert InvalidEvidence();
        if (slashedEvidence[evidenceId]) revert AlreadySlashed();
        slashedEvidence[evidenceId] = true;
        _settle(sponsor);
        uint256 fromBond = (sponsors[sponsor].bond * SLASH_BPS) / BPS;
        uint256 fromUnbonding = (unbondingOf[sponsor] * SLASH_BPS) / BPS;
        if (fromBond != 0) {
            sponsors[sponsor].bond -= fromBond;
            totalBonded -= fromBond;
            totalRewardWeight -= fromBond;
        }
        if (fromUnbonding != 0) {
            unbondingOf[sponsor] -= fromUnbonding;
            totalUnbonding -= fromUnbonding;
        }
        uint256 amount = fromBond + fromUnbonding;
        totalSlashed += amount;
        insuranceVault += amount;
        _updateDebt(sponsor);
        emit Slashed(sponsor, evidenceId, amount);
    }

    function withdrawFees() external {
        uint256 amount = sponsors[msg.sender].feesAccrued;
        if (amount == 0) revert NothingToWithdraw();
        sponsors[msg.sender].feesAccrued = 0;
        totalOperatorFeesAccrued -= amount;
        _push(msg.sender, amount);
    }

    function claimStakingRewards() external returns (uint256 amount) {
        _settle(msg.sender);
        amount = accruedStakingRewards[msg.sender];
        if (amount == 0) revert NothingToWithdraw();
        accruedStakingRewards[msg.sender] = 0;
        stakingRewardVault -= amount;
        _push(msg.sender, amount);
        emit StakingRewardClaimed(msg.sender, amount);
    }

    /// @notice Deterministic stake tier from user stake plus bonded operator collateral.
    ///         0 = none, 1 = lane, 2 = priority, 3 = reserved, 4 = zero-fee priority.
    function stakedTier(address account) public view returns (uint8) {
        uint256 weight = stakeOf[account] + sponsors[account].bond;
        if (weight >= TIER4_STAKE) return 4;
        if (weight >= TIER3_STAKE) return 3;
        if (weight >= TIER2_STAKE) return 2;
        if (weight >= TIER1_STAKE) return 1;
        return 0;
    }

    /// @notice Fee discount in bps for the account's current tier.
    function feeDiscountBps(address account) public view returns (uint256) {
        uint8 tier = stakedTier(account);
        if (tier == 4) return 7_500;
        if (tier == 3) return 5_000;
        if (tier == 2) return 2_500;
        if (tier == 1) return 1_000;
        return 0;
    }

    /// @notice Priority FOCIL/8141 inclusion tier. Equal to stakedTier.
    function inclusionPriority(address account) external view returns (uint8) {
        return stakedTier(account);
    }

    function rewardWeight(address account) public view returns (uint256) {
        return stakeOf[account] + sponsors[account].bond;
    }

    function pendingStakingRewards(address account) external view returns (uint256) {
        uint256 accumulated = (rewardWeight(account) * accRewardPerWeight) / ACC;
        uint256 pending = accumulated > rewardDebt[account] ? accumulated - rewardDebt[account] : 0;
        return accruedStakingRewards[account] + pending;
    }

    function accountedBalance() public view returns (uint256) {
        return totalBonded + totalUnbonding + totalStaked + totalOperatorFeesAccrued + stakingRewardVault
            + insuranceVault;
    }

    function contractBalance() public view returns (uint256) {
        return IERC20(EPH).balanceOf(address(this));
    }

    function _charge(address payer, uint256 quoted) private returns (uint256 charged) {
        uint8 tier = stakedTier(payer);
        if (tier >= 1 && priorityQuota(payer) > 0) {
            _useQuota(payer);
            return 0;
        }
        uint256 discount = feeDiscountBps(payer);
        charged = quoted - (quoted * discount) / BPS;
    }

    function _quotaForTier(uint8 tier) private pure returns (uint256) {
        if (tier == 4) return 128;
        if (tier == 3) return 32;
        if (tier == 2) return 8;
        if (tier == 1) return 2;
        return 0;
    }

    /// @notice Zero-fee sponsorships left in the current QUOTA_PERIOD for the account's current tier.
    ///         a per-period counter, never refilled by a stake.
    function priorityQuota(address account) public view returns (uint256) {
        uint256 allowed = _quotaForTier(stakedTier(account));
        uint256 used = quotaPeriodOf[account] == _quotaPeriod() ? quotaUsedInPeriod[account] : 0;
        return allowed > used ? allowed - used : 0;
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
