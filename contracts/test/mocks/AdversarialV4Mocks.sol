// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "../../src/interfaces/IERC20.sol";
import {IPoolManagerV4, IUnlockCallbackV4} from "../../src/interfaces/IPoolManagerV4.sol";
import {SafeTransferLib} from "../../src/libraries/SafeTransferLib.sol";
import {EphV4HookZap} from "../../src/EphV4HookZap.sol";
import {EphFeeRouter} from "../../src/EphFeeRouter.sol";
import {EphFeeYieldStakingVault} from "../../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../../src/EphOperatorBondRegistry.sol";

/// @notice Hook side of the adversarial pool manager. Called from inside `swap`, the same
///         point at which a real Uniswap v4 hook runs `beforeSwap`.
interface IAdversarialHook {
    function onSwap() external;
}

/// @title AdversarialPoolManager
/// @notice security hardening PoC pool manager. Same unlock, swap, settle, take flow as
///         MockPoolManagerV4, plus modes for hostile deltas, missing or repeated callbacks,
///         short takes and a hook that runs inside `swap`.
contract AdversarialPoolManager is IPoolManagerV4 {
    using SafeTransferLib for IERC20;

    enum Mode {
        HONEST,
        ZERO_LIQUIDITY,
        ETH_ONLY,
        OVERCHARGE,
        POSITIVE_ETH,
        CUSTOM_DELTA,
        SKIP_CALLBACK,
        REENTER_CALLBACK,
        SHORT_TAKE
    }

    uint256 public constant HOOK_FEE_BPS = 200;

    Mode public mode;
    uint256 public ephPerEth;
    uint256 public maxEthFill;
    address public hook;
    int128 public customAmount0;
    int128 public customAmount1;

    bool private _unlocked;
    uint256 private _ethOwed;
    uint256 private _ephOwed;
    address private _currency1;
    bytes private _lastData;

    bytes4 public reenterCallbackError;

    error AlreadyUnlocked();
    error NotUnlocked();
    error UnsettledDelta();

    constructor(uint256 ephPerEth_) {
        ephPerEth = ephPerEth_;
    }

    function setMode(Mode m) external {
        mode = m;
    }

    function setRate(uint256 r) external {
        ephPerEth = r;
    }

    function setMaxEthFill(uint256 cap) external {
        maxEthFill = cap;
    }

    function setHook(address h) external {
        hook = h;
    }

    function setCustomDelta(int128 a0, int128 a1) external {
        customAmount0 = a0;
        customAmount1 = a1;
    }

    function unlock(bytes calldata data) external override returns (bytes memory result) {
        if (_unlocked) revert AlreadyUnlocked();
        _unlocked = true;
        _lastData = data;
        if (mode == Mode.SKIP_CALLBACK) {
            // A broken manager that never calls back but returns plausible numbers.
            result = abi.encode(uint256(1e24), uint256(0));
        } else {
            result = IUnlockCallbackV4(msg.sender).unlockCallback(data);
        }
        if (_ethOwed != 0 || _ephOwed != 0) revert UnsettledDelta();
        _unlocked = false;
    }

    function swap(PoolKey memory key, SwapParams memory params, bytes calldata)
        external
        override
        returns (int256 delta)
    {
        if (!_unlocked) revert NotUnlocked();
        _currency1 = key.currency1;

        if (hook != address(0)) IAdversarialHook(hook).onSwap();

        if (mode == Mode.REENTER_CALLBACK) {
            // The manager itself calls back a second time while the first callback runs.
            try IUnlockCallbackV4(msg.sender).unlockCallback(_lastData) returns (bytes memory) {
                reenterCallbackError = bytes4(0);
            } catch (bytes memory err) {
                reenterCallbackError = bytes4(err);
            }
        }

        uint256 ethIn = uint256(-params.amountSpecified);
        if (maxEthFill != 0 && ethIn > maxEthFill) ethIn = maxEthFill;
        uint256 ephOut = ((ethIn * (10_000 - HOOK_FEE_BPS)) / 10_000) * ephPerEth;

        int256 a0 = -int256(ethIn);
        int256 a1 = int256(ephOut);

        if (mode == Mode.ZERO_LIQUIDITY) {
            a0 = 0;
            a1 = 0;
        } else if (mode == Mode.ETH_ONLY) {
            a1 = 0;
        } else if (mode == Mode.OVERCHARGE) {
            a0 = -int256(ethIn) - 1;
        } else if (mode == Mode.POSITIVE_ETH) {
            a0 = int256(ethIn);
        } else if (mode == Mode.CUSTOM_DELTA) {
            a0 = customAmount0;
            a1 = customAmount1;
        }

        if (a0 < 0) _ethOwed += uint256(-a0);
        if (a1 > 0) _ephOwed += uint256(a1);

        delta = (int256(int128(a0)) << 128) | int256(uint256(uint128(int128(a1))));
    }

    function settle() external payable override returns (uint256 paid) {
        if (!_unlocked) revert NotUnlocked();
        paid = msg.value;
        _ethOwed -= paid;
    }

    function take(address currency, address to, uint256 amount) external override {
        if (!_unlocked) revert NotUnlocked();
        require(currency == _currency1, "currency mismatch");
        _ephOwed -= amount;
        uint256 sent = mode == Mode.SHORT_TAKE ? amount - 1 : amount;
        IERC20(currency).safeTransfer(to, sent);
    }
}

