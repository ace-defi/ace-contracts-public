// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import "./GovernedScheduledMarketJudgeFacet.sol";

/// @notice Adds a separately governed BTC policy while retaining the original
/// market's policy. Only new round snapshots consult either policy.
contract GovernedBtcScheduledMarketJudgeFacet is
    GovernedScheduledMarketJudgeFacet
{
    ScheduledTieSeedPolicy private immutable btcSeedPolicy;
    bytes32 private immutable btcMarketId;

    constructor(
        address nativeController_,
        address usdcController_,
        address originalPolicy,
        bytes32 expectedOriginalMarketId,
        address btcPolicy,
        bytes32 expectedBtcMarketId
    )
        GovernedScheduledMarketJudgeFacet(
            nativeController_,
            usdcController_,
            originalPolicy,
            expectedOriginalMarketId
        )
    {
        btcSeedPolicy = ScheduledTieSeedPolicy(btcPolicy);
        if (
            expectedBtcMarketId == bytes32(0) ||
            expectedBtcMarketId == expectedOriginalMarketId ||
            btcSeedPolicy.marketId() != expectedBtcMarketId
        ) revert UnexpectedPolicyMarket();
        if (
            btcSeedPolicy.governanceHub() !=
            ScheduledTieSeedPolicy(originalPolicy).governanceHub()
        ) revert FixedGovernance();
        btcMarketId = expectedBtcMarketId;
    }

    function _seedPolicyFor(
        bytes32 market
    ) internal view override returns (ScheduledTieSeedPolicy) {
        return market == btcMarketId ? btcSeedPolicy : super._seedPolicyFor(market);
    }
}
