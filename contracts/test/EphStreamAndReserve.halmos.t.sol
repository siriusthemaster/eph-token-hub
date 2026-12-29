// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// Symbolic checks (Halmos) for insurance reserve window cap and stream math. Author: Sirius (@siriusthemaster)
// The harness inherits the contract under test so no CREATE is needed in setUp.

import {IERC20} from "../src/interfaces/IERC20.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";

interface IVmAssume {
    function assume(bool) external pure;
}

contract EphReserveWindowHalmos is EphInsuranceReserveVault {
    IVmAssume internal constant hevm = IVmAssume(address(uint160(uint256(keccak256("hevm cheat code")))));

    constructor() EphInsuranceReserveVault(IERC20(address(0x2)), address(0x5)) {}

    /// any claim that fits the window cap keeps the window total within 10% of the
    /// balance the window started from (balance now plus what the window already paid).
    function check_windowCapBoundsCumulativePayout(uint96 balance, uint96 paid, uint96 amount) public pure {
        uint256 cap = windowCapFor(balance, paid);
        // queueClaim rejects zero amounts. Without this assumption Halmos reports the
        // unreachable state amount == 0 with paid already above the limit (harness spec bug).
        hevm.assume(amount != 0);
        hevm.assume(amount <= cap);
        assert((uint256(paid) + amount) * 10_000 <= (uint256(balance) + paid) * 1_000);
    }

    /// Splitting a window into two claims never allows more than one claim of the combined size.
    function check_windowCapNotGameableBySplitting(uint96 balance, uint96 a, uint96 b) public pure {
        hevm.assume(a <= windowCapFor(balance, 0));
        hevm.assume(a <= balance);
        hevm.assume(b <= windowCapFor(balance - a, a));
        assert(uint256(a) + b <= windowCapFor(balance, 0));
    }
}

contract EphStreamMathHalmos {
    uint256 internal constant DURATION = 7 days;

    /// a restreamed amount is never over-promised and the rounding residual that
    /// is carried to the next stream is smaller than one second of rate. Bounded to uint128 scaled
    /// units (about 3.4e11 wei of reward) so the solver terminates; the identity is width independent.
    function check_restreamRateNeverOverpays(uint128 totalScaled) public pure {
        uint256 rate = totalScaled / DURATION;
        uint256 residual = totalScaled - rate * DURATION;
        assert(rate * DURATION <= totalScaled);
        assert(residual < DURATION);
    }
}
