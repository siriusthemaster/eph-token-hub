// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "./interfaces/IERC20.sol";
import {SafeTransferLib} from "./libraries/SafeTransferLib.sol";
import {ReentrancyGuard} from "./utils/ReentrancyGuard.sol";

/// @title EphInsuranceReserveVault
/// @notice Pillar 4 of the zero burn $EPH economic layer: protocol-owned on-chain
///         slashing insurance and liquidity reserve.
/// @dev Receives 100% of slashed operator $EPH bonds from the bond registry and the
///      10% insurance share of protocol fees from the fee router (in $EPH and ETH).
///      Compensation claims are queued by governance or the guardian and executable only
///      after CLAIM_DELAY. the cap is cumulative, at most
///      MAX_CLAIM_BPS of the asset per CLAIM_WINDOW, measured against the balance before
///      this window's payouts, so many small claims cannot drain the reserve in one block. Tokens only ever move between accounts; nothing in this
///      contract can reduce the $EPH total supply.
contract EphInsuranceReserveVault is ReentrancyGuard {
    using SafeTransferLib for IERC20;

    uint256 public constant MAX_CLAIM_BPS = 1_000; // 10% of vault per claim
    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint64 public constant CLAIM_DELAY = 2 days;
    uint64 public constant CLAIM_WINDOW = 7 days;
    uint64 public constant WIRING_CHANGE_DELAY = 2 days;

    IERC20 public immutable ephToken;
    address public governance;
    address public pendingGovernance;
    address public guardian;
    address public bondRegistry;
    address public feeRouter;
    address public pendingBondRegistry;
    uint64 public pendingBondRegistryAt;
    address public pendingFeeRouter;
    uint64 public pendingFeeRouterAt;

    /// @dev Rolling claim window per asset (index 0 = $EPH, 1 = ETH).
    uint64[2] public windowStart;
    uint256[2] public paidInWindow;

    uint256 public totalSlashedEPH;
    uint256 public totalFeeReserveEPH;
    uint256 public totalEthReserve;
    uint256 public totalClaimsPaid; // $EPH claims paid
    uint256 public totalEthClaimsPaid;
    uint256 public claimCount;

    struct Claim {
        address recipient;
        uint256 amount;
        bool isEth;
        bytes32 reasonId;
        uint64 queuedAt;
        uint64 executableAt;
        bool executed;
        bool cancelled;
    }

    mapping(uint256 => Claim) public claims;

    event BondRegistrySet(address indexed bondRegistry);
    event FeeRouterSet(address indexed feeRouter);
    event GuardianSet(address indexed guardian);
    event GovernanceTransferStarted(address indexed previous, address indexed next);
    event GovernanceTransferred(address indexed previous, address indexed next);
    event BondRegistryProposed(address indexed bondRegistry, uint64 effectiveAt);
    event FeeRouterProposed(address indexed feeRouter, uint64 effectiveAt);
    event SlashedDeposited(address indexed from, uint256 amount, bytes32 indexed reasonId);
    event FeeReserveDeposited(address indexed from, uint256 amount);
    event EthReserveReceived(address indexed from, uint256 amount);
    event ClaimQueued(
        uint256 indexed claimId, address indexed recipient, uint256 amount, bool isEth, bytes32 reasonId, uint64 executableAt
    );
    event ClaimExecuted(uint256 indexed claimId, address indexed recipient, uint256 amount, bool isEth);
    event ClaimCancelled(uint256 indexed claimId);

    error NotGovernance();
    error NotGuardianOrGovernance();
    error NotBondRegistry();
    error NotFeeRouter();
    error ZeroAddress();
    error ZeroAmount();
    error AlreadySet();
    error ClaimNotFound();
    error ClaimClosed();
    error ClaimTimelocked(uint64 executableAt);
    error ClaimExceedsCap(uint256 amount, uint256 cap);
    error EthTransferFailed();
    error NotPendingGovernance();
    error WiringChangeNotReady(uint64 effectiveAt);
    error NoPendingWiring();

    modifier onlyGovernance() {
        if (msg.sender != governance) revert NotGovernance();
        _;
    }

    constructor(IERC20 ephToken_, address governance_) {
        if (address(ephToken_) == address(0) || governance_ == address(0)) revert ZeroAddress();
        ephToken = ephToken_;
        governance = governance_;
        guardian = governance_;
    }

    // ---------------------------------------------------------------- wiring

    function setBondRegistry(address bondRegistry_) external onlyGovernance {
        if (bondRegistry_ == address(0)) revert ZeroAddress();
        if (bondRegistry != address(0)) revert AlreadySet();
        bondRegistry = bondRegistry_;
        emit BondRegistrySet(bondRegistry_);
    }

    function setFeeRouter(address feeRouter_) external onlyGovernance {
        if (feeRouter_ == address(0)) revert ZeroAddress();
        if (feeRouter != address(0)) revert AlreadySet();
        feeRouter = feeRouter_;
        emit FeeRouterSet(feeRouter_);
    }

    /// @notice Schedules a replacement bond registry. First wiring uses setBondRegistry.
    function proposeBondRegistry(address bondRegistry_) external onlyGovernance {
        if (bondRegistry_ == address(0)) revert ZeroAddress();
        uint64 at = uint64(block.timestamp) + WIRING_CHANGE_DELAY;
        pendingBondRegistry = bondRegistry_;
        pendingBondRegistryAt = at;
        emit BondRegistryProposed(bondRegistry_, at);
    }

    function acceptBondRegistry() external onlyGovernance {
        address next = pendingBondRegistry;
        if (next == address(0)) revert NoPendingWiring();
        if (block.timestamp < pendingBondRegistryAt) revert WiringChangeNotReady(pendingBondRegistryAt);
        bondRegistry = next;
        pendingBondRegistry = address(0);
        pendingBondRegistryAt = 0;
        emit BondRegistrySet(next);
    }

    /// @notice Schedules a replacement fee router. First wiring uses setFeeRouter.
    function proposeFeeRouter(address feeRouter_) external onlyGovernance {
        if (feeRouter_ == address(0)) revert ZeroAddress();
        uint64 at = uint64(block.timestamp) + WIRING_CHANGE_DELAY;
        pendingFeeRouter = feeRouter_;
        pendingFeeRouterAt = at;
        emit FeeRouterProposed(feeRouter_, at);
    }

    function acceptFeeRouter() external onlyGovernance {
        address next = pendingFeeRouter;
        if (next == address(0)) revert NoPendingWiring();
        if (block.timestamp < pendingFeeRouterAt) revert WiringChangeNotReady(pendingFeeRouterAt);
        feeRouter = next;
        pendingFeeRouter = address(0);
        pendingFeeRouterAt = 0;
        emit FeeRouterSet(next);
    }

    function setGuardian(address guardian_) external onlyGovernance {
        if (guardian_ == address(0)) revert ZeroAddress();
        guardian = guardian_;
        emit GuardianSet(guardian_);
    }

    /// @notice Two-step governance transfer.
    function transferGovernance(address next) external onlyGovernance {
        if (next == address(0)) revert ZeroAddress();
        pendingGovernance = next;
        emit GovernanceTransferStarted(governance, next);
    }

    /// @notice Completes the transfer. A guardian that is still the previous governance key
    ///         moves to the new one, so a rotated-out key keeps no claim power.
    function acceptGovernance() external {
        if (msg.sender != pendingGovernance) revert NotPendingGovernance();
        address previous = governance;
        governance = msg.sender;
        pendingGovernance = address(0);
        if (guardian == previous) {
            guardian = msg.sender;
            emit GuardianSet(msg.sender);
        }
        emit GovernanceTransferred(previous, msg.sender);
    }

    // -------------------------------------------------------------- deposits

    /// @notice Pulls `amount` slashed $EPH from the bond registry. Only the registry may call.
    function depositSlashed(uint256 amount, bytes32 reasonId) external nonReentrant {
        if (msg.sender != bondRegistry) revert NotBondRegistry();
        if (amount == 0) revert ZeroAmount();
        ephToken.pullExact(msg.sender, amount);
        totalSlashedEPH += amount;
        emit SlashedDeposited(msg.sender, amount, reasonId);
    }

    /// @notice Pulls `amount` $EPH fee reserve from the fee router. Only the router may call.
    function depositFeeReserve(uint256 amount) external nonReentrant {
        if (msg.sender != feeRouter) revert NotFeeRouter();
        if (amount == 0) revert ZeroAmount();
        ephToken.pullExact(msg.sender, amount);
        totalFeeReserveEPH += amount;
        emit FeeReserveDeposited(msg.sender, amount);
    }

    /// @notice Accepts native ETH fee reserve (from the fee router or direct top-ups).
    receive() external payable {
        if (msg.value == 0) revert ZeroAmount();
        totalEthReserve += msg.value;
        emit EthReserveReceived(msg.sender, msg.value);
    }

    // ---------------------------------------------------------------- claims

    /// @notice Queues a griefing compensation claim. Executable after CLAIM_DELAY.
    function queueClaim(address recipient, uint256 amount, bool isEth, bytes32 reasonId)
        external
        returns (uint256 claimId)
    {
        if (msg.sender != guardian && msg.sender != governance) revert NotGuardianOrGovernance();
        if (recipient == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        claimId = claimCount++;
        uint64 executableAt = uint64(block.timestamp) + CLAIM_DELAY;
        claims[claimId] = Claim({
            recipient: recipient,
            amount: amount,
            isEth: isEth,
            reasonId: reasonId,
            queuedAt: uint64(block.timestamp),
            executableAt: executableAt,
            executed: false,
            cancelled: false
        });
        emit ClaimQueued(claimId, recipient, amount, isEth, reasonId, executableAt);
    }

    /// @notice Executes a queued claim after the timelock, enforcing the per-claim cap.
    function executeClaim(uint256 claimId) external nonReentrant {
        if (msg.sender != guardian && msg.sender != governance) revert NotGuardianOrGovernance();
        if (claimId >= claimCount) revert ClaimNotFound();
        Claim storage c = claims[claimId];
        if (c.executed || c.cancelled) revert ClaimClosed();
        if (block.timestamp < c.executableAt) revert ClaimTimelocked(c.executableAt);

        uint256 i = c.isEth ? 1 : 0;
        if (block.timestamp >= uint256(windowStart[i]) + CLAIM_WINDOW) {
            windowStart[i] = uint64(block.timestamp);
            paidInWindow[i] = 0;
        }
        uint256 cap = claimCap(c.isEth);
        if (c.amount > cap) revert ClaimExceedsCap(c.amount, cap);
        paidInWindow[i] += c.amount;

        c.executed = true;
        if (c.isEth) {
            totalEthClaimsPaid += c.amount;
            (bool ok,) = c.recipient.call{value: c.amount}("");
            if (!ok) revert EthTransferFailed();
        } else {
            totalClaimsPaid += c.amount;
            ephToken.safeTransfer(c.recipient, c.amount);
        }
        emit ClaimExecuted(claimId, c.recipient, c.amount, c.isEth);
    }

    function cancelClaim(uint256 claimId) external {
        if (msg.sender != guardian && msg.sender != governance) revert NotGuardianOrGovernance();
        if (claimId >= claimCount) revert ClaimNotFound();
        Claim storage c = claims[claimId];
        if (c.executed || c.cancelled) revert ClaimClosed();
        c.cancelled = true;
        emit ClaimCancelled(claimId);
    }

    // ----------------------------------------------------------------- views

    /// @notice Largest claim in the given asset that can execute now: MAX_CLAIM_BPS of the
    ///         balance before this window's payouts, minus what this window already paid.
    function claimCap(bool isEth) public view returns (uint256) {
        uint256 i = isEth ? 1 : 0;
        uint256 paid = block.timestamp >= uint256(windowStart[i]) + CLAIM_WINDOW ? 0 : paidInWindow[i];
        uint256 bal = isEth ? address(this).balance : ephToken.balanceOf(address(this));
        return windowCapFor(bal, paid);
    }

    /// @notice Pure window cap: MAX_CLAIM_BPS of (balance + paid in window) minus paid in window.
    function windowCapFor(uint256 balance, uint256 paid) public pure returns (uint256) {
        uint256 limit = ((balance + paid) * MAX_CLAIM_BPS) / BPS_DENOMINATOR;
        return limit > paid ? limit - paid : 0;
    }

    /// @notice Current $EPH held by the reserve.
    function ephBalance() external view returns (uint256) {
        return ephToken.balanceOf(address(this));
    }
}
