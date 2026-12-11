// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import "./ScheduledTieSeedPolicy.sol";

/// @notice Fresh candidate policy; legacy deployed seed-only policies are unchanged.
contract SessionPayoutPolicy is ScheduledTieSeedPolicy {
    uint16 public weekdayCorePayoutBps;
    uint16 public weekdayOtherPayoutBps;
    uint16 public weekendPayoutBps;
    uint16 public weekdayCoreTiePayoutBps;
    uint16 public weekdayOtherTiePayoutBps;
    uint16 public weekendTiePayoutBps;
    error InvalidPayoutRate();
    event SessionPayoutBpsUpdated(uint16 weekdayCore, uint16 weekdayOther, uint16 weekend);
    event SessionTiePayoutBpsUpdated(uint16 weekdayCore, uint16 weekdayOther, uint16 weekend);

    constructor(address hub, bytes32 market) ScheduledTieSeedPolicy(hub, market) {}

    function setSessionPayoutBps(uint16 core, uint16 other, uint16 weekend) external {
        if (msg.sender != governanceHub) revert OnlyGovernance();
        if (core == 0 || other == 0 || weekend == 0 || core > 10000 || other > 10000 || weekend > 10000)
            revert InvalidPayoutRate();
        weekdayCorePayoutBps = core;
        weekdayOtherPayoutBps = other;
        weekendPayoutBps = weekend;
        emit SessionPayoutBpsUpdated(core, other, weekend);
    }

    function setSessionTiePayoutBps(uint16 core, uint16 other, uint16 weekend) external {
        if (msg.sender != governanceHub) revert OnlyGovernance();
        if (core == 0 || other == 0 || weekend == 0 || core > 10000 || other > 10000 || weekend > 10000)
            revert InvalidPayoutRate();
        weekdayCoreTiePayoutBps = core;
        weekdayOtherTiePayoutBps = other;
        weekendTiePayoutBps = weekend;
        emit SessionTiePayoutBpsUpdated(core, other, weekend);
    }

    /// @notice Current preview only; the Judge snapshots this at round creation.
    function payoutBpsFor(bytes32 market, uint256 roundStart, uint16 original) public view returns (uint16) {
        if (market != marketId || weekdayCorePayoutBps == 0) return original;
        Session session = sessionFor(roundStart);
        if (session == Session.WeekdayCore) return weekdayCorePayoutBps;
        if (session == Session.WeekdayOther) return weekdayOtherPayoutBps;
        return weekendPayoutBps;
    }

    function tiePayoutBpsFor(bytes32 market, uint256 roundStart, uint16 original) public view returns (uint16) {
        if (market != marketId || weekdayCoreTiePayoutBps == 0) return original;
        Session session = sessionFor(roundStart);
        if (session == Session.WeekdayCore) return weekdayCoreTiePayoutBps;
        if (session == Session.WeekdayOther) return weekdayOtherTiePayoutBps;
        return weekendTiePayoutBps;
    }

    /// @dev One external read keeps the Judge facet within EIP-170.
    function sessionEconomicsFor(bytes32 market, uint256 roundStart, uint256 original)
        external view returns (uint256)
    {
        (uint16 up, uint16 down, uint16 tie) = this.weightsFor(market, roundStart,
            uint16(original), uint16(original >> 16), uint16(original >> 32));
        uint16 payout = payoutBpsFor(market, roundStart, uint16(original >> 48));
        uint16 tiePayout = tiePayoutBpsFor(market, roundStart, uint16(original >> 64));
        return uint256(up) | (uint256(down) << 16) | (uint256(tie) << 32) | (uint256(payout) << 48) |
            (uint256(tiePayout) << 64);
    }

}
