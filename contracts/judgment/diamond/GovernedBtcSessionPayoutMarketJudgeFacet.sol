// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import "./GovernedBtcScheduledMarketJudgeFacet.sol";
import "../SessionPayoutPolicy.sol";

/// @notice New release facet. Both immutable policy addresses must implement
/// SessionPayoutPolicy; historical seed-only release bundles remain untouched.
contract GovernedBtcSessionPayoutMarketJudgeFacet is GovernedBtcScheduledMarketJudgeFacet {
    constructor(address nativeController, address usdcController, address originalPolicy,
        bytes32 originalMarket, address btcPolicy, bytes32 btcMarket)
        GovernedBtcScheduledMarketJudgeFacet(nativeController, usdcController,
            originalPolicy, originalMarket, btcPolicy, btcMarket)
    {
        // Reject old policy ABI at deployment, instead of failing when opening.
        SessionPayoutPolicy(originalPolicy).weekdayCoreTiePayoutBps();
        SessionPayoutPolicy(btcPolicy).weekdayCoreTiePayoutBps();
    }

    function _checkJudgmentIdNamespace(uint256 id) internal pure override {
        // Only this new core is paired with PrivateGameFacet at deployment.
        if (id >= (uint256(1) << 255)) revert InvalidJudgment();
    }

    function _snapshotRoundSessionEconomics(
        bytes32 market,
        uint256 startTime,
        JudgeEconomics storage economics,
        MarketRound storage round
    ) internal override {
        uint256 original = uint256(economics.startUpPoolBps) |
            (uint256(economics.startDownPoolBps) << 16) |
            (uint256(economics.startTiePoolBps) << 32) |
            (uint256(economics.upDownPayoutRateBps) << 48) |
            (uint256(economics.tiePayoutRateBps) << 64);
        uint256 packed = SessionPayoutPolicy(address(_seedPolicyFor(market))).sessionEconomicsFor(market, startTime, original);
        round.tieThresholdBp = economics.tieThresholdBp;
        round.tiePayoutRateBps = uint16(packed >> 64);
        round.startUpPoolBps = uint16(packed);
        round.startDownPoolBps = uint16(packed >> 16);
        round.startTiePoolBps = uint16(packed >> 32);
        round.upDownPayoutRateBps = uint16(packed >> 48);
    }

}
