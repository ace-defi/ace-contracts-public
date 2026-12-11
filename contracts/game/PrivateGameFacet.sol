// SPDX-License-Identifier: MIT
pragma solidity 0.8.19;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "../interfaces/ISharedJudgmentLiquidityController.sol";
import "../interfaces/ISharedPoolVault.sol";
import "../interfaces/IGovernanceHub.sol";
import "../judgment/diamond/ISharedJudgmentDiamondRoot.sol";

interface IPrivateGameVaultGovernance {
    function governanceHub() external view returns (address);
}

interface IPrivateGameControllerLimits {
    function maxOpenRounds() external view returns (uint16);
    function globalOpenRoundCount() external view returns (uint256);
}

library PrivateGameStorage {
    bytes32 internal constant SLOT = keccak256("ace.private-game.storage.v1");
    struct Config {
        address server;
        uint16 payoutBps;
        uint16 maxPending;
        uint32 revealSeconds;
        uint64 version;
        bool enabled;
        uint256 minStake;
        uint256 maxStake;
    }
    struct Commitment {
        address player;
        uint64 expiresAt;
        uint256 blockNumber;
        bool consumed;
    }
    struct Bet {
        address player;
        bytes32 commitment;
        bytes32 entropyContext;
        uint256 stake;
        uint256 fairPayout;
        uint256 winPayout;
        uint64 revealDeadline;
        uint8 modulo;
        uint8 rollUnder;
        bool over;
        bool settled;
    }
    struct State {
        Config config;
        uint256 sequence;
        uint256 pending;
        mapping(bytes32 => Commitment) commitments;
        mapping(uint256 => Bet) bets;
        uint16 stakeCapBps;
        uint16 maxPendingPerWallet;
        mapping(address => uint256) pendingByPlayer;
    }
    function state() internal pure returns (State storage s) {
        bytes32 slot = SLOT;
        assembly { s.slot := slot }
    }
}

