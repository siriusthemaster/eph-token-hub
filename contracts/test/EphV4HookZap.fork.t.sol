// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IPoolManagerV4} from "../src/interfaces/IPoolManagerV4.sol";
import {EphV4HookZap} from "../src/EphV4HookZap.sol";
import {EphFeeRouter} from "../src/EphFeeRouter.sol";
import {EphFeeYieldStakingVault} from "../src/EphFeeYieldStakingVault.sol";
import {EphOperatorBondRegistry} from "../src/EphOperatorBondRegistry.sol";
import {EphInsuranceReserveVault} from "../src/EphInsuranceReserveVault.sol";

/// @title EphV4HookZapMainnetForkTest
/// @notice Real Ethereum mainnet-fork tests executing atomic ETH -> $EPH swaps through the
///         live Uniswap v4 PoolManager and $EPH hook pool (poolId 0x5a48...d243).
/// @dev Run with:
///      forge test --match-contract EphV4HookZapMainnetForkTest --fork-url https://eth-mainnet.g.alchemy.com/v2/$ALCHEMY_API_KEY -vv
contract EphV4HookZapMainnetForkTest is Test {
    address internal constant LIVE_POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant LIVE_EPH = 0xc1A5D2A623C44408553Fe720570530e1710b9F46;
    address internal constant LIVE_HOOK = 0xb7424b2d72ad941763B198D13A3eB07FC0E768cc;
    bytes32 internal constant LIVE_POOL_ID = 0x5a481d3f91304b0e5b1813983178e65806cbf54832eeba60f13c1d28f019d243;

    address internal governance = address(0xA11CE);
    address internal alice = address(0xA1);
    address internal operator = address(0xB2);
    address internal relayerPayer = address(0xD4);

    EphInsuranceReserveVault internal insurance;
    EphFeeYieldStakingVault internal staking;
    EphOperatorBondRegistry internal bonds;
    EphFeeRouter internal router;
    EphV4HookZap internal zap;

    function _skipIfNotMainnetFork() internal {
        if (block.chainid != 1 || LIVE_POOL_MANAGER.code.length == 0 || LIVE_EPH.code.length == 0) {
            vm.skip(true);
        }
    }

    function _deployOnMainnetFork() internal {
        insurance = new EphInsuranceReserveVault(IERC20(LIVE_EPH), governance);
        staking = new EphFeeYieldStakingVault(IERC20(LIVE_EPH), governance);
        bonds = new EphOperatorBondRegistry(IERC20(LIVE_EPH), address(insurance), governance);
        // 50% operators / 40% stakers / 10% insurance reserve
        router = new EphFeeRouter(
            IERC20(LIVE_EPH),
            address(staking),
            address(insurance),
            governance,
            5_000,
            4_000,
            1_000
        );

        IPoolManagerV4.PoolKey memory liveKey = IPoolManagerV4.PoolKey({
            currency0: address(0),
            currency1: LIVE_EPH,
            fee: 0,
            tickSpacing: 60,
            hooks: LIVE_HOOK
        });
        assertEq(keccak256(abi.encode(liveKey)), LIVE_POOL_ID);

        zap = new EphV4HookZap(
            IPoolManagerV4(LIVE_POOL_MANAGER),
            IERC20(LIVE_EPH),
            staking,
            bonds,
            liveKey
        );
        assertEq(zap.poolId(), LIVE_POOL_ID);

        vm.startPrank(governance);
        insurance.setBondRegistry(address(bonds));
        insurance.setFeeRouter(address(router));
        staking.setFeeRouter(address(router));
        router.setBuybackZap(address(zap));
        vm.stopPrank();

        vm.deal(alice, 10 ether);
        vm.deal(operator, 10 ether);
        vm.deal(relayerPayer, 10 ether);
    }

    function testFork_Zap1EthAndStakeLiveMainnetPool() public {
        _skipIfNotMainnetFork();
        _deployOnMainnetFork();

        uint256 supplyBefore = IERC20(LIVE_EPH).totalSupply();
        uint256 deadBefore = IERC20(LIVE_EPH).balanceOf(address(0xdead));

        vm.prank(alice);
        (uint256 ephOut, uint256 positionId) = zap.zapEthAndStake{value: 1 ether}(
            EphFeeYieldStakingVault.LockTier.LOCK_90D,
            1,
            block.timestamp + 300
        );

        console2.log("MAINNET_FORK_1_ETH_TO_EPH_WEI:", ephOut);
        console2.log("MAINNET_FORK_1_ETH_TO_EPH_WHOLE:", ephOut / 1e18);

        assertGt(ephOut, 0);
        assertEq(positionId, 0);
        assertEq(staking.totalStakedOf(alice), ephOut);
        assertEq(IERC20(LIVE_EPH).balanceOf(address(staking)), ephOut);
        assertEq(IERC20(LIVE_EPH).balanceOf(address(zap)), 0);
        assertEq(address(zap).balance, 0);
        // Strict zero burn verification
        assertEq(IERC20(LIVE_EPH).totalSupply(), supplyBefore);
        assertEq(IERC20(LIVE_EPH).balanceOf(address(0xdead)), deadBefore);
    }

    function testFork_ZapEthAndBondLiveMainnetPool() public {
        _skipIfNotMainnetFork();
        _deployOnMainnetFork();

        uint256 supplyBefore = IERC20(LIVE_EPH).totalSupply();
        uint256 deadBefore = IERC20(LIVE_EPH).balanceOf(address(0xdead));

        vm.prank(operator);
        uint256 ephOut = zap.zapEthAndBond{value: 0.5 ether}(
            EphOperatorBondRegistry.OperatorRole.RELAYER_8141_7702,
            1,
            block.timestamp + 300
        );

        console2.log("MAINNET_FORK_0_5_ETH_BOND_EPH_WHOLE:", ephOut / 1e18);

        assertGt(ephOut, 0);
        assertEq(bonds.activeBondOf(operator, uint8(EphOperatorBondRegistry.OperatorRole.RELAYER_8141_7702)), ephOut);
        assertEq(IERC20(LIVE_EPH).balanceOf(address(bonds)), ephOut);
        assertEq(IERC20(LIVE_EPH).balanceOf(address(zap)), 0);
        assertEq(IERC20(LIVE_EPH).totalSupply(), supplyBefore);
        assertEq(IERC20(LIVE_EPH).balanceOf(address(0xdead)), deadBefore);
    }

    function testFork_ProtocolFeeBuybackAndStakeLiveMainnetPool() public {
        _skipIfNotMainnetFork();
        _deployOnMainnetFork();

        // First alice zaps and stakes so she earns staker fee yield
        vm.prank(alice);
        zap.zapEthAndStake{value: 0.5 ether}(
            EphFeeYieldStakingVault.LockTier.LOCK_365D,
            1,
            block.timestamp + 300
        );

        uint256 supplyBefore = IERC20(LIVE_EPH).totalSupply();
        uint256 deadBefore = IERC20(LIVE_EPH).balanceOf(address(0xdead));

        // Relayer / x402 agent pays 0.25 ETH protocol fee -> bought back via live v4 hook pool -> 50/40/10 split
        vm.prank(relayerPayer);
        uint256 ephBought = router.routeEthFeesWithBuyback{value: 0.25 ether}(
            EphFeeRouter.FeeSource.PRIVATE_X402,
            1,
            block.timestamp + 300
        );

        console2.log("MAINNET_FORK_0_25_ETH_BUYBACK_EPH_WHOLE:", ephBought / 1e18);

        assertGt(ephBought, 0);
        uint256 expectedOp = (ephBought * 5_000) / 10_000;
        uint256 expectedStaker = (ephBought * 4_000) / 10_000;
        uint256 expectedIns = ephBought - expectedOp - expectedStaker;

        assertEq(router.operatorPoolEph(), expectedOp);
        assertEq(IERC20(LIVE_EPH).balanceOf(address(insurance)), expectedIns);
        (, uint256 earnedImmediate) = staking.earned(alice);
        assertEq(earnedImmediate, 0);
        vm.warp(block.timestamp + staking.REWARD_DURATION());
        (, uint256 aliceEphEarned) = staking.earned(alice);
        assertApproxEqAbs(aliceEphEarned, expectedStaker, 1e12);
        assertEq(IERC20(LIVE_EPH).totalSupply(), supplyBefore);
        assertEq(IERC20(LIVE_EPH).balanceOf(address(0xdead)), deadBefore);
    }
}
