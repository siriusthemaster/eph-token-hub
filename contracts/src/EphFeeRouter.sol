// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "./interfaces/IERC20.sol";
import {SafeTransferLib} from "./libraries/SafeTransferLib.sol";
import {ReentrancyGuard} from "./utils/ReentrancyGuard.sol";

interface IStakingRewards {
    function notifyEthReward() external payable;
    function notifyEphReward(uint256 amount) external;
}

interface IInsuranceFeeReserve {
    function depositFeeReserve(uint256 amount) external;
}

/// @title EphFeeRouter
/// @notice Zero burn protocol fee splitter for stealth sweeps, private-x402 agent payments,
///         PIR queries and innocence proofs.
/// @dev Immutable split: 40% active operator rewards pool, 50% staker fee-yield vault,
///      10% insurance reserve, 0% supply reduction. The constructor enforces
///      operatorBps + stakerBps + insuranceBps == 10_000. Rounding dust goes to the
///      insurance reserve so every routed unit is accounted for.
contract EphFeeRouter is ReentrancyGuard {
    using SafeTransferLib for IERC20;

    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint16 public constant DEFAULT_OPERATOR_BPS = 4_000;
    uint16 public constant DEFAULT_STAKER_BPS = 5_000;
    uint16 public constant DEFAULT_INSURANCE_BPS = 1_000;
    /// @notice Share of fees that leaves circulation. Fixed at zero by design.
    uint16 public constant SUPPLY_REDUCTION_BPS = 0;

    enum FeeSource {
        STEALTH_SWEEP,
        PRIVATE_X402,
        PIR_QUERY,
        INNOCENCE_PROOF
    }

    IERC20 public immutable ephToken;
    IStakingRewards public immutable stakingVault;
    IInsuranceFeeReserve public immutable insuranceVault;
    address public immutable insuranceVaultAddress;
    uint16 public immutable operatorBps;
    uint16 public immutable stakerBps;
    uint16 public immutable insuranceBps;

    address public governance;
    address public operatorPoolRecipient;

    uint256 public operatorPoolEth;
    uint256 public operatorPoolEph;
    uint256 public totalEthRouted;
    uint256 public totalEphRouted;

    event FeesRouted(
        address indexed payer,
        FeeSource indexed source,
        bool isEth,
        uint256 amount,
        uint256 operatorShare,
        uint256 stakerShare,
        uint256 insuranceShare
    );
    event OperatorPoolWithdrawn(address indexed to, uint256 ethAmount, uint256 ephAmount);
    event OperatorPoolRecipientSet(address indexed recipient);
    event GovernanceTransferred(address indexed previous, address indexed next);

    error NotGovernance();
    error ZeroAddress();
    error ZeroAmount();
    error SplitMustEqualDenominator(uint256 sum);
    error EthTransferFailed();
    error NothingToWithdraw();

    modifier onlyGovernance() {
        if (msg.sender != governance) revert NotGovernance();
        _;
    }

    constructor(
        IERC20 ephToken_,
        address stakingVault_,
        address insuranceVault_,
        address governance_,
        uint16 operatorBps_,
        uint16 stakerBps_,
        uint16 insuranceBps_
    ) {
        if (
            address(ephToken_) == address(0) || stakingVault_ == address(0) || insuranceVault_ == address(0)
                || governance_ == address(0)
        ) revert ZeroAddress();
        uint256 sum = uint256(operatorBps_) + stakerBps_ + insuranceBps_;
        if (sum != BPS_DENOMINATOR) revert SplitMustEqualDenominator(sum);
        ephToken = ephToken_;
        stakingVault = IStakingRewards(stakingVault_);
        insuranceVault = IInsuranceFeeReserve(insuranceVault_);
        insuranceVaultAddress = insuranceVault_;
        governance = governance_;
        operatorPoolRecipient = governance_;
        operatorBps = operatorBps_;
        stakerBps = stakerBps_;
        insuranceBps = insuranceBps_;
    }

    function setOperatorPoolRecipient(address recipient) external onlyGovernance {
        if (recipient == address(0)) revert ZeroAddress();
        operatorPoolRecipient = recipient;
        emit OperatorPoolRecipientSet(recipient);
    }

    function transferGovernance(address next) external onlyGovernance {
        if (next == address(0)) revert ZeroAddress();
        emit GovernanceTransferred(governance, next);
        governance = next;
    }

    /// @notice Routes native ETH protocol fees with the default split.
    function routeEthFees(FeeSource source) external payable nonReentrant {
        _routeEth(source);
    }

    /// @notice Plain ETH transfers are routed as stealth sweep fees.
    receive() external payable {
        _routeEth(FeeSource.STEALTH_SWEEP);
    }

    /// @notice Pulls `amount` $EPH protocol fees from the caller and splits them 40/50/10.
    function routeEphFees(uint256 amount, FeeSource source) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        ephToken.pullExact(msg.sender, amount);
        (uint256 opShare, uint256 stakerShare, uint256 insShare) = splitOf(amount);

        operatorPoolEph += opShare;
        totalEphRouted += amount;

        if (stakerShare != 0) {
            ephToken.safeApprove(address(stakingVault), stakerShare);
            stakingVault.notifyEphReward(stakerShare);
        }
        if (insShare != 0) {
            ephToken.safeApprove(address(insuranceVault), insShare);
            insuranceVault.depositFeeReserve(insShare);
        }
        emit FeesRouted(msg.sender, source, false, amount, opShare, stakerShare, insShare);
    }

    /// @notice Sends the accumulated operator pool to the configured recipient.
    function withdrawOperatorPool() external nonReentrant returns (uint256 ethAmount, uint256 ephAmount) {
        if (msg.sender != governance && msg.sender != operatorPoolRecipient) revert NotGovernance();
        ethAmount = operatorPoolEth;
        ephAmount = operatorPoolEph;
        if (ethAmount == 0 && ephAmount == 0) revert NothingToWithdraw();
        operatorPoolEth = 0;
        operatorPoolEph = 0;
        if (ephAmount != 0) ephToken.safeTransfer(operatorPoolRecipient, ephAmount);
        if (ethAmount != 0) {
            (bool ok,) = operatorPoolRecipient.call{value: ethAmount}("");
            if (!ok) revert EthTransferFailed();
        }
        emit OperatorPoolWithdrawn(operatorPoolRecipient, ethAmount, ephAmount);
    }

    /// @notice Pure split. Insurance receives the rounding remainder.
    function splitOf(uint256 amount) public view returns (uint256 opShare, uint256 stakerShare, uint256 insShare) {
        opShare = (amount * operatorBps) / BPS_DENOMINATOR;
        stakerShare = (amount * stakerBps) / BPS_DENOMINATOR;
        insShare = amount - opShare - stakerShare;
    }

    function _routeEth(FeeSource source) internal {
        uint256 amount = msg.value;
        if (amount == 0) revert ZeroAmount();
        (uint256 opShare, uint256 stakerShare, uint256 insShare) = splitOf(amount);
        operatorPoolEth += opShare;
        totalEthRouted += amount;

        if (stakerShare != 0) stakingVault.notifyEthReward{value: stakerShare}();
        if (insShare != 0) {
            (bool ok,) = insuranceVaultAddress.call{value: insShare}("");
            if (!ok) revert EthTransferFailed();
        }
        emit FeesRouted(msg.sender, source, true, amount, opShare, stakerShare, insShare);
    }
}
