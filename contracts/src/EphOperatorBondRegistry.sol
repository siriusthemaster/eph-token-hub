// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "./interfaces/IERC20.sol";
import {SafeTransferLib} from "./libraries/SafeTransferLib.sol";
import {ReentrancyGuard} from "./utils/ReentrancyGuard.sol";

interface IInsuranceDepositSlashed {
    function depositSlashed(uint256 amount, bytes32 reasonId) external;
}

/// @title EphOperatorBondRegistry
/// @notice Pillar 1 of the zero burn $EPH economic layer: mandatory slashable $EPH bonds
///         for the 5 network operator roles.
/// @dev Unbonding takes UNBONDING_PERIOD. Slashing removes slashBps of the operator's
///      bonded $EPH for that role (active plus pending unbond, so requesting unbond does
///      not escape a slash) and routes 100% of the slashed amount to the insurance
///      reserve through depositSlashed. Slashed $EPH is never removed from supply.
contract EphOperatorBondRegistry is ReentrancyGuard {
    using SafeTransferLib for IERC20;

    enum OperatorRole {
        RELAYER_8141_7702,
        PIR_NODE,
        ZK_PROVER_ASP,
        KEYSTORE_SYNC_RELAYER,
        XMSS_WITNESS
    }

    uint256 public constant ROLE_COUNT = 5;
    uint64 public constant UNBONDING_PERIOD = 7 days;
    uint256 public constant BPS_DENOMINATOR = 10_000;

    IERC20 public immutable ephToken;
    IInsuranceDepositSlashed public immutable insuranceVault;
    address public governance;
    address public pendingGovernance;
    address public slasher;

    mapping(uint8 => uint256) public minBondOf;
    mapping(address => mapping(uint8 => uint256)) public activeBondOf;
    mapping(address => mapping(uint8 => uint256)) public unbondingOf;
    mapping(address => mapping(uint8 => uint64)) public unbondAvailableAt;
    mapping(address => uint256) public totalBondedOf;
    /// @notice Active (not unbonding) bond across all roles; used for the holder tier.
    mapping(address => uint256) public activeBondedOf;

    uint256 public totalBonded;
    uint256 public totalSlashed;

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

    error NotGovernance();
    error NotSlasher();
    error ZeroAddress();
    error ZeroAmount();
    error InvalidSlashBps();
    error UnbondPending();
    error NothingUnbonding();
    error UnbondingNotReady(uint64 availableAt);
    error InsufficientBond();
    error NotPendingGovernance();

    modifier onlyGovernance() {
        if (msg.sender != governance) revert NotGovernance();
        _;
    }

    constructor(IERC20 ephToken_, address insuranceVault_, address governance_) {
        if (address(ephToken_) == address(0) || insuranceVault_ == address(0) || governance_ == address(0)) {
            revert ZeroAddress();
        }
        ephToken = ephToken_;
        insuranceVault = IInsuranceDepositSlashed(insuranceVault_);
        governance = governance_;
        slasher = governance_;
        minBondOf[uint8(OperatorRole.RELAYER_8141_7702)] = 5_000 ether;
        minBondOf[uint8(OperatorRole.PIR_NODE)] = 5_000 ether;
        minBondOf[uint8(OperatorRole.ZK_PROVER_ASP)] = 10_000 ether;
        minBondOf[uint8(OperatorRole.KEYSTORE_SYNC_RELAYER)] = 5_000 ether;
        minBondOf[uint8(OperatorRole.XMSS_WITNESS)] = 5_000 ether;
    }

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

    /// @notice Two-step governance transfer.
    function transferGovernance(address next) external onlyGovernance {
        if (next == address(0)) revert ZeroAddress();
        pendingGovernance = next;
        emit GovernanceTransferStarted(governance, next);
    }

    /// @notice Completes the transfer. Derived roles that still point at the previous
    ///         governance key move to the new one, so a rotated-out key keeps no power.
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

    /// @notice Bonds `amount` $EPH pulled from msg.sender on behalf of `operator`
    ///         (used by EphV4HookZap for atomic ETH -> $EPH -> Bond).
    function bondFor(address operator, OperatorRole role, uint256 amount) external nonReentrant {
        if (operator == address(0)) revert ZeroAddress();
        _bond(msg.sender, operator, role, amount);
    }

    function _bond(address payer, address operator, OperatorRole role, uint256 amount) internal {
        if (amount == 0) revert ZeroAmount();
        uint8 r = uint8(role);
        if (unbondingOf[operator][r] != 0) revert UnbondPending();
        activeBondOf[operator][r] += amount;
        activeBondedOf[operator] += amount;
        totalBondedOf[operator] += amount;
        totalBonded += amount;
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

    /// @notice Withdraws the pending unbond after the 7 day period. Returns whatever remains after slashing.
    function completeUnbond(OperatorRole role) external nonReentrant returns (uint256 amount) {
        uint8 r = uint8(role);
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

    /// @notice Slashes slashBps of the operator bond for `role` and sends 100% to the insurance reserve.
    function slashOperator(address op, OperatorRole role, uint16 slashBps, bytes32 evidenceHash)
        external
        nonReentrant
        returns (uint256 slashedAmount)
    {
        if (msg.sender != slasher && msg.sender != governance) revert NotSlasher();
        if (op == address(0)) revert ZeroAddress();
        if (slashBps == 0 || slashBps > BPS_DENOMINATOR) revert InvalidSlashBps();
        uint8 r = uint8(role);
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

        _routeSlashed(slashedAmount, evidenceHash);
        emit OperatorSlashed(op, role, slashedAmount, slashBps, evidenceHash);
    }

    function _routeSlashed(uint256 amount, bytes32 evidenceHash) internal {
        ephToken.safeApprove(address(insuranceVault), amount);
        insuranceVault.depositSlashed(amount, evidenceHash);
        ephToken.safeApprove(address(insuranceVault), 0);
    }

    // ----------------------------------------------------------------- views

    function isActiveOperator(address op, OperatorRole role) external view returns (bool) {
        return activeBondOf[op][uint8(role)] >= minBondOf[uint8(role)];
    }

    function bondedBalance() external view returns (uint256) {
        return ephToken.balanceOf(address(this));
    }
}