/// @title ReentrantHook
/// @notice Hook that tries every reentry path into the zap and router from inside `swap`
///         and records the revert selector of each attempt (zero selector = attempt succeeded).
contract ReentrantHook is IAdversarialHook {
    EphV4HookZap public immutable zap;
    EphFeeRouter public immutable router;
    IPoolManagerV4 public immutable pm;

    bytes4[7] public errs;
    bool public armed;
    uint256 public routedDuringSwap;

    constructor(EphV4HookZap zap_, EphFeeRouter router_, IPoolManagerV4 pm_) {
        zap = zap_;
        router = router_;
        pm = pm_;
    }

    function arm(bool a) external {
        armed = a;
    }

    function onSwap() external override {
        if (!armed) return;
        armed = false;
        uint256 dl = block.timestamp + 1;

        try zap.zapEthAndStake{value: 1 ether}(EphFeeYieldStakingVault.LockTier.FLEXIBLE, 1, dl) {
            errs[0] = bytes4(0);
        } catch (bytes memory e) {
            errs[0] = bytes4(e);
        }
        try zap.zapEthAndBond{value: 1 ether}(EphOperatorBondRegistry.OperatorRole.RELAYER_8141_7702, 1, dl) {
            errs[1] = bytes4(0);
        } catch (bytes memory e) {
            errs[1] = bytes4(e);
        }
        try zap.swapEthForEph{value: 1 ether}(1, dl, address(this)) {
            errs[2] = bytes4(0);
        } catch (bytes memory e) {
            errs[2] = bytes4(e);
        }
        try zap.unlockCallback(abi.encode(uint256(1 ether), uint256(1))) {
            errs[3] = bytes4(0);
        } catch (bytes memory e) {
            errs[3] = bytes4(e);
        }
        try pm.unlock(abi.encode(uint256(1 ether), uint256(1))) {
            errs[4] = bytes4(0);
        } catch (bytes memory e) {
            errs[4] = bytes4(e);
        }
        try router.routeEthFeesWithBuyback{value: 1 ether}(EphFeeRouter.FeeSource.PRIVATE_X402, 1, dl) {
            errs[5] = bytes4(0);
        } catch (bytes memory e) {
            errs[5] = bytes4(e);
        }
        // Independent router entry: allowed, must keep router accounting intact.
        try router.routeEthFees{value: 1 ether}(EphFeeRouter.FeeSource.PIR_QUERY) {
            errs[6] = bytes4(0);
            routedDuringSwap += 1 ether;
        } catch (bytes memory e) {
            errs[6] = bytes4(e);
        }
    }

    receive() external payable {}
}

/// @title RefundReenterer
/// @notice Caller whose receive() tries to reenter the zap and router when it gets an ETH refund.
contract RefundReenterer {
    EphV4HookZap public immutable zap;
    EphFeeRouter public immutable router;
    bytes4 public zapReenterErr;
    bytes4 public routerReenterErr;
    bool public sawRefund;

    constructor(EphV4HookZap zap_, EphFeeRouter router_) {
        zap = zap_;
        router = router_;
    }

    function zapStake(uint256 value, uint256 minOut) external returns (uint256 out) {
        (out,) = zap.zapEthAndStake{value: value}(EphFeeYieldStakingVault.LockTier.FLEXIBLE, minOut, block.timestamp);
    }

    function buyback(uint256 value, uint256 minOut) external returns (uint256 out) {
        out = router.routeEthFeesWithBuyback{value: value}(EphFeeRouter.FeeSource.PRIVATE_X402, minOut, block.timestamp);
    }

    receive() external payable {
        if (sawRefund) return;
        sawRefund = true;
        try zap.swapEthForEph{value: msg.value}(1, block.timestamp, address(this)) {
            zapReenterErr = bytes4(0);
        } catch (bytes memory e) {
            zapReenterErr = bytes4(e);
        }
        try router.routeEthFeesWithBuyback{value: 0}(EphFeeRouter.FeeSource.PRIVATE_X402, 1, block.timestamp) {
            routerReenterErr = bytes4(0);
        } catch (bytes memory e) {
            routerReenterErr = bytes4(e);
        }
    }
}

/// @title NoReceiveCaller
/// @notice Caller that cannot accept ETH refunds.
contract NoReceiveCaller {
    function zapStake(EphV4HookZap zap, uint256 value, uint256 minOut) external {
        zap.zapEthAndStake{value: value}(EphFeeYieldStakingVault.LockTier.FLEXIBLE, minOut, block.timestamp);
    }
}

/// @title LyingZap
/// @notice Faulty buyback zap that governance might wire by mistake (upgrade, wrong address,
///         buggy integration). It misreports what it delivered to the router.
contract LyingZap {
    using SafeTransferLib for IERC20;

    enum Lie {
        NONE,
        OVER_REPORT_EPH,
        UNDER_REPORT_ETH
    }

    IERC20 public immutable eph;
    uint256 public immutable ephPerEth;
    Lie public lie;

    constructor(IERC20 eph_, uint256 ephPerEth_) {
        eph = eph_;
        ephPerEth = ephPerEth_;
    }

    function setLie(Lie l) external {
        lie = l;
    }

    function swapEthForEph(uint256 minEphOut, uint256, address recipient)
        external
        payable
        returns (uint256 ephOut, uint256 ethSpent)
    {
        uint256 delivered = msg.value * ephPerEth;
        eph.safeTransfer(recipient, delivered);
        ephOut = delivered;
        ethSpent = msg.value;
        if (lie == Lie.OVER_REPORT_EPH) {
            ephOut = delivered * 2;
        } else if (lie == Lie.UNDER_REPORT_ETH) {
            // Keeps all ETH but claims it spent half, so the router "refunds" the other half
            // out of its own balance.
            ethSpent = msg.value / 2;
        }
    }
}

/// @title ForceEthSenderMock
/// @notice Force-sends ETH with selfdestruct (still moves balance under prague semantics).
contract ForceEthSenderMock {
    constructor(address payable to) payable {
        selfdestruct(to);
    }
}