/// @notice USDC dice backed by the existing Vault/Controller, fresh release only.
/// @dev Trusted-server commit/reveal, NOT VRF. The server can withhold or collude.
/// AccessControl/ReentrancyGuard order MUST match SharedMarketJudgeCore. Only
/// private-game selectors are installed; inherited ACL selectors stay on core.
contract PrivateGameFacet is AccessControl, ReentrancyGuard {
    bytes32 public constant PRIVATE_GAME_MARKET = keccak256("ACE.PRIVATE_GAME.USDC.V1");
    uint256 private constant PRIVATE_ID_BASE = uint256(1) << 255;
    ISharedJudgmentLiquidityController private immutable controller;
    address private immutable hub;
    bytes32 private immutable bindingsHash;

    error InvalidPrivateGameConfig();
    error OnlyPrivateGameGovernance();
    error OnlyPrivateGameServer();
    error PrivateGamePaused();
    error InvalidPrivateCommitment();
    error InvalidPrivateBet();
    error PrivateGameCapacity();
    error InvalidPrivateReveal();

    event PrivateGameConfigured(uint64 indexed version, PrivateGameStorage.Config config);
    event PrivateGameLimitsConfigured(uint64 indexed version, uint16 stakeCapBps, uint16 maxPendingPerWallet);
    event PrivateGameCommitted(bytes32 indexed commitment, address indexed player, uint64 expiresAt);
    event PrivateGameBetPlaced(uint256 indexed betId, address indexed player, bytes32 indexed commitment,
        bytes32 clientSeed, uint8 modulo, uint8 rollUnder, bool over, uint256 stake, uint256 winPayout, uint64 deadline);
    event PrivateGameSettled(uint256 indexed betId, uint256 outcome, uint256 payout, bytes32 serverSeed);
    event PrivateGameRefunded(uint256 indexed betId, uint256 amount);

    constructor(address nativeController, address usdcController) {
        controller = ISharedJudgmentLiquidityController(usdcController);
        address nativeVault = ISharedJudgmentLiquidityController(nativeController).poolVault();
        address usdcVault = controller.poolVault();
        hub = IPrivateGameVaultGovernance(usdcVault).governanceHub();
        if (hub != IPrivateGameVaultGovernance(nativeVault).governanceHub() ||
            IGovernanceHub(hub).authorityEpoch() == 0 || controller.asset() == address(0))
            revert InvalidPrivateGameConfig();
        bindingsHash = keccak256(abi.encode(block.chainid, nativeController, usdcController, nativeVault, usdcVault));
    }

    function sharedControllerBindingsHash() external view returns (bytes32) { return bindingsHash; }

    function configurePrivateGame(address server, uint16 payoutBps, uint16 maxPending, uint32 revealSeconds,
        uint256 minStake, uint256 maxStake, bool enabled) external
    {
        if (msg.sender != hub) revert OnlyPrivateGameGovernance();
        PrivateGameStorage.State storage s = PrivateGameStorage.state();
        if (server == address(0) || payoutBps == 0 || payoutBps > 10000 ||
            maxPending == 0 || uint256(maxPending) + 2 > IPrivateGameControllerLimits(address(controller)).maxOpenRounds() ||
            maxPending < s.pending || revealSeconds < 60 || revealSeconds > 1 hours || minStake < 1000 || maxStake < minStake ||
            (enabled && (s.stakeCapBps == 0 || s.maxPendingPerWallet == 0)))
            revert InvalidPrivateGameConfig();
        s.config = PrivateGameStorage.Config(server, payoutBps, maxPending, revealSeconds,
            s.config.version + 1, enabled, minStake, maxStake);
        emit PrivateGameConfigured(s.config.version, s.config);
    }

    function configurePrivateGameLimits(uint16 stakeCapBps, uint16 maxPendingPerWallet) external {
        if (msg.sender != hub) revert OnlyPrivateGameGovernance();
        PrivateGameStorage.State storage s = PrivateGameStorage.state();
        if (stakeCapBps == 0 || stakeCapBps > 10000 || maxPendingPerWallet == 0 ||
            uint256(maxPendingPerWallet) + 2 > IPrivateGameControllerLimits(address(controller)).maxOpenRounds() || s.pending != 0)
            revert InvalidPrivateGameConfig();
        s.stakeCapBps = stakeCapBps;
        s.maxPendingPerWallet = maxPendingPerWallet;
        ++s.config.version;
        emit PrivateGameLimitsConfigured(s.config.version, stakeCapBps, maxPendingPerWallet);
    }

    function privateGameLimits() external view returns (uint16 stakeCapBps, uint16 maxPendingPerWallet) {
        PrivateGameStorage.State storage s = PrivateGameStorage.state();
        return (s.stakeCapBps, s.maxPendingPerWallet);
    }

    function privateGamePending(address player) external view returns (uint256) {
        return PrivateGameStorage.state().pendingByPlayer[player];
    }

    /// @notice Gross fair-payout bound, separate from the Controller's net-loss budget.
    /// A quote below minStake means there is insufficient capacity for this game.
    function maxPrivateGameStake(uint8 modulo, uint8 rollUnder) public view returns (uint256) {
        if (modulo < 2 || modulo > 100 || rollUnder == 0 || rollUnder >= modulo) revert InvalidPrivateBet();
        PrivateGameStorage.State storage s = PrivateGameStorage.state();
        uint256 backing = ISharedPoolVault(controller.poolVault()).riskBackingAssets();
        uint256 cap = Math.mulDiv(Math.mulDiv(backing, s.stakeCapBps, 10000), rollUnder, modulo);
        return Math.min(cap, s.config.maxStake);
    }

    function privateGameConfig() external view returns (PrivateGameStorage.Config memory, uint256 pending) {
        PrivateGameStorage.State storage s = PrivateGameStorage.state();
        return (s.config, s.pending);
    }
    function privateGameBet(uint256 id) external view returns (PrivateGameStorage.Bet memory) {
        return PrivateGameStorage.state().bets[id];
    }
    function privateGameCommitment(bytes32 commitment) external view returns (PrivateGameStorage.Commitment memory) {
        return PrivateGameStorage.state().commitments[commitment];
    }

    /// @dev commitment = keccak256(abi.encode(serverSeed)). Never reuse a seed.
    function commitPrivateGame(bytes32 commitment, address player, uint64 expiresAt) external {
        PrivateGameStorage.State storage s = PrivateGameStorage.state();
        if (msg.sender != s.config.server) revert OnlyPrivateGameServer();
        _requireOpen(s.config);
        if (commitment == bytes32(0) || player == address(0) || s.commitments[commitment].player != address(0) ||
            expiresAt <= block.timestamp || expiresAt > block.timestamp + 1 hours)
            revert InvalidPrivateCommitment();
        s.commitments[commitment] = PrivateGameStorage.Commitment(player, expiresAt, block.number, false);
        emit PrivateGameCommitted(commitment, player, expiresAt);
    }

    function placePrivateGameBet(bytes32 commitment, bytes32 clientSeed, uint256 stake,
        uint8 modulo, uint8 rollUnder, bool over, uint64 configVersion) external nonReentrant returns (uint256 id)
    {
        PrivateGameStorage.State storage s = PrivateGameStorage.state();
        PrivateGameStorage.Config memory config = s.config;
        _requireOpen(config);
        PrivateGameStorage.Commitment storage c = s.commitments[commitment];
        if (c.player != msg.sender || c.consumed || block.timestamp >= c.expiresAt || block.number <= c.blockNumber)
            revert InvalidPrivateCommitment();
        if (config.version != configVersion || modulo < 2 || modulo > 100 || rollUnder == 0 || rollUnder >= modulo ||
            stake < config.minStake || stake > maxPrivateGameStake(modulo, rollUnder)) revert InvalidPrivateBet();
        IPrivateGameControllerLimits limits = IPrivateGameControllerLimits(address(controller));
        if (s.pending >= config.maxPending || s.pendingByPlayer[msg.sender] >= s.maxPendingPerWallet ||
            limits.globalOpenRoundCount() + 2 >= limits.maxOpenRounds())
            revert PrivateGameCapacity();
        uint256 fairPayout = Math.mulDiv(stake, modulo, rollUnder);
        uint256 winPayout = Math.mulDiv(fairPayout, config.payoutBps, 10000);
        if (winPayout == 0 || s.sequence >= PRIVATE_ID_BASE - 1) revert InvalidPrivateBet();
        id = PRIVATE_ID_BASE + ++s.sequence;
        c.consumed = true;
        ++s.pending;
        ++s.pendingByPlayer[msg.sender];
        uint64 deadline = uint64(block.timestamp) + config.revealSeconds;
        // Freeze contextual inputs now. Reveal time/block can never change the draw.
        bytes32 context = keccak256(abi.encode(block.chainid, address(this), id, msg.sender,
            clientSeed, block.timestamp, blockhash(block.number - 1)));
        s.bets[id] = PrivateGameStorage.Bet(msg.sender, commitment, context, stake, fairPayout, winPayout,
            deadline, modulo, rollUnder, over, false);
        controller.openMarketRoundCapacity(PRIVATE_GAME_MARKET, id);
        controller.commitMarketJudgmentFromWallet(PRIVATE_GAME_MARKET, id, id, msg.sender, stake, fairPayout);
        // Full fair payout also covers the principal refund and protocol edge shares.
        controller.increaseMarketRoundReservedPayout(PRIVATE_GAME_MARKET, id, fairPayout);
        emit PrivateGameBetPlaced(id, msg.sender, commitment, clientSeed, modulo, rollUnder, over, stake, winPayout, deadline);
    }

    function revealPrivateGame(uint256 id, bytes32 serverSeed) external nonReentrant {
        PrivateGameStorage.State storage s = PrivateGameStorage.state();
        PrivateGameStorage.Bet storage bet = s.bets[id];
        if (bet.player == address(0) || bet.settled || block.timestamp >= bet.revealDeadline ||
            keccak256(abi.encode(serverSeed)) != bet.commitment) revert InvalidPrivateReveal();
        uint256 outcome = uint256(keccak256(abi.encode(serverSeed, bet.entropyContext))) % bet.modulo;
        bool won = bet.over ? outcome >= bet.modulo - bet.rollUnder : outcome < bet.rollUnder;
        uint256 payout = won ? bet.winPayout : 0;
        bet.settled = true;
        --s.pending;
        --s.pendingByPlayer[bet.player];
        controller.settleMarketRoundPayoutPool(PRIVATE_GAME_MARKET, id, payout, won ? bet.fairPayout - payout : 0);
        controller.allocateSettledJudgmentPayout(id, payout);
        emit PrivateGameSettled(id, outcome, payout, serverSeed);
    }

    function refundPrivateGame(uint256 id) external nonReentrant {
        PrivateGameStorage.State storage s = PrivateGameStorage.state();
        PrivateGameStorage.Bet storage bet = s.bets[id];
        if (bet.player == address(0) || bet.settled || block.timestamp < bet.revealDeadline)
            revert InvalidPrivateBet();
        bet.settled = true;
        --s.pending;
        --s.pendingByPlayer[bet.player];
        controller.refundMarketRoundPayoutPool(PRIVATE_GAME_MARKET, id);
        controller.allocateSettledJudgmentPayout(id, bet.stake);
        emit PrivateGameRefunded(id, bet.stake);
    }

    function _requireOpen(PrivateGameStorage.Config memory config) private view {
        if (!config.enabled || IGovernanceHub(hub).outflowsPaused() ||
            ISharedJudgmentDiamondRoot(address(this)).startsFrozen()) revert PrivateGamePaused();
    }
}
