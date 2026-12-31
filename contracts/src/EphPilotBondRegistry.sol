// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "./interfaces/IERC20.sol";
import {SafeTransferLib} from "./libraries/SafeTransferLib.sol";
import {ReentrancyGuard} from "./utils/ReentrancyGuard.sol";

interface IInsuranceDepositSlashed {
    function depositSlashed(uint256 amount, bytes32 reasonId) external;
}

/// @title EphPilotBondRegistry
/// @notice Capped mainnet pilot of the slashable $EPH operator bond registry.
///         Same 5 roles, minimums and 7 day unbonding as EphOperatorBondRegistry, plus:
///         - a total bond cap (starts at 100,000 $EPH). Governance (a timelock) can raise it;
///           governance or the cap guardian (the Safe) can lower it, never below totalBonded.
///         - an allowlist. While allowlistEnabled, both the payer and the operator must be allowlisted.
///           Only governance can change the allowlist or turn it off.
///         - delayed slashing. Governance or the slasher requests a slash, the operator gets
///           SLASH_NOTICE_PERIOD to respond, and only then can the slash be executed, within
///           SLASH_EXECUTION_WINDOW. One slash takes at most maxSlashBps of the role bond.
///         100% of slashed $EPH goes to the insurance reserve. Nothing is burned.
/// @dev totalBonded counts active plus unbonding bonds, so the cap covers both.
contract EphPilotBondRegistry is ReentrancyGuard {
    using SafeTransferLib for IERC20;

    enum OperatorRole {
        RELAYER_8141_7702,
        PIR_NODE,
        ZK_PROVER_ASP,
        KEYSTORE_SYNC_RELAYER,
        XMSS_WITNESS
    }

    enum SlashState {
        NONE,
        PENDING,
        EXECUTED,
        CANCELLED,
        EXPIRED
    }

    struct SlashRequest {
        address operator;
        OperatorRole role;
        uint16 slashBps;
        bytes32 evidenceHash;
        uint64 requestedAt;
        uint64 executableAt;
        uint64 expiresAt;
        SlashState state;
        bytes32 challengeHash;
    }

    uint256 public constant ROLE_COUNT = 5;
    uint64 public constant UNBONDING_PERIOD = 7 days;
    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint256 public constant INITIAL_BOND_CAP = 100_000 ether;
    uint64 public constant SLASH_NOTICE_PERIOD = 3 days;
    uint64 public constant SLASH_EXECUTION_WINDOW = 7 days;
    uint16 public constant INITIAL_MAX_SLASH_BPS = 5_000;

    IERC20 public immutable ephToken;
    IInsuranceDepositSlashed public immutable insuranceVault;
    /// @notice The Safe that may lower the bond cap. It cannot raise the cap or change anything else.
    address public immutable capGuardian;

    address public governance;
    address public pendingGovernance;
    address public slasher;

    uint256 public bondCap;
    uint16 public maxSlashBps;
    bool public allowlistEnabled;
    mapping(address => bool) public allowlisted;

    mapping(uint8 => uint256) public minBondOf;
    mapping(address => mapping(uint8 => uint256)) public activeBondOf;
    mapping(address => mapping(uint8 => uint256)) public unbondingOf;
    mapping(address => mapping(uint8 => uint64)) public unbondAvailableAt;
    mapping(address => uint256) public totalBondedOf;
    mapping(address => uint256) public activeBondedOf;

    uint256 public totalBonded;
    uint256 public totalSlashed;

    uint256 public slashRequestCount;
    mapping(uint256 => SlashRequest) public slashRequests;
    /// @notice Pending slash request id plus one for (operator, role); 0 means none.
    mapping(address => mapping(uint8 => uint256)) public pendingSlashOf;

    event Bonded(address indexed operator, OperatorRole indexed role, uint256 amount, uint256 activeBond);
    event UnbondRequested(address indexed operator, OperatorRole indexed role, uint256 amount, uint64 availableAt);
    event UnbondCompleted(address indexed operator, OperatorRole indexed role, uint256 amount);
    event OperatorSlashed(
        address indexed operator,
        OperatorRole indexed role,
        uint256 slashedAmount,
        uint16 slashBps,
        bytes32 indexed evidenceHash
    );
    event MinBondSet(OperatorRole indexed role, uint256 minBond);
    event SlasherSet(address indexed slasher);
    event GovernanceTransferStarted(address indexed previous, address indexed next);
    event GovernanceTransferred(address indexed previous, address indexed next);
    event BondCapLowered(address indexed by, uint256 previousCap, uint256 newCap);
    event BondCapRaised(uint256 previousCap, uint256 newCap);
    event AllowlistSet(address indexed account, bool allowed);
    event AllowlistEnabledSet(bool enabled);
    event MaxSlashBpsSet(uint16 previousBps, uint16 newBps);
    event SlashRequested(
        uint256 indexed requestId,
        address indexed operator,
        OperatorRole indexed role,
        uint16 slashBps,
        bytes32 evidenceHash,
        uint64 executableAt,
        uint64 expiresAt
    );
    event SlashChallenged(uint256 indexed requestId, address indexed operator, bytes32 challengeHash);
    event SlashExecuted(uint256 indexed requestId, uint256 slashedAmount);
    event SlashCancelled(uint256 indexed requestId);
    event SlashExpired(uint256 indexed requestId);

    error NotGovernance();
    error NotSlasher();
    error NotCapAdmin();
    error NotOperator();
    error ZeroAddress();
    error ZeroAmount();
    error InvalidSlashBps();
    error UnbondPending();
    error NothingUnbonding();
    error UnbondingNotReady(uint64 availableAt);
    error InsufficientBond();
    error NotPendingGovernance();
    error NotAllowlisted(address account);
    error BondCapExceeded(uint256 totalAfter, uint256 cap);
    error CapNotLower(uint256 currentCap, uint256 newCap);
    error CapNotHigher(uint256 currentCap, uint256 newCap);
    error CapBelowTotalBonded(uint256 newCap, uint256 totalBonded);
    error MaxSlashNotLower(uint16 current, uint16 next);
    error SlashAlreadyPending(uint256 requestId);
    error SlashPending(uint256 requestId);
    error SlashNotPending(uint256 requestId);
    error SlashNoticeActive(uint64 executableAt);
    error SlashRequestExpired(uint64 expiresAt);
    error SlashNotExpired(uint64 expiresAt);

    modifier onlyGovernance() {
        if (msg.sender != governance) revert NotGovernance();
        _;
    }

    constructor(
        IERC20 ephToken_,
        address insuranceVault_,
        address governance_,
        address capGuardian_,
        address[] memory initialAllowlist
    ) {
        if (
            address(ephToken_) == address(0) || insuranceVault_ == address(0) || governance_ == address(0)
                || capGuardian_ == address(0)
        ) revert ZeroAddress();
        ephToken = ephToken_;
        insuranceVault = IInsuranceDepositSlashed(insuranceVault_);
        governance = governance_;
        slasher = governance_;
        capGuardian = capGuardian_;
        bondCap = INITIAL_BOND_CAP;
        maxSlashBps = INITIAL_MAX_SLASH_BPS;
        allowlistEnabled = true;
        for (uint256 i = 0; i < initialAllowlist.length; i++) {
            address a = initialAllowlist[i];
            if (a == address(0)) revert ZeroAddress();
            allowlisted[a] = true;
            emit AllowlistSet(a, true);
        }
        minBondOf[uint8(OperatorRole.RELAYER_8141_7702)] = 5_000 ether;
        minBondOf[uint8(OperatorRole.PIR_NODE)] = 5_000 ether;
        minBondOf[uint8(OperatorRole.ZK_PROVER_ASP)] = 10_000 ether;
        minBondOf[uint8(OperatorRole.KEYSTORE_SYNC_RELAYER)] = 5_000 ether;
        minBondOf[uint8(OperatorRole.XMSS_WITNESS)] = 5_000 ether;
    }

    // ------------------------------------------------------------ governance

    function setSlasher(address slasher_) external onlyGovernance {
        if (slasher_ == address(0)) revert ZeroAddress();
        slasher = slasher_;
        emit SlasherSet(slasher_);
    }

    function setMinBond(OperatorRole role, uint256 minBond) external onlyGovernance {
        if (minBond == 0) revert ZeroAmount();
        minBondOf[uint8(role)] = minBond;
        emit MinBondSet(role, minBond);
    }

    /// @notice Lowers the total bond cap. Callable by governance or the cap guardian (the Safe).
    function lowerBondCap(uint256 newCap) external {
        if (msg.sender != governance && msg.sender != capGuardian) revert NotCapAdmin();
        if (newCap >= bondCap) revert CapNotLower(bondCap, newCap);
        if (newCap < totalBonded) revert CapBelowTotalBonded(newCap, totalBonded);
        emit BondCapLowered(msg.sender, bondCap, newCap);
        bondCap = newCap;
    }

    /// @notice Raises the total bond cap. Only governance, which is the timelock.
    function raiseBondCap(uint256 newCap) external onlyGovernance {
        if (newCap <= bondCap) revert CapNotHigher(bondCap, newCap);
        emit BondCapRaised(bondCap, newCap);
        bondCap = newCap;
    }

    function setAllowlisted(address account, bool allowed) external onlyGovernance {
        if (account == address(0)) revert ZeroAddress();
        allowlisted[account] = allowed;
        emit AllowlistSet(account, allowed);
    }

    /// @notice Turns the allowlist off to open bonding to everyone, or back on.
    function setAllowlistEnabled(bool enabled) external onlyGovernance {
        allowlistEnabled = enabled;
        emit AllowlistEnabledSet(enabled);
    }

    /// @notice Lowers the maximum share of a role bond that one slash can take.
    function lowerMaxSlashBps(uint16 newBps) external onlyGovernance {
        if (newBps == 0 || newBps >= maxSlashBps) revert MaxSlashNotLower(maxSlashBps, newBps);
        emit MaxSlashBpsSet(maxSlashBps, newBps);
        maxSlashBps = newBps;
    }

    /// @notice Two-step governance transfer.
    function transferGovernance(address next) external onlyGovernance {
        if (next == address(0)) revert ZeroAddress();
        pendingGovernance = next;
        emit GovernanceTransferStarted(governance, next);
    }

    /// @notice Completes the transfer. A slasher that still points at the previous governance
    ///         moves to the new one, so a rotated-out key keeps no power.
    function acceptGovernance() external {
        if (msg.sender != pendingGovernance) revert NotPendingGovernance();
        address previous = governance;
        governance = msg.sender;
        pendingGovernance = address(0);
        if (slasher == previous) {
            slasher = msg.sender;
            emit SlasherSet(msg.sender);
        }
        emit GovernanceTransferred(previous, msg.sender);
    }

    // ------------------------------------------------------------------ bond

    function bond(OperatorRole role, uint256 amount) external nonReentrant {
        _bond(msg.sender, msg.sender, role, amount);
    }

    /// @notice Bonds `amount` $EPH pulled from msg.sender on behalf of `operator`.
    function bondFor(address operator, OperatorRole role, uint256 amount) external nonReentrant {
        if (operator == address(0)) revert ZeroAddress();
        _bond(msg.sender, operator, role, amount);
    }

    function _bond(address payer, address operator, OperatorRole role, uint256 amount) internal {
        if (amount == 0) revert ZeroAmount();
        if (allowlistEnabled) {
            if (!allowlisted[payer]) revert NotAllowlisted(payer);
            if (!allowlisted[operator]) revert NotAllowlisted(operator);
        }
        uint256 totalAfter = totalBonded + amount;
        if (totalAfter > bondCap) revert BondCapExceeded(totalAfter, bondCap);
        uint8 r = uint8(role);
        if (unbondingOf[operator][r] != 0) revert UnbondPending();
        activeBondOf[operator][r] += amount;
        activeBondedOf[operator] += amount;
        totalBondedOf[operator] += amount;
        totalBonded = totalAfter;
        ephToken.pullExact(payer, amount);
        emit Bonded(operator, role, amount, activeBondOf[operator][r]);
    }

    /// @notice Starts unbonding `amount` from the active bond of `role`. One pending unbond per role.
    function requestUnbond(OperatorRole role, uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        uint8 r = uint8(role);
        if (unbondingOf[msg.sender][r] != 0) revert UnbondPending();
        if (activeBondOf[msg.sender][r] < amount) revert InsufficientBond();
        activeBondOf[msg.sender][r] -= amount;
        activeBondedOf[msg.sender] -= amount;
        unbondingOf[msg.sender][r] = amount;
        uint64 availableAt = uint64(block.timestamp) + UNBONDING_PERIOD;
        unbondAvailableAt[msg.sender][r] = availableAt;
        emit UnbondRequested(msg.sender, role, amount, availableAt);
    }

    /// @notice Withdraws the pending unbond after the 7 day period. Blocked while a slash
    ///         request for this operator and role is pending, so an exit cannot outrun a slash.
    function completeUnbond(OperatorRole role) external nonReentrant returns (uint256 amount) {
        uint8 r = uint8(role);
        uint256 pendingSlash = pendingSlashOf[msg.sender][r];
        if (pendingSlash != 0) revert SlashPending(pendingSlash - 1);
        amount = unbondingOf[msg.sender][r];
        if (amount == 0) revert NothingUnbonding();
        uint64 availableAt = unbondAvailableAt[msg.sender][r];
        if (block.timestamp < availableAt) revert UnbondingNotReady(availableAt);

        unbondingOf[msg.sender][r] = 0;
        unbondAvailableAt[msg.sender][r] = 0;
        totalBondedOf[msg.sender] -= amount;
        totalBonded -= amount;
        ephToken.safeTransfer(msg.sender, amount);
        emit UnbondCompleted(msg.sender, role, amount);
    }

    // ----------------------------------------------------------------- slash

    /// @notice Opens a slash request. The slash can be executed only after SLASH_NOTICE_PERIOD.
    function requestSlash(address op, OperatorRole role, uint16 slashBps, bytes32 evidenceHash)
        external
        returns (uint256 requestId)
    {
        if (msg.sender != slasher && msg.sender != governance) revert NotSlasher();
        if (op == address(0)) revert ZeroAddress();
        if (slashBps == 0 || slashBps > maxSlashBps) revert InvalidSlashBps();
        uint8 r = uint8(role);
        uint256 existing = pendingSlashOf[op][r];
        if (existing != 0) revert SlashAlreadyPending(existing - 1);
        if (activeBondOf[op][r] + unbondingOf[op][r] == 0) revert InsufficientBond();

        requestId = slashRequestCount++;
        uint64 executableAt = uint64(block.timestamp) + SLASH_NOTICE_PERIOD;
        uint64 expiresAt = executableAt + SLASH_EXECUTION_WINDOW;
        slashRequests[requestId] = SlashRequest({
            operator: op,
            role: role,
            slashBps: slashBps,
            evidenceHash: evidenceHash,
            requestedAt: uint64(block.timestamp),
            executableAt: executableAt,
            expiresAt: expiresAt,
            state: SlashState.PENDING,
            challengeHash: bytes32(0)
        });
        pendingSlashOf[op][r] = requestId + 1;
        emit SlashRequested(requestId, op, role, slashBps, evidenceHash, executableAt, expiresAt);
    }

    /// @notice The operator records a response to a pending slash request during the notice period.
    ///         It does not stop the slash by itself; governance can cancel the request.
    function challengeSlash(uint256 requestId, bytes32 challengeHash) external {
        SlashRequest storage s = slashRequests[requestId];
        if (s.state != SlashState.PENDING) revert SlashNotPending(requestId);
        if (msg.sender != s.operator) revert NotOperator();
        s.challengeHash = challengeHash;
        emit SlashChallenged(requestId, msg.sender, challengeHash);
    }

    /// @notice Executes a pending slash after the notice period and before it expires.
    ///         Callable by the slasher or governance. 100% of the slashed $EPH goes to insurance.
    function executeSlash(uint256 requestId) external nonReentrant returns (uint256 slashedAmount) {
        if (msg.sender != slasher && msg.sender != governance) revert NotSlasher();
        SlashRequest storage s = slashRequests[requestId];
        if (s.state != SlashState.PENDING) revert SlashNotPending(requestId);
        if (block.timestamp < s.executableAt) revert SlashNoticeActive(s.executableAt);
        if (block.timestamp > s.expiresAt) revert SlashRequestExpired(s.expiresAt);

        address op = s.operator;
        uint8 r = uint8(s.role);
        uint16 slashBps = s.slashBps;
        if (slashBps > maxSlashBps) slashBps = maxSlashBps;
        uint256 active = activeBondOf[op][r];
        uint256 pending = unbondingOf[op][r];
        uint256 total = active + pending;
        if (total == 0) revert InsufficientBond();

        slashedAmount = (total * slashBps) / BPS_DENOMINATOR;
        if (slashedAmount == 0) revert ZeroAmount();

        uint256 fromActive = slashedAmount > active ? active : slashedAmount;
        uint256 fromPending = slashedAmount - fromActive;
        activeBondOf[op][r] = active - fromActive;
        activeBondedOf[op] -= fromActive;
        uint256 newPending = pending - fromPending;
        unbondingOf[op][r] = newPending;
        if (newPending == 0 && pending != 0) {
            unbondAvailableAt[op][r] = 0;
        }
        totalBondedOf[op] -= slashedAmount;
        totalBonded -= slashedAmount;
        totalSlashed += slashedAmount;

        s.state = SlashState.EXECUTED;
        pendingSlashOf[op][r] = 0;

        ephToken.safeApprove(address(insuranceVault), slashedAmount);
        insuranceVault.depositSlashed(slashedAmount, s.evidenceHash);
        ephToken.safeApprove(address(insuranceVault), 0);

        emit OperatorSlashed(op, s.role, slashedAmount, slashBps, s.evidenceHash);
        emit SlashExecuted(requestId, slashedAmount);
    }

    /// @notice Cancels a pending slash request. Only governance.
    function cancelSlash(uint256 requestId) external {
        if (msg.sender != governance) revert NotGovernance();
        SlashRequest storage s = slashRequests[requestId];
        if (s.state != SlashState.PENDING) revert SlashNotPending(requestId);
        s.state = SlashState.CANCELLED;
        pendingSlashOf[s.operator][uint8(s.role)] = 0;
        emit SlashCancelled(requestId);
    }

    /// @notice Clears a pending slash request that was not executed within its window. Anyone may call.
    function expireSlash(uint256 requestId) external {
        SlashRequest storage s = slashRequests[requestId];
        if (s.state != SlashState.PENDING) revert SlashNotPending(requestId);
        if (block.timestamp <= s.expiresAt) revert SlashNotExpired(s.expiresAt);
        s.state = SlashState.EXPIRED;
        pendingSlashOf[s.operator][uint8(s.role)] = 0;
        emit SlashExpired(requestId);
    }

    // ----------------------------------------------------------------- views

    function isActiveOperator(address op, OperatorRole role) external view returns (bool) {
        return activeBondOf[op][uint8(role)] >= minBondOf[uint8(role)];
    }

    function bondedBalance() external view returns (uint256) {
        return ephToken.balanceOf(address(this));
    }

    function remainingCap() external view returns (uint256) {
        return bondCap > totalBonded ? bondCap - totalBonded : 0;
    }

    function canBond(address account) external view returns (bool) {
        return !allowlistEnabled || allowlisted[account];
    }
}
