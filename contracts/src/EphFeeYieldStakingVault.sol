// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "./interfaces/IERC20.sol";
import {SafeTransferLib} from "./libraries/SafeTransferLib.sol";
import {ReentrancyGuard} from "./utils/ReentrancyGuard.sol";

/// @title EphFeeYieldStakingVault
/// @notice Pillar 2 of the zero burn $EPH economic layer: stakers lock $EPH and earn
///         real fee yield in native ETH plus $EPH buyback-and-stake rewards.
/// @dev Synthetix-style dual reward accumulator indexed by lock-weighted stake.
///      Every notified reward is streamed linearly over REWARD_DURATION: a stake that exists for one block earns one block of the
///      stream, so sandwiching a fee notification no longer pays. Rewards that arrive while
///      no stake exists, or that stream while no stake exists, are kept in `undistributed*`
///      and re-streamed when weight returns; nothing is dropped and nothing is burned.
///      Lock tiers: FLEXIBLE (0 days, 1.0x), LOCK_90D (90 days, 1.5x), LOCK_365D (365 days, 2.0x).
///      Principal is always returned in full on unstake after the lock expires; rewards are
///      paid from separately notified balances, so principal is never used as yield.
///      Undistributed rewards only release once totalWeight >= MIN_UNDISTRIBUTED_RELEASE_WEIGHT,
///      preventing 1-wei first-depositor accumulator inflation and flash-capture attacks.
///      Division remainders are retained in undistributedEth / undistributedEph so zero wei is lost.
contract EphFeeYieldStakingVault is ReentrancyGuard {
    using SafeTransferLib for IERC20;

    enum LockTier {
        FLEXIBLE,
        LOCK_90D,
        LOCK_365D
    }

    uint256 private constant ACC_PRECISION = 1e27;
    uint256 public constant MIN_UNDISTRIBUTED_RELEASE_WEIGHT = 1 ether;
    uint256 public constant WEIGHT_FLEXIBLE_BPS = 10_000;
    uint256 public constant WEIGHT_LOCK_90D_BPS = 15_000;
    uint256 public constant WEIGHT_LOCK_365D_BPS = 20_000;
    uint64 public constant LOCK_90D_DURATION = 90 days;
    uint64 public constant LOCK_365D_DURATION = 365 days;
    /// @notice Every notified reward is paid out linearly over this period.
    uint64 public constant REWARD_DURATION = 7 days;
    /// @notice FLEXIBLE stake counts toward the holder tier only after this warm-up.
    uint64 public constant TIER_WARMUP = 7 days;
    /// @notice Delay before a replacement fee router becomes effective.
    uint64 public constant ROUTER_CHANGE_DELAY = 2 days;

    IERC20 public immutable ephToken;
    address public governance;
    address public pendingGovernance;
    address public feeRouter;
    address public pendingFeeRouter;
    uint64 public pendingFeeRouterAt;

    uint256 public totalStaked; // principal $EPH held for stakers
    uint256 public totalWeight;
    uint256 public accEthPerWeight;
    uint256 public accEphPerWeight;
    uint256 public totalEthRewardsNotified;
    uint256 public totalEphRewardsNotified;
    uint256 public totalEthRewardsClaimed;
    uint256 public totalEphRewardsClaimed;
    uint256 public reservedEthRewards; // notified ETH not yet claimed (streaming, accrued and undistributed)
    uint256 public reservedEphRewards; // notified $EPH not yet claimed (streaming, accrued and undistributed)

    /// @dev Linear reward stream for one asset. `rateScaled` is reward * ACC_PRECISION per second.
    ///      `idleScaled` holds what streamed while totalWeight was zero plus the rate rounding
    ///      residual, `carryScaled` the index rounding remainder; both are paid out later.
    struct Stream {
        uint256 rateScaled;
        uint64 periodFinish;
        uint64 lastUpdate;
        uint256 carryScaled;
    }

    Stream public ethStream;
    Stream public ephStream;
    uint256 private _idleEthScaled;
    uint256 private _idleEphScaled;

    /// @dev Holder tier accounting: locked stake counts at once, FLEXIBLE only after TIER_WARMUP.
    struct Warmup {
        uint128 amount;
        uint64 maturesAt;
    }

    mapping(address => uint256) public lockedStakedOf;
    mapping(address => uint256) public seasonedFlexibleOf;
    mapping(address => Warmup) public warmingFlexibleOf;

    struct Position {
        uint128 amount;
        uint128 weight;
        uint64 startTime;
        uint64 unlockTime;
        LockTier tier;
        bool open;
    }

    mapping(address => Position[]) private _positions;
    mapping(address => uint256) public totalStakedOf;
    mapping(address => uint256) public weightOf;
    mapping(address => uint256) public ethAccrued;
    mapping(address => uint256) public ephAccrued;
    mapping(address => uint256) public ethIndexPaid;
    mapping(address => uint256) public ephIndexPaid;

    event Staked(address indexed user, uint256 indexed positionId, uint256 amount, LockTier tier, uint256 weight, uint64 unlockTime);
    event Unstaked(address indexed user, uint256 indexed positionId, uint256 amount);
    event RewardsClaimed(address indexed user, uint256 ethAmount, uint256 ephAmount);
    event EthRewardNotified(address indexed from, uint256 amount);
    event EphRewardNotified(address indexed from, uint256 amount);
    event FeeRouterSet(address indexed feeRouter);
    event FeeRouterProposed(address indexed feeRouter, uint64 effectiveAt);
    event GovernanceTransferStarted(address indexed previous, address indexed next);
    event GovernanceTransferred(address indexed previous, address indexed next);
    event ExcessSwept(address indexed to, uint256 ethAmount, uint256 ephAmount);

    error NotGovernance();
    error NotRewardNotifier();
    error ZeroAddress();
    error ZeroAmount();
    error AlreadySet();
    error PositionNotFound();
    error PositionClosed();
    error LockNotExpired(uint64 unlockTime);
    error EthTransferFailed();
    error AmountTooLarge();
    error NotPendingGovernance();
    error RouterChangeNotReady(uint64 effectiveAt);
    error NoPendingRouter();

    modifier onlyGovernance() {
        if (msg.sender != governance) revert NotGovernance();
        _;
    }

    constructor(IERC20 ephToken_, address governance_) {
        if (address(ephToken_) == address(0) || governance_ == address(0)) revert ZeroAddress();
        ephToken = ephToken_;
        governance = governance_;
    }

    /// @notice First wiring is immediate. Later changes go through proposeFeeRouter.
    function setFeeRouter(address feeRouter_) external onlyGovernance {
        if (feeRouter_ == address(0)) revert ZeroAddress();
        if (feeRouter != address(0)) revert AlreadySet();
        feeRouter = feeRouter_;
        emit FeeRouterSet(feeRouter_);
    }

    /// @notice Schedules a replacement fee router, effective after ROUTER_CHANGE_DELAY.
    function proposeFeeRouter(address feeRouter_) external onlyGovernance {
        if (feeRouter_ == address(0)) revert ZeroAddress();
        uint64 at = uint64(block.timestamp) + ROUTER_CHANGE_DELAY;
        pendingFeeRouter = feeRouter_;
        pendingFeeRouterAt = at;
        emit FeeRouterProposed(feeRouter_, at);
    }

    function acceptFeeRouter() external onlyGovernance {
        address next = pendingFeeRouter;
        if (next == address(0)) revert NoPendingRouter();
        if (block.timestamp < pendingFeeRouterAt) revert RouterChangeNotReady(pendingFeeRouterAt);
        feeRouter = next;
        pendingFeeRouter = address(0);
        pendingFeeRouterAt = 0;
        emit FeeRouterSet(next);
    }

    /// @notice Two-step governance transfer.
    function transferGovernance(address next) external onlyGovernance {
        if (next == address(0)) revert ZeroAddress();
        pendingGovernance = next;
        emit GovernanceTransferStarted(governance, next);
    }

    function acceptGovernance() external {
        if (msg.sender != pendingGovernance) revert NotPendingGovernance();
        emit GovernanceTransferred(governance, msg.sender);
        governance = msg.sender;
        pendingGovernance = address(0);
    }

    /// @notice Moves value that no staker or reward accounts for (direct transfers, forced ETH)
    ///         to `to`, normally the insurance reserve. Principal, notified rewards
    ///         and undistributed rewards can never be swept. Nothing is burned.
    function sweepExcess(address to) external onlyGovernance nonReentrant returns (uint256 ethAmount, uint256 ephAmount) {
        if (to == address(0)) revert ZeroAddress();
        _updateStreams();
        // reserved* already include undistributed rewards (notified minus claimed).
        uint256 ephLiab = totalStaked + reservedEphRewards;
        uint256 ephBal = ephToken.balanceOf(address(this));
        ephAmount = ephBal > ephLiab ? ephBal - ephLiab : 0;
        uint256 ethLiab = reservedEthRewards;
        ethAmount = address(this).balance > ethLiab ? address(this).balance - ethLiab : 0;
        // slither-disable-next-line incorrect-equality
        if (ethAmount == 0 && ephAmount == 0) revert ZeroAmount();
        if (ephAmount != 0) ephToken.safeTransfer(to, ephAmount);
        if (ethAmount != 0) {
            (bool ok,) = to.call{value: ethAmount}("");
            if (!ok) revert EthTransferFailed();
        }
        emit ExcessSwept(to, ethAmount, ephAmount);
    }

    // ----------------------------------------------------------------- stake

    function stake(uint256 amount, LockTier tier) external nonReentrant returns (uint256 positionId) {
        return _stake(msg.sender, msg.sender, amount, tier);
    }

    /// @notice Stakes `amount` $EPH pulled from msg.sender on behalf of `beneficiary`
    ///         (used by EphV4HookZap for atomic ETH -> $EPH -> Stake).
    function stakeFor(address beneficiary, uint256 amount, LockTier tier)
        external
        nonReentrant
        returns (uint256 positionId)
    {
        if (beneficiary == address(0)) revert ZeroAddress();
        return _stake(msg.sender, beneficiary, amount, tier);
    }

    function _stake(address payer, address beneficiary, uint256 amount, LockTier tier)
        internal
        returns (uint256 positionId)
    {
        if (amount == 0) revert ZeroAmount();
        uint256 weight = (amount * tierWeightBps(tier)) / 10_000;
        if (amount > type(uint128).max || weight > type(uint128).max) revert AmountTooLarge();
        _updateStreams();
        _accrue(beneficiary);
        uint64 unlock = uint64(block.timestamp) + tierDuration(tier);

        positionId = _positions[beneficiary].length;
        _positions[beneficiary].push(
            Position({
                amount: uint128(amount),
                weight: uint128(weight),
                startTime: uint64(block.timestamp),
                unlockTime: unlock,
                tier: tier,
                open: true
            })
        );

        totalStakedOf[beneficiary] += amount;
        totalStaked += amount;
        weightOf[beneficiary] += weight;
        totalWeight += weight;
        _addTierStake(beneficiary, amount, tier);
        _restreamIdle();
        ephToken.pullExact(payer, amount);
        emit Staked(beneficiary, positionId, amount, tier, weight, unlock);
    }

    function unstake(uint256 positionId) external nonReentrant returns (uint256 amount) {
        Position[] storage list = _positions[msg.sender];
        if (positionId >= list.length) revert PositionNotFound();
        Position storage p = list[positionId];
        if (!p.open) revert PositionClosed();
        if (block.timestamp < p.unlockTime) revert LockNotExpired(p.unlockTime);

        _updateStreams();
        _accrue(msg.sender);
        amount = p.amount;
        uint256 weight = p.weight;
        p.open = false;
        _removeTierStake(msg.sender, amount, p.tier);

        totalStakedOf[msg.sender] -= amount;
        totalStaked -= amount;
        weightOf[msg.sender] -= weight;
        totalWeight -= weight;

        ephToken.safeTransfer(msg.sender, amount);
        emit Unstaked(msg.sender, positionId, amount);
    }

    function claimRewards() external nonReentrant returns (uint256 ethAmount, uint256 ephAmount) {
        return _claim(msg.sender);
    }

    /// @notice Claims to another address, for stakers that cannot receive ETH.
    function claimRewardsTo(address to) external nonReentrant returns (uint256 ethAmount, uint256 ephAmount) {
        if (to == address(0)) revert ZeroAddress();
        return _claim(to);
    }

    function _claim(address to) internal returns (uint256 ethAmount, uint256 ephAmount) {
        _updateStreams();
        _accrue(msg.sender);
        ethAmount = ethAccrued[msg.sender];
        ephAmount = ephAccrued[msg.sender];
        // slither-disable-next-line incorrect-equality
        if (ethAmount == 0 && ephAmount == 0) revert ZeroAmount();

        ethAccrued[msg.sender] = 0;
        ephAccrued[msg.sender] = 0;
        reservedEthRewards -= ethAmount;
        reservedEphRewards -= ephAmount;
        totalEthRewardsClaimed += ethAmount;
        totalEphRewardsClaimed += ephAmount;

        if (ephAmount != 0) ephToken.safeTransfer(to, ephAmount);
        if (ethAmount != 0) {
            (bool ok,) = to.call{value: ethAmount}("");
            if (!ok) revert EthTransferFailed();
        }
        emit RewardsClaimed(msg.sender, ethAmount, ephAmount);
    }

    // --------------------------------------------------------------- rewards

    /// @notice Adds native ETH fee yield, streamed to stakers by lock weight over REWARD_DURATION.
    function notifyEthReward() external payable nonReentrant {
        if (msg.value == 0) revert ZeroAmount();
        _updateStreams();
        totalEthRewardsNotified += msg.value;
        reservedEthRewards += msg.value;
        _idleEthScaled += msg.value * ACC_PRECISION;
        _restreamIdle();
        emit EthRewardNotified(msg.sender, msg.value);
    }

    /// @notice Pulls $EPH buyback-and-stake rewards from the caller, streamed by lock weight.
    function notifyEphReward(uint256 amount) external nonReentrant {
        if (msg.sender != feeRouter && msg.sender != governance) revert NotRewardNotifier();
        if (amount == 0) revert ZeroAmount();
        _updateStreams();
        totalEphRewardsNotified += amount;
        reservedEphRewards += amount;
        _idleEphScaled += amount * ACC_PRECISION;
        _restreamIdle();
        ephToken.pullExact(msg.sender, amount);
        emit EphRewardNotified(msg.sender, amount);
    }

    // ----------------------------------------------------------------- views

    function earned(address user) external view returns (uint256 ethReward, uint256 ephReward) {
        uint256 w = weightOf[user];
        (uint256 accEth,) = _previewAcc(ethStream, accEthPerWeight);
        (uint256 accEph,) = _previewAcc(ephStream, accEphPerWeight);
        ethReward = ethAccrued[user] + (w * (accEth - ethIndexPaid[user])) / ACC_PRECISION;
        ephReward = ephAccrued[user] + (w * (accEph - ephIndexPaid[user])) / ACC_PRECISION;
    }

    /// @notice Notified ETH that is not (yet) streaming to anyone because no stake existed.
    ///         Counted inside reservedEthRewards; reported separately for compatibility.
    function undistributedEth() public view returns (uint256) {
        return _idleEthScaled / ACC_PRECISION;
    }

    function undistributedEph() public view returns (uint256) {
        return _idleEphScaled / ACC_PRECISION;
    }

    /// @notice Stake that counts toward the holder tier: locked positions at once, FLEXIBLE
    ///         positions only after TIER_WARMUP. Never more than totalStakedOf.
    function tierStakeOf(address user) external view returns (uint256) {
        Warmup memory w = warmingFlexibleOf[user];
        uint256 matured = block.timestamp >= w.maturesAt ? w.amount : 0;
        return lockedStakedOf[user] + seasonedFlexibleOf[user] + matured;
    }

    function positionCount(address user) external view returns (uint256) {
        return _positions[user].length;
    }

    function positionAt(address user, uint256 positionId)
        external
        view
        returns (uint256 amount, uint256 weight, uint64 startTime, uint64 unlockTime, LockTier tier, bool open)
    {
        if (positionId >= _positions[user].length) revert PositionNotFound();
        Position storage p = _positions[user][positionId];
        return (p.amount, p.weight, p.startTime, p.unlockTime, p.tier, p.open);
    }

    function tierWeightBps(LockTier tier) public pure returns (uint256) {
        if (tier == LockTier.LOCK_90D) return WEIGHT_LOCK_90D_BPS;
        if (tier == LockTier.LOCK_365D) return WEIGHT_LOCK_365D_BPS;
        return WEIGHT_FLEXIBLE_BPS;
    }

    function tierDuration(LockTier tier) public pure returns (uint64) {
        if (tier == LockTier.LOCK_90D) return LOCK_90D_DURATION;
        if (tier == LockTier.LOCK_365D) return LOCK_365D_DURATION;
        return 0;
    }

    // -------------------------------------------------------------- internal

    /// @dev Index growth that `stream` would add up to now, plus the new carry remainder.
    function _previewAcc(Stream memory st, uint256 acc) internal view returns (uint256, uint256) {
        uint64 t = block.timestamp < st.periodFinish ? uint64(block.timestamp) : st.periodFinish;
        if (t <= st.lastUpdate || totalWeight < MIN_UNDISTRIBUTED_RELEASE_WEIGHT) return (acc, st.carryScaled);
        uint256 emitted = uint256(t - st.lastUpdate) * st.rateScaled + st.carryScaled;
        uint256 delta = emitted / totalWeight;
        // slither-disable-next-line divide-before-multiply
        return (acc + delta, emitted - delta * totalWeight);
    }

    function _updateStreams() internal {
        accEthPerWeight = _updateStream(ethStream, accEthPerWeight, true);
        accEphPerWeight = _updateStream(ephStream, accEphPerWeight, false);
    }

    function _updateStream(Stream storage st, uint256 acc, bool isEth) internal returns (uint256) {
        uint64 t = block.timestamp < st.periodFinish ? uint64(block.timestamp) : st.periodFinish;
        if (t <= st.lastUpdate) return acc;
        uint256 emitted = uint256(t - st.lastUpdate) * st.rateScaled;
        st.lastUpdate = t;
        if (totalWeight < MIN_UNDISTRIBUTED_RELEASE_WEIGHT) {
            // Weight below dust threshold: keep it for the next stream instead of losing it.
            if (isEth) _idleEthScaled += emitted;
            else _idleEphScaled += emitted;
            return acc;
        }
        emitted += st.carryScaled;
        uint256 delta = emitted / totalWeight;
        // slither-disable-next-line divide-before-multiply
        st.carryScaled = emitted - delta * totalWeight;
        return acc + delta;
    }

    /// @dev Folds idle rewards and the unstreamed rest of the current period into a fresh
    ///      REWARD_DURATION stream. Called after _updateStreams, only while weight exists.
    function _restreamIdle() internal {
        if (totalWeight < MIN_UNDISTRIBUTED_RELEASE_WEIGHT) return;
        if (_idleEthScaled != 0) _idleEthScaled = _restream(ethStream, _idleEthScaled);
        if (_idleEphScaled != 0) _idleEphScaled = _restream(ephStream, _idleEphScaled);
    }

    function _restream(Stream storage st, uint256 addScaled) internal returns (uint256 residualScaled) {
        uint256 total = addScaled;
        if (block.timestamp < st.periodFinish) total += uint256(st.periodFinish - block.timestamp) * st.rateScaled;
        uint256 rate = total / REWARD_DURATION;
        st.rateScaled = rate;
        st.lastUpdate = uint64(block.timestamp);
        st.periodFinish = uint64(block.timestamp) + REWARD_DURATION;
        // slither-disable-next-line divide-before-multiply
        residualScaled = total - rate * REWARD_DURATION; // < REWARD_DURATION scaled units, re-streamed next time
    }

    function _addTierStake(address user, uint256 amount, LockTier tier) internal {
        if (tier != LockTier.FLEXIBLE) {
            lockedStakedOf[user] += amount;
            return;
        }
        Warmup storage w = warmingFlexibleOf[user];
        if (w.amount != 0 && block.timestamp >= w.maturesAt) {
            seasonedFlexibleOf[user] += w.amount;
            w.amount = 0;
        }
        // amount fits in uint128 (checked in stake); the sum of one user's warming stake is bounded by supply.
        w.amount += uint128(amount);
        w.maturesAt = uint64(block.timestamp) + TIER_WARMUP;
    }

    function _removeTierStake(address user, uint256 amount, LockTier tier) internal {
        if (tier != LockTier.FLEXIBLE) {
            lockedStakedOf[user] -= amount;
            return;
        }
        Warmup storage w = warmingFlexibleOf[user];
        uint256 fromWarm = amount > w.amount ? w.amount : amount;
        w.amount -= uint128(fromWarm);
        seasonedFlexibleOf[user] -= amount - fromWarm;
    }

    function _accrue(address user) internal {
        uint256 w = weightOf[user];
        ethAccrued[user] += (w * (accEthPerWeight - ethIndexPaid[user])) / ACC_PRECISION;
        ephAccrued[user] += (w * (accEphPerWeight - ephIndexPaid[user])) / ACC_PRECISION;
        ethIndexPaid[user] = accEthPerWeight;
        ephIndexPaid[user] = accEphPerWeight;
    }
}
