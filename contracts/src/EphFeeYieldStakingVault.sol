// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "./interfaces/IERC20.sol";
import {SafeTransferLib} from "./libraries/SafeTransferLib.sol";
import {ReentrancyGuard} from "./utils/ReentrancyGuard.sol";

/// @title EphFeeYieldStakingVault
/// @notice Pillar 2 of the zero burn $EPH economic layer: stakers lock $EPH and earn
///         real fee yield in native ETH plus $EPH buyback-and-stake rewards.
/// @dev Synthetix-style dual reward accumulator indexed by lock-weighted stake.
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

    IERC20 public immutable ephToken;
    address public governance;
    address public feeRouter;

    uint256 public totalStaked; // principal $EPH held for stakers
    uint256 public totalWeight;
    uint256 public accEthPerWeight;
    uint256 public accEphPerWeight;
    uint256 public undistributedEth;
    uint256 public undistributedEph;
    uint256 public totalEthRewardsNotified;
    uint256 public totalEphRewardsNotified;
    uint256 public totalEthRewardsClaimed;
    uint256 public totalEphRewardsClaimed;
    uint256 public reservedEthRewards; // notified ETH not yet claimed
    uint256 public reservedEphRewards; // notified $EPH not yet claimed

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
    event GovernanceTransferred(address indexed previous, address indexed next);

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

    modifier onlyGovernance() {
        if (msg.sender != governance) revert NotGovernance();
        _;
    }

    constructor(IERC20 ephToken_, address governance_) {
        if (address(ephToken_) == address(0) || governance_ == address(0)) revert ZeroAddress();
        ephToken = ephToken_;
        governance = governance_;
    }

    function setFeeRouter(address feeRouter_) external onlyGovernance {
        if (feeRouter_ == address(0)) revert ZeroAddress();
        if (feeRouter != address(0)) revert AlreadySet();
        feeRouter = feeRouter_;
        emit FeeRouterSet(feeRouter_);
    }

    function transferGovernance(address next) external onlyGovernance {
        if (next == address(0)) revert ZeroAddress();
        emit GovernanceTransferred(governance, next);
        governance = next;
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
        if (amount > type(uint128).max) revert AmountTooLarge();
        _accrue(beneficiary);

        uint256 weight = (amount * tierWeightBps(tier)) / 10_000;
        if (weight > type(uint128).max) revert AmountTooLarge();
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
        _releaseUndistributed();

        ephToken.pullExact(payer, amount);
        emit Staked(beneficiary, positionId, amount, tier, weight, unlock);
    }

    function unstake(uint256 positionId) external nonReentrant returns (uint256 amount) {
        Position[] storage list = _positions[msg.sender];
        if (positionId >= list.length) revert PositionNotFound();
        Position storage p = list[positionId];
        if (!p.open) revert PositionClosed();
        if (block.timestamp < p.unlockTime) revert LockNotExpired(p.unlockTime);

        _accrue(msg.sender);
        amount = p.amount;
        uint256 weight = p.weight;
        p.open = false;

        totalStakedOf[msg.sender] -= amount;
        totalStaked -= amount;
        weightOf[msg.sender] -= weight;
        totalWeight -= weight;

        ephToken.safeTransfer(msg.sender, amount);
        emit Unstaked(msg.sender, positionId, amount);
    }

    function claimRewards() external nonReentrant returns (uint256 ethAmount, uint256 ephAmount) {
        _accrue(msg.sender);
        ethAmount = ethAccrued[msg.sender];
        ephAmount = ephAccrued[msg.sender];
        if (ethAmount == 0 && ephAmount == 0) revert ZeroAmount();

        ethAccrued[msg.sender] = 0;
        ephAccrued[msg.sender] = 0;
        reservedEthRewards -= ethAmount;
        reservedEphRewards -= ephAmount;
        totalEthRewardsClaimed += ethAmount;
        totalEphRewardsClaimed += ephAmount;

        if (ephAmount != 0) ephToken.safeTransfer(msg.sender, ephAmount);
        if (ethAmount != 0) {
            (bool ok,) = msg.sender.call{value: ethAmount}("");
            if (!ok) revert EthTransferFailed();
        }
        emit RewardsClaimed(msg.sender, ethAmount, ephAmount);
    }

    // --------------------------------------------------------------- rewards

    /// @notice Adds native ETH fee yield, split across stakers by lock weight.
    function notifyEthReward() external payable nonReentrant {
        if (msg.value == 0) revert ZeroAmount();
        uint256 amount = msg.value + undistributedEth;
        totalEthRewardsNotified += msg.value;
        _distributeEth(amount);
        emit EthRewardNotified(msg.sender, msg.value);
    }

    /// @notice Pulls $EPH buyback-and-stake rewards from the caller, split by lock weight.
    function notifyEphReward(uint256 amount) external nonReentrant {
        if (msg.sender != feeRouter && msg.sender != governance) revert NotRewardNotifier();
        if (amount == 0) revert ZeroAmount();
        uint256 total = amount + undistributedEph;
        totalEphRewardsNotified += amount;
        _distributeEph(total);
        ephToken.pullExact(msg.sender, amount);
        emit EphRewardNotified(msg.sender, amount);
    }

    // ----------------------------------------------------------------- views

    function earned(address user) external view returns (uint256 ethReward, uint256 ephReward) {
        uint256 w = weightOf[user];
        ethReward = ethAccrued[user] + (w * (accEthPerWeight - ethIndexPaid[user])) / ACC_PRECISION;
        ephReward = ephAccrued[user] + (w * (accEphPerWeight - ephIndexPaid[user])) / ACC_PRECISION;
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

    /// @dev Distributes rewards that arrived while stake weight was below MIN_UNDISTRIBUTED_RELEASE_WEIGHT.
    function _releaseUndistributed() internal {
        if (totalWeight < MIN_UNDISTRIBUTED_RELEASE_WEIGHT) return;
        uint256 ethAmount = undistributedEth;
        if (ethAmount != 0) {
            _distributeEth(ethAmount);
        }
        uint256 ephAmount = undistributedEph;
        if (ephAmount != 0) {
            _distributeEph(ephAmount);
        }
    }

    function _distributeEth(uint256 amount) internal {
        if (totalWeight < MIN_UNDISTRIBUTED_RELEASE_WEIGHT) {
            undistributedEth = amount;
            return;
        }
        uint256 delta = (amount * ACC_PRECISION) / totalWeight;
        if (delta == 0) {
            undistributedEth = amount;
            return;
        }
        undistributedEth = 0;
        accEthPerWeight += delta;
        reservedEthRewards += amount;
    }

    function _distributeEph(uint256 amount) internal {
        if (totalWeight < MIN_UNDISTRIBUTED_RELEASE_WEIGHT) {
            undistributedEph = amount;
            return;
        }
        uint256 delta = (amount * ACC_PRECISION) / totalWeight;
        if (delta == 0) {
            undistributedEph = amount;
            return;
        }
        undistributedEph = 0;
        accEphPerWeight += delta;
        reservedEphRewards += amount;
    }

    function _accrue(address user) internal {
        uint256 w = weightOf[user];
        ethAccrued[user] += (w * (accEthPerWeight - ethIndexPaid[user])) / ACC_PRECISION;
        ephAccrued[user] += (w * (accEphPerWeight - ephIndexPaid[user])) / ACC_PRECISION;
        ethIndexPaid[user] = accEthPerWeight;
        ephIndexPaid[user] = accEphPerWeight;
    }
}
