// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ISwapToEph} from "./interfaces/ISwapToEph.sol";

/// @title EphPrivacySettlementHub
/// @notice Supply-preserving economic settlement layer for private transactions. Three operator roles must bond
///         $EPH to earn protocol fees and are slashable:
///           - Relayer: sponsors gasless stealth sweeps and submits private payments,
///           - PirNode: serves oblivious 2-server PIR receipt scans,
///           - AspProver: publishes association-set roots and innocence statements.
///
///         Every private agent payment, PIR query batch and stealth sweep settles a protocol fee
///         through this hub. The charged fee is split, without reducing supply, between the serving
///         operator, stakingRewardVault (active $EPH stakers and bonded operators) and a reserve
///         slice of insuranceVault. Fees may be paid in $EPH directly, or in native ETH / ERC-20
///         through an ISwapToEph hook, which buys $EPH and distributes it.
///
///         Wallets, dApps and agent swarms that stake $EPH unlock stakedTier discounts, a
///         per-period priorityQuota of zero-fee settlements, and a priority inclusion tier.
///
///         liveness slashing only touches active bond (never collateral that is unbonding), and
///         every bond resets lastSeen. A rotated operatorSigner stays accountable for equivocation for
///         UNBOND_DELAY after its rotation. Token targets whose code is an EIP-7702 delegation
///         designator (0xef0100) are treated as EOAs and rejected.
///
///         Accounting invariant: the hub's $EPH balance equals
///           totalBonded + totalUnbonding + totalStaked + totalStakeUnbonding
///           + totalRewardsAccrued + totalPendingWithdrawal + stakingRewardVault + insuranceVault.
contract EphPrivacySettlementHub {
    address public constant EPH = 0xc1A5D2A623C44408553Fe720570530e1710b9F46;
    uint256 public constant BPS = 10_000;
    uint256 public constant OPERATOR_FEE_BPS = 4_000;
    uint256 public constant STAKER_YIELD_BPS = 5_000;
    uint256 public constant INSURANCE_RESERVE_BPS = 1_000;
    uint256 public constant SLASH_INSURANCE_BPS = 5_000;
    uint256 public constant ACC = 1e18;
    uint256 public constant QUOTA_PERIOD = 1 days;

    uint256 public constant TIER1_STAKE = 100 ether;
    uint256 public constant TIER2_STAKE = 1_000 ether;
    uint256 public constant TIER3_STAKE = 10_000 ether;
    uint256 public constant TIER4_STAKE = 100_000 ether;

    enum Role {
        Relayer,
        PirNode,
        AspProver
    }

    enum PrivateTxKind {
        AgentPayment,
        PirQueryBatch,
        StealthSweep
    }

    struct Unbond {
        uint256 amount;
        uint256 unlockAt;
    }

    ISwapToEph public immutable SWAP_HOOK;
    address public immutable SLASHER;
    uint256 public immutable MIN_BOND;
    uint256 public immutable UNBOND_DELAY;
    uint256 public immutable LIVENESS_WINDOW;
    uint256 public immutable FRAUD_SLASH_BPS;
    uint256 public immutable LIVENESS_SLASH_BPS;

    mapping(Role => mapping(address => uint256)) public bondOf;
    mapping(Role => mapping(address => Unbond)) public unbondOf;
    mapping(Role => mapping(address => uint256)) public lastSeen;
    mapping(Role => mapping(address => address)) public operatorSigner;
    /// @notice Time a former signer was rotated out (0 = never a former signer).
    mapping(Role => mapping(address => mapping(address => uint256))) public signerRetiredAt;
    mapping(Role => mapping(address => mapping(uint256 => bool))) public slotSlashed;
    mapping(address => uint256) public rewardsOf;
    /// @notice Withdrawable $EPH from completed unbonds and reporter bounties.
    mapping(address => uint256) public pendingWithdrawal;

    mapping(address => uint256) public stakeOf;
    mapping(address => Unbond) public stakeUnbondOf;
    mapping(address => uint256) public rewardDebt;
    mapping(address => uint256) public accruedStakingRewards;
    /// @notice Priority quota bookkeeping: period index + 1 of the last use, and uses in that period.
    mapping(address => uint256) public quotaPeriodOf;
    mapping(address => uint256) public quotaUsedInPeriod;

    uint256 public totalBonded;
    uint256 public totalUnbonding;
    uint256 public totalStaked;
    uint256 public totalStakeUnbonding;
    uint256 public totalRewardsAccrued;
    uint256 public totalPendingWithdrawal;
    uint256 public stakingRewardVault;
    uint256 public insuranceVault;
    uint256 public totalRewardWeight;
    uint256 public accRewardPerWeight;
    uint256 public undistributedYield;
    uint256 public totalFeesSettled;
    uint256 public totalSlashed;
    mapping(PrivateTxKind => uint256) public feesByKind;
    mapping(PrivateTxKind => uint256) public stakerYieldByKind;

    event Bonded(Role indexed role, address indexed operator, uint256 amount, uint256 bond);
    event Heartbeat(Role indexed role, address indexed operator, uint256 timestamp);
    event UnbondRequested(Role indexed role, address indexed operator, uint256 amount, uint256 unlockAt);
    event UnbondWithdrawn(Role indexed role, address indexed operator, address to, uint256 amount);
    event Staked(address indexed account, uint256 amount, uint256 stake);
    event StakeUnbondRequested(address indexed account, uint256 amount, uint256 unlockAt);
    event StakeWithdrawn(address indexed account, address to, uint256 amount);
    event FeeSettled(
        PrivateTxKind indexed kind,
        Role indexed role,
        address indexed operator,
        address payer,
        address assetIn,
        uint256 quotedFee,
        uint256 chargedFee,
        uint256 operatorShare,
        uint256 stakerShare,
        uint256 insuranceShare
    );
    event Slashed(
        Role indexed role,
        address indexed operator,
        address indexed reporter,
        uint256 amount,
        uint256 insuranceShare,
        bytes32 reason
    );
    event RewardsClaimed(address indexed operator, address to, uint256 amount);
    event StakingRewardClaimed(address indexed account, address to, uint256 amount);
    event InsurancePaid(address indexed victim, uint256 amount);
    event Withdrawn(address indexed account, address to, uint256 amount);
    event QuotaGranted(address indexed account, uint256 quota);

    error ZeroAmount();
    error BelowMinBond();
    error NotActive();
    error UnbondPending();
    error NoUnbond();
    error UnbondLocked();
    error TransferFailed();
    error InsufficientOutput();
    error BadValue();
    error NotSlasher();
    error StillLive();
    error BadEvidence();
    error AlreadySlashed();
    error NothingToClaim();
    error BadRecipient();
    error BadParameter();
    error Reentrant();
    error InsufficientStake();

    constructor(
        ISwapToEph swapHook,
        address slasher,
        uint256 minBond,
        uint256 unbondDelay,
        uint256 livenessWindow,
        uint256 fraudSlashBps,
        uint256 livenessSlashBps
    ) {
        if (address(swapHook) == address(0) || slasher == address(0)) revert BadParameter();
        if (minBond == 0 || unbondDelay == 0 || livenessWindow == 0) revert BadParameter();
        if (fraudSlashBps > BPS || livenessSlashBps > BPS) revert BadParameter();
        SWAP_HOOK = swapHook;
        SLASHER = slasher;
        MIN_BOND = minBond;
        UNBOND_DELAY = unbondDelay;
        LIVENESS_WINDOW = livenessWindow;
        FRAUD_SLASH_BPS = fraudSlashBps;
        LIVENESS_SLASH_BPS = livenessSlashBps;
    }

    // ---------------------------------------------------------------- roles

    function roleForKind(PrivateTxKind kind) public pure returns (Role) {
        if (kind == PrivateTxKind.PirQueryBatch) return Role.PirNode;
        if (kind == PrivateTxKind.StealthSweep) return Role.AspProver;
        return Role.Relayer;
    }

    function isActive(Role role, address operator) public view returns (bool) {
        return bondOf[role][operator] >= MIN_BOND;
    }

    // ---------------------------------------------------------------- bonding

    function bond(Role role, uint256 amount, address signer) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (unbondOf[role][msg.sender].amount != 0) revert UnbondPending();
        _settle(msg.sender);
        _pullEph(msg.sender, amount);
        uint256 newBond = bondOf[role][msg.sender] + amount;
        bondOf[role][msg.sender] = newBond;
        totalBonded += amount;
        totalRewardWeight += amount;
        address current = operatorSigner[role][msg.sender];
        if (signer != address(0) && signer != current) {
            if (current != address(0)) signerRetiredAt[role][msg.sender][current] = block.timestamp;
            signerRetiredAt[role][msg.sender][signer] = 0;
            operatorSigner[role][msg.sender] = signer;
        }
        // a bond is proof of presence; a stale lastSeen never slashes a fresh bond.
        lastSeen[role][msg.sender] = block.timestamp;
        _syncUndistributed();
        _updateDebt(msg.sender);
        emit Bonded(role, msg.sender, amount, newBond);
    }

    function heartbeat(Role role) external nonReentrant {
        if (bondOf[role][msg.sender] == 0 && unbondOf[role][msg.sender].amount == 0) revert NotActive();
        lastSeen[role][msg.sender] = block.timestamp;
        emit Heartbeat(role, msg.sender, block.timestamp);
    }

    function requestUnbond(Role role) external nonReentrant {
        uint256 amount = bondOf[role][msg.sender];
        if (amount == 0) revert ZeroAmount();
        if (unbondOf[role][msg.sender].amount != 0) revert UnbondPending();
        _settle(msg.sender);
        bondOf[role][msg.sender] = 0;
        totalBonded -= amount;
        totalRewardWeight -= amount;
        unbondOf[role][msg.sender] = Unbond({amount: amount, unlockAt: block.timestamp + UNBOND_DELAY});
        totalUnbonding += amount;
        _updateDebt(msg.sender);
        emit UnbondRequested(role, msg.sender, amount, block.timestamp + UNBOND_DELAY);
    }

    function withdrawUnbond(Role role, address to) external nonReentrant {
        if (to == address(0) || to == address(this)) revert BadRecipient();
        Unbond memory u = unbondOf[role][msg.sender];
        if (u.amount == 0) revert NoUnbond();
        if (block.timestamp < u.unlockAt) revert UnbondLocked();
        delete unbondOf[role][msg.sender];
        totalUnbonding -= u.amount;
        _pushEph(to, u.amount);
        emit UnbondWithdrawn(role, msg.sender, to, u.amount);
    }

    // ---------------------------------------------------------------- staking

    /// @notice Stake $EPH to earn fee-yield and unlock priority privacy tiers.
    function stake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (stakeUnbondOf[msg.sender].amount != 0) revert UnbondPending();
        _settle(msg.sender);
        _pullEph(msg.sender, amount);
        stakeOf[msg.sender] += amount;
        totalStaked += amount;
        totalRewardWeight += amount;
        _syncUndistributed();
        _updateDebt(msg.sender);
        emit Staked(msg.sender, amount, stakeOf[msg.sender]);
    }

    /// @notice Start unbonding the full user stake. The stake stops earning immediately and stays locked for UNBOND_DELAY.
    function requestStakeUnbond() external nonReentrant {
        uint256 amount = stakeOf[msg.sender];
        if (amount == 0) revert ZeroAmount();
        if (stakeUnbondOf[msg.sender].amount != 0) revert UnbondPending();
        _settle(msg.sender);
        stakeOf[msg.sender] = 0;
        totalStaked -= amount;
        totalRewardWeight -= amount;
        stakeUnbondOf[msg.sender] = Unbond({amount: amount, unlockAt: block.timestamp + UNBOND_DELAY});
        totalStakeUnbonding += amount;
        _updateDebt(msg.sender);
        emit StakeUnbondRequested(msg.sender, amount, block.timestamp + UNBOND_DELAY);
    }

    function withdrawStakeUnbond(address to) external nonReentrant {
        if (to == address(0) || to == address(this)) revert BadRecipient();
        Unbond memory u = stakeUnbondOf[msg.sender];
        if (u.amount == 0) revert NoUnbond();
        if (block.timestamp < u.unlockAt) revert UnbondLocked();
        delete stakeUnbondOf[msg.sender];
        totalStakeUnbonding -= u.amount;
        _pushEph(to, u.amount);
        emit StakeWithdrawn(msg.sender, to, u.amount);
    }

    // ---------------------------------------------------------------- fees

    /// @notice Settle a protocol fee paid in $EPH. Returns the amount charged after tier discount or quota.
    function settleFeeEph(PrivateTxKind kind, address operator, uint256 feeEph) external nonReentrant returns (uint256 charged) {
        if (feeEph == 0) revert ZeroAmount();
        _pullEph(msg.sender, feeEph);
        charged = _applyPayerTerms(msg.sender, feeEph);
        return _split(kind, operator, msg.sender, EPH, feeEph, charged);
    }

    /// @notice Settle a protocol fee paid in native ETH, converted to $EPH through the swap hook.
    function settleFeeNative(PrivateTxKind kind, address operator, uint256 minEphOut)
        external
        payable
        nonReentrant
        returns (uint256 charged)
    {
        if (msg.value == 0) revert ZeroAmount();
        uint256 got = _swap(address(0), msg.value, minEphOut);
        charged = _applyPayerTerms(msg.sender, got);
        return _split(kind, operator, msg.sender, address(0), got, charged);
    }

    /// @notice Settle a protocol fee paid in an ERC-20 (for example USDC), converted through the swap hook.
    function settleFeeERC20(PrivateTxKind kind, address operator, address asset, uint256 amount, uint256 minEphOut)
        external
        nonReentrant
        returns (uint256 charged)
    {
        if (amount == 0) revert ZeroAmount();
        if (asset == address(0) || asset == EPH) revert BadParameter();
        _pullERC20(asset, msg.sender, amount);
        _pushERC20(asset, address(SWAP_HOOK), amount);
        uint256 got = _swap(asset, amount, minEphOut);
        charged = _applyPayerTerms(msg.sender, got);
        return _split(kind, operator, msg.sender, asset, got, charged);
    }

    function _swap(address assetIn, uint256 amountIn, uint256 minEphOut) private returns (uint256 got) {
        uint256 before = _ephBalance();
        if (assetIn == address(0)) {
            SWAP_HOOK.swapToEph{value: amountIn}(assetIn, amountIn, minEphOut);
        } else {
            SWAP_HOOK.swapToEph(assetIn, amountIn, minEphOut);
        }
        got = _ephBalance() - before;
        if (got == 0 || got < minEphOut) revert InsufficientOutput();
    }

    /// @dev quoted is already held by the hub. Refund the unused discount or quota back to the payer in $EPH.
    function _applyPayerTerms(address payer, uint256 quoted) private returns (uint256 charged) {
        uint8 tier = stakedTier(payer);
        if (tier >= 1 && priorityQuota(payer) > 0) {
            _useQuota(payer);
            charged = 0;
        } else {
            uint256 discount = feeDiscountBps(payer);
            charged = quoted - (quoted * discount) / BPS;
        }
        uint256 refund = quoted - charged;
        if (refund != 0) _pushEph(payer, refund);
    }

    function _split(
        PrivateTxKind kind,
        address operator,
        address payer,
        address assetIn,
        uint256 quotedFee,
        uint256 charged
    ) private returns (uint256) {
        Role role = roleForKind(kind);
        if (!isActive(role, operator)) revert NotActive();
        uint256 operatorShare = (charged * OPERATOR_FEE_BPS) / BPS;
        uint256 insuranceShare = (charged * INSURANCE_RESERVE_BPS) / BPS;
        uint256 stakerShare = charged - operatorShare - insuranceShare;
        if (operatorShare != 0) {
            rewardsOf[operator] += operatorShare;
            totalRewardsAccrued += operatorShare;
        }
        if (insuranceShare != 0) insuranceVault += insuranceShare;
        if (stakerShare != 0) _distribute(stakerShare);
        totalFeesSettled += charged;
        feesByKind[kind] += charged;
        stakerYieldByKind[kind] += stakerShare;
        emit FeeSettled(
            kind, role, operator, payer, assetIn, quotedFee, charged, operatorShare, stakerShare, insuranceShare
        );
        return charged;
    }

    function claimRewards(address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0) || to == address(this)) revert BadRecipient();
        amount = rewardsOf[msg.sender];
        if (amount == 0) revert NothingToClaim();
        rewardsOf[msg.sender] = 0;
        totalRewardsAccrued -= amount;
        _pushEph(to, amount);
        emit RewardsClaimed(msg.sender, to, amount);
    }

    function claimStakingRewards(address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0) || to == address(this)) revert BadRecipient();
        _settle(msg.sender);
        amount = accruedStakingRewards[msg.sender];
        if (amount == 0) revert NothingToClaim();
        accruedStakingRewards[msg.sender] = 0;
        stakingRewardVault -= amount;
        _pushEph(to, amount);
        emit StakingRewardClaimed(msg.sender, to, amount);
    }

    function withdraw(address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0) || to == address(this)) revert BadRecipient();
        amount = pendingWithdrawal[msg.sender];
        if (amount == 0) revert NothingToClaim();
        pendingWithdrawal[msg.sender] = 0;
        totalPendingWithdrawal -= amount;
        _pushEph(to, amount);
        emit Withdrawn(msg.sender, to, amount);
    }

    /// @notice Pay a griefed user from the insurance vault. Restricted to the immutable slasher.
    function payInsurance(address victim, uint256 amount) external nonReentrant {
        if (msg.sender != SLASHER) revert NotSlasher();
        if (victim == address(0) || victim == address(this)) revert BadRecipient();
        if (amount == 0 || amount > insuranceVault) revert ZeroAmount();
        insuranceVault -= amount;
        _pushEph(victim, amount);
        emit InsurancePaid(victim, amount);
    }

    // ---------------------------------------------------------------- slashing

    /// @notice Liveness slash of the active bond only. Unbonding collateral is not liveness slashable
    ///         (it stays fraud slashable).
    function slashLiveness(Role role, address operator) external nonReentrant returns (uint256 slashed) {
        uint256 seen = lastSeen[role][operator];
        if (seen == 0 || block.timestamp <= seen + LIVENESS_WINDOW) revert StillLive();
        lastSeen[role][operator] = block.timestamp;
        slashed = _slash(role, operator, LIVENESS_SLASH_BPS, msg.sender, "liveness", false);
        if (slashed == 0) revert NotActive();
    }

    function slashEquivocation(
        Role role,
        address operator,
        uint256 slot,
        bytes32 statementA,
        bytes calldata sigA,
        bytes32 statementB,
        bytes calldata sigB,
        address reporter
    ) external nonReentrant returns (uint256 slashed) {
        if (statementA == statementB) revert BadEvidence();
        if (slotSlashed[role][operator][slot]) revert AlreadySlashed();
        if (!_isAccountableSigner(role, operator, _recover(_evidenceDigest(role, operator, slot, statementA), sigA))) {
            revert BadEvidence();
        }
        if (!_isAccountableSigner(role, operator, _recover(_evidenceDigest(role, operator, slot, statementB), sigB))) {
            revert BadEvidence();
        }
        slotSlashed[role][operator][slot] = true;
        if (reporter == address(0)) reporter = msg.sender;
        slashed = _slash(role, operator, FRAUD_SLASH_BPS, reporter, "equivocation", true);
    }

    /// @notice The current signer, or a former signer rotated out at most UNBOND_DELAY ago.
    function _isAccountableSigner(Role role, address operator, address signer) private view returns (bool) {
        if (signer == address(0)) return false;
        if (signer == operatorSigner[role][operator]) return true;
        uint256 retired = signerRetiredAt[role][operator][signer];
        return retired != 0 && block.timestamp <= retired + UNBOND_DELAY;
    }

    function evidenceDigest(Role role, address operator, uint256 slot, bytes32 statement) external view returns (bytes32) {
        return _evidenceDigest(role, operator, slot, statement);
    }

    function _evidenceDigest(Role role, address operator, uint256 slot, bytes32 statement) private view returns (bytes32) {
        return keccak256(
            abi.encodePacked("\x19\x00", address(this), block.chainid, uint8(role), operator, slot, statement)
        );
    }

    function slashByAuthority(Role role, address operator, uint256 slashBps, address reporter)
        external
        nonReentrant
        returns (uint256 slashed)
    {
        if (msg.sender != SLASHER) revert NotSlasher();
        if (slashBps > FRAUD_SLASH_BPS) revert BadParameter();
        slashed = _slash(role, operator, slashBps, reporter == address(0) ? msg.sender : reporter, "authority", true);
    }

    function _slash(Role role, address operator, uint256 slashBps, address reporter, bytes32 reason, bool includeExiting)
        private
        returns (uint256 slashed)
    {
        uint256 active = bondOf[role][operator];
        uint256 exiting = includeExiting ? unbondOf[role][operator].amount : 0;
        uint256 base = active + exiting;
        slashed = (base * slashBps) / BPS;
        if (slashed == 0) return 0;
        _settle(operator);
        uint256 fromActive = slashed > active ? active : slashed;
        uint256 fromExiting = slashed - fromActive;
        if (fromActive != 0) {
            bondOf[role][operator] = active - fromActive;
            totalBonded -= fromActive;
            totalRewardWeight -= fromActive;
        }
        if (fromExiting != 0) {
            unbondOf[role][operator].amount = exiting - fromExiting;
            totalUnbonding -= fromExiting;
        }
        _updateDebt(operator);
        uint256 insuranceShare = (slashed * SLASH_INSURANCE_BPS) / BPS;
        uint256 bounty = slashed - insuranceShare;
        if (bounty != 0) {
            pendingWithdrawal[reporter] += bounty;
            totalPendingWithdrawal += bounty;
        }
        insuranceVault += insuranceShare;
        totalSlashed += slashed;
        emit Slashed(role, operator, reporter, slashed, insuranceShare, reason);
    }

    // ---------------------------------------------------------------- tiers

    function rewardWeight(address account) public view returns (uint256) {
        return stakeOf[account] + bondOf[Role.Relayer][account] + bondOf[Role.PirNode][account]
            + bondOf[Role.AspProver][account];
    }

    function stakedTier(address account) public view returns (uint8) {
        uint256 weight = rewardWeight(account);
        if (weight >= TIER4_STAKE) return 4;
        if (weight >= TIER3_STAKE) return 3;
        if (weight >= TIER2_STAKE) return 2;
        if (weight >= TIER1_STAKE) return 1;
        return 0;
    }

    function feeDiscountBps(address account) public view returns (uint256) {
        uint8 tier = stakedTier(account);
        if (tier == 4) return 7_500;
        if (tier == 3) return 5_000;
        if (tier == 2) return 2_500;
        if (tier == 1) return 1_000;
        return 0;
    }

    function inclusionPriority(address account) external view returns (uint8) {
        return stakedTier(account);
    }

    function pendingStakingRewards(address account) external view returns (uint256) {
        uint256 accumulated = (rewardWeight(account) * accRewardPerWeight) / ACC;
        uint256 pending = accumulated > rewardDebt[account] ? accumulated - rewardDebt[account] : 0;
        return accruedStakingRewards[account] + pending;
    }

    // ---------------------------------------------------------------- views

    function hubBalance() public view returns (uint256) {
        return _ephBalance();
    }

    function accountedBalance() public view returns (uint256) {
        return totalBonded + totalUnbonding + totalStaked + totalStakeUnbonding + totalRewardsAccrued
            + totalPendingWithdrawal + stakingRewardVault + insuranceVault;
    }

    // ---------------------------------------------------------------- reward index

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

    function _quotaForTier(uint8 tier) private pure returns (uint256) {
        if (tier == 4) return 128;
        if (tier == 3) return 32;
        if (tier == 2) return 8;
        if (tier == 1) return 2;
        return 0;
    }

    /// @notice Zero-fee settlements left in the current QUOTA_PERIOD for the account's current tier.
    ///         a per-period counter, never refilled by a stake or bond.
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

    // ---------------------------------------------------------------- token helpers

    function _ephBalance() private view returns (uint256) {
        (bool ok, bytes memory ret) = EPH.staticcall(abi.encodeWithSelector(0x70a08231, address(this)));
        if (!ok || ret.length < 32) revert TransferFailed();
        return abi.decode(ret, (uint256));
    }

    function _pullEph(address from, uint256 amount) private {
        _call(EPH, abi.encodeWithSelector(0x23b872dd, from, address(this), amount));
    }

    function _pushEph(address to, uint256 amount) private {
        _call(EPH, abi.encodeWithSelector(0xa9059cbb, to, amount));
    }

    function _pullERC20(address asset, address from, uint256 amount) private {
        _call(asset, abi.encodeWithSelector(0x23b872dd, from, address(this), amount));
    }

    function _pushERC20(address asset, address to, uint256 amount) private {
        _call(asset, abi.encodeWithSelector(0xa9059cbb, to, amount));
    }

    function _call(address target, bytes memory data) private {
        // an EIP-7702 delegated EOA has code 0xef0100 || delegate (23 bytes). It is an EOA,
        // not a token, and a delegate with an empty fallback would make any call "succeed".
        if (target.code.length == 0 || _isDelegatedEoa(target)) revert TransferFailed();
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) revert TransferFailed();
        if (ret.length != 0 && !(ret.length >= 32 && abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _isDelegatedEoa(address target) private view returns (bool) {
        if (target.code.length != 23) return false;
        bytes3 prefix;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            extcodecopy(target, ptr, 0, 3)
            prefix := mload(ptr)
        }
        return prefix == bytes3(0xef0100);
    }

    function _recover(bytes32 digest, bytes calldata sig) private pure returns (address) {
        if (sig.length != 65) revert BadEvidence();
        bytes32 r = bytes32(sig[0:32]);
        bytes32 s = bytes32(sig[32:64]);
        uint8 v = uint8(sig[64]);
        if (v < 27) v += 27;
        if (v != 27 && v != 28) revert BadEvidence();
        if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) revert BadEvidence();
        address signer = ecrecover(digest, v, r, s);
        if (signer == address(0)) revert BadEvidence();
        return signer;
    }

    uint256 private locked = 1;

    modifier nonReentrant() {
        if (locked != 1) revert Reentrant();
        locked = 2;
        _;
        locked = 1;
    }

    receive() external payable {
        revert BadValue();
    }
}
