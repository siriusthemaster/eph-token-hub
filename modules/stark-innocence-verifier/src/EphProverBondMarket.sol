// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title EphProverBondMarket
/// @notice Supply-preserving proving market for post-BN254 hash-based innocence proofs.
///         Provers post slashable $EPH collateral. A proving fee paid in $EPH is split
///         40% to the active prover, 50% to stakingRewardVault (yield for $EPH stakers)
///         and 10% to insuranceVault. Slashing moves collateral into insuranceVault and a
///         reporter share held as pending withdrawal. Nothing is removed from supply.
///
///         Holders who stake $EPH unlock fee discounts and a priority proving quota.
///
///         Accounting: token balance equals
///           totalBonded + totalUnbonding + totalStaked + totalStakeUnbonding
///           + stakingRewardVault + insuranceVault + totalPendingWithdrawal + totalProverClaimable.
contract EphProverBondMarket {
    address public constant EPH = 0xc1A5D2A623C44408553Fe720570530e1710b9F46;
    uint256 public constant BPS = 10_000;
    uint256 public constant PROVER_FEE_BPS = 4_000;
    uint256 public constant STAKER_YIELD_BPS = 5_000;
    uint256 public constant INSURANCE_BPS = 1_000;
    uint256 public constant REPORTER_BPS = 5_000;

    uint256 public constant TIER1 = 2_000 ether;
    uint256 public constant TIER2 = 10_000 ether;
    uint256 public constant TIER3 = 100_000 ether;

    struct Unbond {
        uint256 amount;
        uint256 unlockAt;
    }

    IERC20Like public immutable token;
    address public immutable slasher;
    uint256 public immutable minBond;
    uint256 public immutable unbondDelay;
    uint256 public immutable slashBps;

    mapping(address => uint256) public bondOf;
    mapping(address => Unbond) public unbondOf;
    mapping(address => uint256) public proverClaimable;
    mapping(address => bool) public activeProver;

    mapping(address => uint256) public stakeOf;
    mapping(address => Unbond) public stakeUnbondOf;
    mapping(address => uint256) public priorityQuota;

    uint256 public totalBonded;
    uint256 public totalUnbonding;
    uint256 public totalStaked;
    uint256 public totalStakeUnbonding;
    uint256 public stakingRewardVault;
    uint256 public insuranceVault;
    uint256 public totalPendingWithdrawal;
    uint256 public totalProverClaimable;
    uint256 public totalFeesSettled;
    uint256 public totalSlashed;
    mapping(address => uint256) public pendingWithdrawal;

    event Bonded(address indexed prover, uint256 amount);
    event UnbondStarted(address indexed prover, uint256 amount, uint256 unlockAt);
    event UnbondWithdrawn(address indexed prover, uint256 amount);
    event FeeSettled(address indexed payer, address indexed prover, uint256 charged, uint256 toProver, uint256 toStakers, uint256 toInsurance);
    event Slashed(address indexed prover, uint256 amount, address indexed reporter);
    event Staked(address indexed holder, uint256 amount, uint256 tier);

    error NotSlasher();
    error BelowMinBond();
    error InsufficientBond();
    error UnbondPending();
    error NothingToWithdraw();
    error TooEarly();
    error InactiveProver();
    error TransferFailed();
    error ZeroAmount();
    error BadSlash();

    constructor(address token_, address slasher_, uint256 minBond_, uint256 unbondDelay_, uint256 slashBps_) {
        require(token_ != address(0) && slasher_ != address(0), "zero");
        require(slashBps_ > 0 && slashBps_ <= BPS, "slash");
        token = IERC20Like(token_);
        slasher = slasher_;
        minBond = minBond_;
        unbondDelay = unbondDelay_;
        slashBps = slashBps_;
    }

    function tierOf(address holder) public view returns (uint256) {
        uint256 s = stakeOf[holder];
        if (s >= TIER3) return 3;
        if (s >= TIER2) return 2;
        if (s >= TIER1) return 1;
        return 0;
    }

    function discountBps(address holder) public view returns (uint256) {
        uint256 t = tierOf(holder);
        if (t == 3) return 5_000;
        if (t == 2) return 2_500;
        if (t == 1) return 1_000;
        return 0;
    }

    function bond(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        _pull(msg.sender, amount);
        bondOf[msg.sender] += amount;
        totalBonded += amount;
        if (bondOf[msg.sender] >= minBond) activeProver[msg.sender] = true;
        emit Bonded(msg.sender, amount);
    }

    function startUnbond(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        if (unbondOf[msg.sender].amount != 0) revert UnbondPending();
        if (bondOf[msg.sender] < amount) revert InsufficientBond();
        bondOf[msg.sender] -= amount;
        totalBonded -= amount;
        totalUnbonding += amount;
        unbondOf[msg.sender] = Unbond(amount, block.timestamp + unbondDelay);
        if (bondOf[msg.sender] < minBond) activeProver[msg.sender] = false;
        emit UnbondStarted(msg.sender, amount, block.timestamp + unbondDelay);
    }

    function withdrawUnbond() external {
        Unbond memory u = unbondOf[msg.sender];
        if (u.amount == 0) revert NothingToWithdraw();
        if (block.timestamp < u.unlockAt) revert TooEarly();
        delete unbondOf[msg.sender];
        totalUnbonding -= u.amount;
        _push(msg.sender, u.amount);
        emit UnbondWithdrawn(msg.sender, u.amount);
    }

    function stake(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        _pull(msg.sender, amount);
        stakeOf[msg.sender] += amount;
        totalStaked += amount;
        uint256 t = tierOf(msg.sender);
        if (t == 1) priorityQuota[msg.sender] = 2;
        if (t == 2) priorityQuota[msg.sender] = 5;
        if (t == 3) priorityQuota[msg.sender] = 10;
        emit Staked(msg.sender, amount, t);
    }

    function startStakeUnbond(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        if (stakeUnbondOf[msg.sender].amount != 0) revert UnbondPending();
        if (stakeOf[msg.sender] < amount) revert InsufficientBond();
        stakeOf[msg.sender] -= amount;
        totalStaked -= amount;
        totalStakeUnbonding += amount;
        stakeUnbondOf[msg.sender] = Unbond(amount, block.timestamp + unbondDelay);
    }

    function withdrawStakeUnbond() external {
        Unbond memory u = stakeUnbondOf[msg.sender];
        if (u.amount == 0) revert NothingToWithdraw();
        if (block.timestamp < u.unlockAt) revert TooEarly();
        delete stakeUnbondOf[msg.sender];
        totalStakeUnbonding -= u.amount;
        _push(msg.sender, u.amount);
    }

    /// @notice Settle a proving fee. Priority quota, when available, makes the fee zero.
    function settleProvingFee(address prover, uint256 fee) external returns (uint256 charged) {
        if (!activeProver[prover] || bondOf[prover] < minBond) revert InactiveProver();
        if (fee == 0) revert ZeroAmount();
        if (priorityQuota[msg.sender] > 0) {
            priorityQuota[msg.sender] -= 1;
            charged = 0;
        } else {
            charged = fee - (fee * discountBps(msg.sender)) / BPS;
        }
        if (charged != 0) _pull(msg.sender, charged);
        uint256 toProver = (charged * PROVER_FEE_BPS) / BPS;
        uint256 toInsurance = (charged * INSURANCE_BPS) / BPS;
        uint256 toStakers = charged - toProver - toInsurance;
        proverClaimable[prover] += toProver;
        totalProverClaimable += toProver;
        stakingRewardVault += toStakers;
        insuranceVault += toInsurance;
        totalFeesSettled += charged;
        emit FeeSettled(msg.sender, prover, charged, toProver, toStakers, toInsurance);
    }

    function claimProverFees() external {
        uint256 amount = proverClaimable[msg.sender];
        if (amount == 0) revert NothingToWithdraw();
        proverClaimable[msg.sender] = 0;
        totalProverClaimable -= amount;
        _push(msg.sender, amount);
    }

    /// @notice Slash an active or unbonding prover. Reporter receives half of the slashed amount
    ///         as pending withdrawal; the rest stays in insuranceVault.
    function slash(address prover, address reporter) external returns (uint256 slashed) {
        if (msg.sender != slasher) revert NotSlasher();
        if (reporter == address(0)) revert BadSlash();
        uint256 bonded = bondOf[prover];
        uint256 unbonding = unbondOf[prover].amount;
        uint256 base = bonded + unbonding;
        if (base == 0) revert InsufficientBond();
        slashed = (base * slashBps) / BPS;
        if (slashed == 0) slashed = base;
        uint256 fromBond = slashed > bonded ? bonded : slashed;
        uint256 fromUnbond = slashed - fromBond;
        bondOf[prover] = bonded - fromBond;
        totalBonded -= fromBond;
        if (fromUnbond != 0) {
            unbondOf[prover].amount = unbonding - fromUnbond;
            totalUnbonding -= fromUnbond;
        }
        if (bondOf[prover] < minBond) activeProver[prover] = false;
        uint256 reporterShare = (slashed * REPORTER_BPS) / BPS;
        pendingWithdrawal[reporter] += reporterShare;
        totalPendingWithdrawal += reporterShare;
        insuranceVault += slashed - reporterShare;
        totalSlashed += slashed;
        emit Slashed(prover, slashed, reporter);
    }

    function withdrawPending() external {
        uint256 amount = pendingWithdrawal[msg.sender];
        if (amount == 0) revert NothingToWithdraw();
        pendingWithdrawal[msg.sender] = 0;
        totalPendingWithdrawal -= amount;
        _push(msg.sender, amount);
    }

    function accounted() public view returns (uint256) {
        return totalBonded + totalUnbonding + totalStaked + totalStakeUnbonding + stakingRewardVault + insuranceVault
            + totalPendingWithdrawal + totalProverClaimable;
    }

    function _pull(address from, uint256 amount) internal {
        (bool ok, bytes memory ret) = address(token).call(abi.encodeCall(IERC20Like.transferFrom, (from, address(this), amount)));
        if (!ok || (ret.length != 0 && !(ret.length >= 32 && abi.decode(ret, (bool))))) revert TransferFailed();
    }

    function _push(address to, uint256 amount) internal {
        (bool ok, bytes memory ret) = address(token).call(abi.encodeCall(IERC20Like.transfer, (to, amount)));
        if (!ok || (ret.length != 0 && !(ret.length >= 32 && abi.decode(ret, (bool))))) revert TransferFailed();
    }
}

interface IERC20Like {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}
