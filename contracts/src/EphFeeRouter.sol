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

interface IEphV4BuybackZap {
    function swapEthForEph(uint256 minEphOut, uint256 deadline, address recipient)
        external
        payable
        returns (uint256 ephOut, uint256 ethSpent);
}

/// @title EphFeeRouter
/// @notice Zero burn protocol fee splitter for stealth sweeps, private-x402 agent payments,
///         PIR queries and innocence proofs. Supports direct ETH/EPH fee routing and
///         Uniswap v4 Hook ETH -> $EPH buyback-and-stake routing.
/// @dev Immutable split: operatorBps + stakerBps + insuranceBps == 10_000, 0% supply reduction.
///      Rounding dust goes to the insurance reserve so every routed unit is accounted for.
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
        INNOCENCE_PROOF,
        SWAP_HOOK
    }

    IERC20 public immutable ephToken;
    IStakingRewards public immutable stakingVault;
    IInsuranceFeeReserve public immutable insuranceVault;
    address public immutable insuranceVaultAddress;
    uint16 public immutable operatorBps;
    uint16 public immutable stakerBps;
    uint16 public immutable insuranceBps;

    address public governance;
    address public pendingGovernance;
    address public operatorPoolRecipient;
    IEphV4BuybackZap public buybackZap;

    uint256 public operatorPoolEth;
    uint256 public operatorPoolEph;
    uint256 public totalEthRouted;
    uint256 public totalEphRouted;
    uint256 public totalEthBoughtBack;
    uint256 public totalEphBoughtBack;

    event FeesRouted(
        address indexed payer,
        FeeSource indexed source,
        bool isEth,
        uint256 amount,
        uint256 operatorShare,
        uint256 stakerShare,
        uint256 insuranceShare
    );
    event EthFeesBoughtBackAndRouted(
        address indexed payer,
        FeeSource indexed source,
        uint256 ethSpent,
        uint256 ephBought,
        uint256 operatorShare,
        uint256 stakerShare,
        uint256 insuranceShare
    );
    event OperatorPoolWithdrawn(address indexed to, uint256 ethAmount, uint256 ephAmount);
    event OperatorPoolRecipientSet(address indexed recipient);
    event BuybackZapSet(address indexed buybackZap);
    event GovernanceTransferStarted(address indexed previous, address indexed next);
    event GovernanceTransferred(address indexed previous, address indexed next);

    error NotGovernance();
    error ZeroAddress();
    error ZeroAmount();
    error ZeroMinOut();
    error BuybackZapNotSet();
    error SplitMustEqualDenominator(uint256 sum);
    error EthTransferFailed();
    error NothingToWithdraw();
    error ExcessiveEthSpent(uint256 spent, uint256 sent);
    error UnexpectedBuybackAmount(uint256 received, uint256 reported);
    error SlippageExceeded(uint256 actualOut, uint256 minOut);
    error EthSpentMismatch(uint256 actualSpent, uint256 reportedSpent);
    error NotPendingGovernance();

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

    function setBuybackZap(address buybackZap_) external onlyGovernance {
        if (buybackZap_ == address(0)) revert ZeroAddress();
        buybackZap = IEphV4BuybackZap(buybackZap_);
        emit BuybackZapSet(buybackZap_);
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
        if (operatorPoolRecipient == previous) {
            operatorPoolRecipient = msg.sender;
            emit OperatorPoolRecipientSet(msg.sender);
        }
        emit GovernanceTransferred(previous, msg.sender);
    }

    /// @notice Routes native ETH protocol fees with the configured split.
    function routeEthFees(FeeSource source) external payable nonReentrant {
        _routeEth(source);
    }

    /// @notice Path B: Converts native ETH protocol fees (from relayer / x402 AI agents) into $EPH
    ///         through the live Uniswap v4 $EPH hook pool with slippage protection, then distributes
    ///         the acquired $EPH across operators, stakers and insurance reserve with 0% burn.
    function routeEthFeesWithBuyback(FeeSource source, uint256 minEphOut, uint256 deadline)
        external
        payable
        nonReentrant
        returns (uint256 ephBought)
    {
        if (msg.value == 0) revert ZeroAmount();
        if (minEphOut == 0) revert ZeroMinOut();
        IEphV4BuybackZap zap = buybackZap;
        if (address(zap) == address(0)) revert BuybackZapNotSet();

        // Trust balances, not the zap's return values, so a faulty zap can never make the router
        // spend $EPH or ETH that backs the operator pool. Strict equality under nonReentrant.
        // slither-disable-start reentrancy-balance
        uint256 ethBefore = address(this).balance; // includes msg.value
        uint256 ephBefore = ephToken.balanceOf(address(this));

        uint256 ethSpent;
        (ephBought, ethSpent) = zap.swapEthForEph{value: msg.value}(minEphOut, deadline, address(this));

        if (ethSpent > msg.value) revert ExcessiveEthSpent(ethSpent, msg.value);
        uint256 ethAfter = address(this).balance;
        if (ethAfter + ethSpent != ethBefore) {
            revert EthSpentMismatch(ethBefore > ethAfter ? ethBefore - ethAfter : 0, ethSpent);
        }
        uint256 ephReceived = ephToken.balanceOf(address(this)) - ephBefore;
        if (ephReceived != ephBought) revert UnexpectedBuybackAmount(ephReceived, ephBought);
        // slither-disable-end reentrancy-balance
        if (ephBought < minEphOut) revert SlippageExceeded(ephBought, minEphOut);

        uint256 ethRefund = msg.value - ethSpent;

        totalEthBoughtBack += ethSpent;
        totalEphBoughtBack += ephBought;

        (uint256 opShare, uint256 stakerShare, uint256 insShare) = _distributeEph(msg.sender, source, ephBought);
        emit EthFeesBoughtBackAndRouted(msg.sender, source, ethSpent, ephBought, opShare, stakerShare, insShare);

        if (ethRefund != 0) {
            (bool ok,) = msg.sender.call{value: ethRefund}("");
            if (!ok) revert EthTransferFailed();
        }
    }

    /// @notice Plain ETH transfers are routed as stealth sweep fees (reentrancy-guarded).
    ///         ETH refunds from the configured buybackZap are accepted without re-routing.
    receive() external payable {
        if (msg.sender == address(buybackZap) && msg.sender != address(0)) {
            return;
        }
        _routeEthNonReentrant(FeeSource.STEALTH_SWEEP);
    }

    /// @notice Pulls `amount` $EPH protocol fees from the caller and splits them with 0% burn.
    /// @dev A zero fee is a no-op so a swap hook whose fee rounds to zero never reverts a swap.
    function routeEphFees(uint256 amount, FeeSource source) external nonReentrant {
        if (amount == 0) return;
        ephToken.pullExact(msg.sender, amount);
        _distributeEph(msg.sender, source, amount);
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

    function _distributeEph(address payer, FeeSource source, uint256 amount)
        internal
        returns (uint256 opShare, uint256 stakerShare, uint256 insShare)
    {
        (opShare, stakerShare, insShare) = splitOf(amount);

        operatorPoolEph += opShare;
        totalEphRouted += amount;

        emit FeesRouted(payer, source, false, amount, opShare, stakerShare, insShare);

        if (stakerShare != 0) {
            ephToken.safeApprove(address(stakingVault), stakerShare);
            stakingVault.notifyEphReward(stakerShare);
            ephToken.safeApprove(address(stakingVault), 0);
        }
        if (insShare != 0) {
            ephToken.safeApprove(address(insuranceVault), insShare);
            insuranceVault.depositFeeReserve(insShare);
            ephToken.safeApprove(address(insuranceVault), 0);
        }
    }

    function _routeEthNonReentrant(FeeSource source) internal nonReentrant {
        _routeEth(source);
    }

    function _routeEth(FeeSource source) internal {
        uint256 amount = msg.value;
        if (amount == 0) return; // zero fee is a no-op
        (uint256 opShare, uint256 stakerShare, uint256 insShare) = splitOf(amount);
        operatorPoolEth += opShare;
        totalEthRouted += amount;

        emit FeesRouted(msg.sender, source, true, amount, opShare, stakerShare, insShare);

        if (stakerShare != 0) stakingVault.notifyEthReward{value: stakerShare}();
        if (insShare != 0) {
            (bool ok,) = insuranceVaultAddress.call{value: insShare}("");
            if (!ok) revert EthTransferFailed();
        }
    }
}
