// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IStakingTotal {
    function tierStakeOf(address user) external view returns (uint256);
}

interface IBondTotal {
    function activeBondedOf(address user) external view returns (uint256);
}

/// @title EphHolderQuotaOracle
/// @notice Pillar 3 of the zero burn $EPH economic layer: hold-to-use priority lanes,
///         fee discounts and daily PIR query quotas.
/// @dev Tier input is staked $EPH plus bonded $EPH, so both holders and operators count.
///      only stake that cannot leave in the same block
///      counts. Locked stake counts at once, FLEXIBLE stake only after the vault's warm-up,
///      and only the active bond (pending unbond is excluded). One balance can no longer be
///      flash-staked or recycled across addresses for a tier.
///      Tier 0 Standard: 0 EPH, 0% discount, 50 PIR/day, standard inclusion.
///      Tier 1 Builder: >= 2,000 EPH, 25% discount, 500 PIR/day, priority lane.
///      Tier 2 Wallet: >= 10,000 EPH, 60% discount, 5,000 PIR/day, high-priority FOCIL/8141 lane.
///      Tier 3 Swarm: >= 100,000 EPH, 100% discount (0-fee relayer), 50,000 PIR/day, top FOCIL/8141 priority.
contract EphHolderQuotaOracle {
    uint256 public constant TIER1_MIN = 2_000 ether;
    uint256 public constant TIER2_MIN = 10_000 ether;
    uint256 public constant TIER3_MIN = 100_000 ether;

    IStakingTotal public immutable stakingVault;
    IBondTotal public immutable bondRegistry;

    error ZeroAddress();

    constructor(address stakingVault_, address bondRegistry_) {
        if (stakingVault_ == address(0) || bondRegistry_ == address(0)) revert ZeroAddress();
        stakingVault = IStakingTotal(stakingVault_);
        bondRegistry = IBondTotal(bondRegistry_);
    }

    /// @notice Tier-eligible staked plus active bonded $EPH counted toward the holder tier.
    function holderScore(address user) public view returns (uint256) {
        return stakingVault.tierStakeOf(user) + bondRegistry.activeBondedOf(user);
    }

    function tierOf(address user) public view returns (uint8) {
        return tierForAmount(holderScore(user));
    }

    function tierForAmount(uint256 amount) public pure returns (uint8) {
        if (amount >= TIER3_MIN) return 3;
        if (amount >= TIER2_MIN) return 2;
        if (amount >= TIER1_MIN) return 1;
        return 0;
    }

    function discountBpsForTier(uint8 tier) public pure returns (uint16) {
        if (tier == 3) return 10_000;
        if (tier == 2) return 6_000;
        if (tier == 1) return 2_500;
        return 0;
    }

    function pirQuotaForTier(uint8 tier) public pure returns (uint256) {
        if (tier == 3) return 50_000;
        if (tier == 2) return 5_000;
        if (tier == 1) return 500;
        return 50;
    }

    /// @notice 0 = standard inclusion, 1 = priority lane, 2 = high-priority FOCIL/8141 lane, 3 = top FOCIL/8141 priority.
    function priorityLaneForTier(uint8 tier) public pure returns (uint8) {
        return tier > 3 ? 3 : tier;
    }

    /// @notice Overflow-safe fee quote across the full uint256 baseFee range.
    function quoteFee(address user, uint256 baseFee)
        external
        view
        returns (uint256 netFee, uint16 discountBps, uint8 tier)
    {
        tier = tierOf(user);
        discountBps = discountBpsForTier(tier);
        if (discountBps == 10_000) {
            return (0, discountBps, tier);
        }
        netFee = baseFee - (baseFee * discountBps) / 10_000;
    }

    function getQuota(address user)
        external
        view
        returns (uint8 tier, uint256 pirQueriesPerDay, uint16 discountBps, uint8 priorityLane, uint256 score)
    {
        score = holderScore(user);
        tier = tierForAmount(score);
        pirQueriesPerDay = pirQuotaForTier(tier);
        discountBps = discountBpsForTier(tier);
        priorityLane = priorityLaneForTier(tier);
    }
}
