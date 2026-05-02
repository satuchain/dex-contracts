// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    SafeERC20
} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {
    ReentrancyGuard
} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface IFarmLeaderboard {
    function getTopStakers(
        uint256 pid,
        uint8 n
    ) external view returns (address[] memory addrs, uint256[] memory amts);
}

interface IMasterChefEventLock {
    function setPoolEventLock(uint256 pid, uint64 lockFrom, uint64 lockUntil) external;
    function userInfo(uint256 pid, address user) external view returns (uint256 amount, uint256 rewardDebt, uint64 lastDepositTime);
}

/**
 * ============================================================================
 *  SatuFarmEventRewards v3 — Multi-Tier + Submitter Events + Approval
 *
 *  Tier System:
 *    Tier 1 — Top Stakers: Top N from leaderboard, reward per rank
 *    Tier 2 — Participation: All who stake >= minStake, shared equally
 *    Tier 3 — Lucky Draw: Random N winners from participants (commit-reveal)
 *
 *  Flow:
 *    1. Submitter/Admin proposeEvent() → status PENDING
 *    2. Submitter depositReward() → prove via tx hash
 *    3. Admin approveEvent() → LP auto-lock, status APPROVED
 *       or Admin rejectEvent() → reward returned to creator
 *    4. Event runs (start → end), LP locked
 *    5. Event ends → finalize() reads leaderboard + calculates tiers
 *    6. Winner/participant claim()
 *    7. All claimed → event COMPLETED, only then can a new event be created for this pool
 *
 *  Rules:
 *    - 1 active event per pool (must be COMPLETED before creating a new one)
 *    - Event fee: configurable (default 0, can be set by admin)
 *    - Withdraw reward: admin only (security)
 *    - Submitter can propose events for the pool they submitted
 * ============================================================================
 */
contract SatuFarmEventRewards is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /* ---------------------------------------------------------------------- */
    /*                                Constants                               */
    /* ---------------------------------------------------------------------- */

    uint8 public constant MAX_TOP = 10;
    uint8 public constant MAX_LUCKY = 20;
    uint256 private constant BPS = 10_000;

    /* ---------------------------------------------------------------------- */
    /*                                  Enums                                 */
    /* ---------------------------------------------------------------------- */

    enum EventStatus {
        Pending,     // 0 — waiting for admin approval
        Approved,    // 1 — approved, waiting for start time
        Active,      // 2 — in progress (startTs <= now < endTs) — status logic in view
        Rejected,    // 3 — rejected by admin, reward returned
        Finalized,   // 4 — event ended, winners determined
        Completed    // 5 — all tier 1 winners have claimed, new event can be created
    }

    /* ---------------------------------------------------------------------- */
    /*                                 Structs                                */
    /* ---------------------------------------------------------------------- */

    struct TierConfig {
        // Tier 1: Top Stakers
        uint8 topN;                          // 1..10
        uint256[MAX_TOP] topRewards;         // reward per rank

        // Tier 2: Participation (shared equally)
        bool participationEnabled;
        uint256 participationTotalReward;    // total reward to be shared equally
        uint256 participationMinStake;       // minimum LP staked to qualify

        // Tier 3: Lucky Draw
        bool luckyDrawEnabled;
        uint8 luckyDrawWinners;              // number of lucky draw winners (max 20)
        uint256 luckyDrawPerWinner;          // reward per lucky winner
    }

    struct EventData {
        // Creator & pool
        address creator;                     // submitter/admin who proposed
        uint256 pid;
        // Reward token
        IERC20 rewardToken;
        uint8 rewardTokenDecimals;
        // Timing
        uint64 startTimestamp;
        uint64 endTimestamp;
        // Status
        EventStatus status;
        uint64 createdAt;
        // Finalize
        uint256 finalizedBlock;
        // Tier 1 results
        address[MAX_TOP] topWinners;
        uint256[MAX_TOP] topWinnerStakes;
        // Tier 2 results
        uint256 participationQualified;      // number of users who qualified
        // Tier 3 results (lucky draw)
        uint256 luckyDrawSeed;               // seed for randomness
        bool luckyDrawCommitted;             // commit phase done
        bytes32 luckyDrawCommitHash;         // commit hash for reveal
        // Claim tracking
        uint256 tier1ClaimedCount;
    }

    /* ---------------------------------------------------------------------- */
    /*                                 Storage                                */
    /* ---------------------------------------------------------------------- */

    IFarmLeaderboard public immutable leaderboard;
    IMasterChefEventLock public immutable masterChef;

    /// @notice Fee for creating an event (default 0 = free). Configurable.
    uint256 public eventCreationFee;

    /// @notice Max participants per event (prevent gas limit on finalize). Default 500.
    uint256 public maxParticipantsPerEvent;
    address public feeWallet;

    /// @notice Authorized FarmFactory contract.
    address public farmFactory;

    /// @notice Authorized submitters: farmFactory sets this when farm is approved.
    mapping(address => mapping(uint256 => bool)) public isPoolSubmitter;

    uint256 public eventCount;
    mapping(uint256 => EventData) public events;
    mapping(uint256 => TierConfig) public tiers;

    // Per-event financials
    mapping(uint256 => uint256) public eventDeposited;
    mapping(uint256 => uint256) public eventTotalClaimed;

    // Per-pool: active event tracking (1 event per pool at a time)
    mapping(uint256 => uint256) public pidActiveEventId;
    mapping(uint256 => bool) public pidHasActiveEvent;

    // Claim tracking
    mapping(uint256 => mapping(address => bool)) public claimed;

    // Participant tracking
    mapping(uint256 => mapping(address => bool)) public isParticipant;
    mapping(uint256 => uint256) public participantCount;
    mapping(uint256 => address[]) public participantList;

    // Tier 2: track who qualified (set at finalize)
    mapping(uint256 => mapping(address => bool)) public isParticipationQualified;

    // Tier 3: lucky draw winners (set at finalize)
    mapping(uint256 => address[]) public luckyDrawWinnerList;
    mapping(uint256 => mapping(address => bool)) public isLuckyWinner;

    /* ---------------------------------------------------------------------- */
    /*                                  Events                                */
    /* ---------------------------------------------------------------------- */

    event EventProposed(
        uint256 indexed eventId,
        address indexed creator,
        uint256 indexed pid,
        address rewardToken,
        uint64 startTs,
        uint64 endTs
    );

    event EventApproved(uint256 indexed eventId);
    event EventRejected(uint256 indexed eventId, uint256 rewardReturned);

    event RewardDeposited(
        uint256 indexed eventId,
        address indexed from,
        uint256 amount
    );

    event EventFinalized(
        uint256 indexed eventId,
        uint256 tier1Winners,
        uint256 tier2Qualified,
        uint256 tier3Winners
    );

    event EventCompleted(uint256 indexed eventId);

    event Claimed(
        uint256 indexed eventId,
        address indexed user,
        uint8 tier,        // 1, 2, or 3
        uint256 amount
    );

    event RewardWithdrawn(
        uint256 indexed eventId,
        address indexed to,
        uint256 amount
    );

    event ParticipantJoined(
        uint256 indexed eventId,
        address indexed user
    );

    event LuckyDrawCommitted(uint256 indexed eventId, bytes32 commitHash);
    event LuckyDrawRevealed(uint256 indexed eventId, uint256 seed);

    event EventFeeUpdated(uint256 oldFee, uint256 newFee);
    event FeeWalletUpdated(address indexed oldWallet, address indexed newWallet);
    event PoolSubmitterSet(address indexed submitter, uint256 indexed pid, bool allowed);

    /* ---------------------------------------------------------------------- */
    /*                                  Errors                                */
    /* ---------------------------------------------------------------------- */

    error ZeroAddress();
    error EventNotFound();
    error InvalidTimeRange();
    error InvalidTopN();
    error InvalidRewardsConfig();
    error NotEnded();
    error NotFinalized();
    error NotWinner();
    error AlreadyClaimed();
    error RewardBalanceLow();
    error AlreadyFinalized();
    error AmountZero();
    error EventAlreadyStarted();
    error NotPending();
    error NotApproved();
    error PoolHasActiveEvent();
    error NotCreatorOrOwner();
    error InsufficientFee();
    error NativeTransferFailed();
    error AlreadyJoined();
    error MaxParticipantsReached();
    error EventEnded();
    error RewardNotFullyFunded();
    error NotAllClaimed();
    error LuckyDrawNotRevealed();
    error AlreadyCommitted();
    error InvalidReveal();
    error WithdrawOnlyAdmin();

    /* ---------------------------------------------------------------------- */
    /*                               Constructor                              */
    /* ---------------------------------------------------------------------- */

    constructor(
        address _leaderboard,
        address _masterChef,
        address _feeWallet,
        address initialOwner
    ) Ownable(initialOwner) {
        if (_leaderboard == address(0)) revert ZeroAddress();
        if (_masterChef == address(0)) revert ZeroAddress();
        if (initialOwner == address(0)) revert ZeroAddress();

        leaderboard = IFarmLeaderboard(_leaderboard);
        masterChef = IMasterChefEventLock(_masterChef);
        feeWallet = _feeWallet == address(0) ? initialOwner : _feeWallet;

        eventCreationFee = 0; // Free by default
        maxParticipantsPerEvent = 500;
    }

    /* ---------------------------------------------------------------------- */
    /*                            Permission Helpers                           */
    /* ---------------------------------------------------------------------- */

    /// @notice Set authorized FarmFactory contract.
    function setFarmFactory(address _factory) external onlyOwner {
        farmFactory = _factory;
    }

    /// @notice Set submitter permission. Callable by owner OR farmFactory.
    function setPoolSubmitter(address submitter, uint256 pid, bool allowed) external {
        if (msg.sender != owner() && msg.sender != farmFactory)
            revert NotCreatorOrOwner();
        isPoolSubmitter[submitter][pid] = allowed;
        emit PoolSubmitterSet(submitter, pid, allowed);
    }

    function _isCreatorOrOwner(address user, uint256 pid) internal view returns (bool) {
        return user == owner() || isPoolSubmitter[user][pid];
    }

    /* ---------------------------------------------------------------------- */
    /*                           PROPOSE EVENT                                */
    /* ---------------------------------------------------------------------- */

    /// @notice Propose a new event. Callable by submitter (for their pool) or admin.
    function proposeEvent(
        uint256 pid,
        IERC20 rewardToken,
        uint8 rewardTokenDecimals,
        uint64 startTs,
        uint64 endTs,
        // Tier 1
        uint8 topN,
        uint256[] calldata topRewards,
        // Tier 2
        bool participationEnabled,
        uint256 participationTotalReward,
        uint256 participationMinStake,
        // Tier 3
        bool luckyDrawEnabled,
        uint8 luckyDrawWinners,
        uint256 luckyDrawPerWinner
    ) external payable returns (uint256 eventId) {
        // Permission check
        if (!_isCreatorOrOwner(msg.sender, pid)) revert NotCreatorOrOwner();

        // Validations
        if (address(rewardToken) == address(0)) revert ZeroAddress();
        if (startTs >= endTs) revert InvalidTimeRange();
        if (startTs <= uint64(block.timestamp)) revert InvalidTimeRange();
        if (topN == 0 || topN > MAX_TOP) revert InvalidTopN();
        if (topRewards.length != topN) revert InvalidRewardsConfig();
        if (luckyDrawEnabled && luckyDrawWinners == 0) revert InvalidRewardsConfig();
        if (luckyDrawEnabled && luckyDrawWinners > MAX_LUCKY) revert InvalidRewardsConfig();

        // 1 active event per pool — must be COMPLETED or no existing event
        if (pidHasActiveEvent[pid]) revert PoolHasActiveEvent();

        // Event creation fee (default 0)
        if (eventCreationFee > 0) {
            if (msg.value < eventCreationFee) revert InsufficientFee();
            _sendNative(feeWallet, eventCreationFee);
            uint256 excess = msg.value - eventCreationFee;
            if (excess > 0) _sendNative(msg.sender, excess);
        }

        // Create event
        eventId = eventCount++;
        EventData storage ev = events[eventId];
        TierConfig storage tier = tiers[eventId];

        ev.creator = msg.sender;
        ev.pid = pid;
        ev.rewardToken = rewardToken;
        ev.rewardTokenDecimals = rewardTokenDecimals;
        ev.startTimestamp = startTs;
        ev.endTimestamp = endTs;
        ev.status = EventStatus.Pending;
        ev.createdAt = uint64(block.timestamp);

        // Tier 1: Top stakers
        tier.topN = topN;
        for (uint256 i = 0; i < topN; i++) {
            tier.topRewards[i] = topRewards[i];
        }

        // Tier 2: Participation
        tier.participationEnabled = participationEnabled;
        tier.participationTotalReward = participationTotalReward;
        tier.participationMinStake = participationMinStake;

        // Tier 3: Lucky draw
        tier.luckyDrawEnabled = luckyDrawEnabled;
        tier.luckyDrawWinners = luckyDrawWinners;
        tier.luckyDrawPerWinner = luckyDrawPerWinner;

        // Track event for this pool (active flag set on approve, not here)
        pidActiveEventId[pid] = eventId;

        emit EventProposed(eventId, msg.sender, pid, address(rewardToken), startTs, endTs);
    }

    /* ---------------------------------------------------------------------- */
    /*                              DEPOSIT REWARD                            */
    /* ---------------------------------------------------------------------- */

    /// @notice Deposit reward token for an event. Submitter must deposit before admin approval.
    /// @notice Deposit reward. Only allowed when status is Pending or Approved.
    function depositReward(uint256 eventId, uint256 amount) external {
        EventData storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        if (ev.status != EventStatus.Pending && ev.status != EventStatus.Approved) revert NotPending();
        if (amount == 0) revert AmountZero();

        ev.rewardToken.safeTransferFrom(msg.sender, address(this), amount);
        eventDeposited[eventId] += amount;
        emit RewardDeposited(eventId, msg.sender, amount);
    }

    /// @notice Calculate total reward needed for this event.
    function getTotalRewardNeeded(uint256 eventId) public view returns (uint256 total) {
        TierConfig storage tier = tiers[eventId];

        // Tier 1
        for (uint256 i = 0; i < tier.topN; i++) {
            total += tier.topRewards[i];
        }
        // Tier 2
        if (tier.participationEnabled) {
            total += tier.participationTotalReward;
        }
        // Tier 3
        if (tier.luckyDrawEnabled) {
            total += uint256(tier.luckyDrawWinners) * tier.luckyDrawPerWinner;
        }
    }

    /* ---------------------------------------------------------------------- */
    /*                        ADMIN: APPROVE / REJECT                         */
    /* ---------------------------------------------------------------------- */

    /// @notice Admin approve event. Reward must already be sufficiently deposited.
    function approveEvent(uint256 eventId) external onlyOwner {
        EventData storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        if (ev.status != EventStatus.Pending) revert NotPending();

        // Check reward fully funded
        uint256 needed = getTotalRewardNeeded(eventId);
        if (eventDeposited[eventId] < needed) revert RewardNotFullyFunded();

        ev.status = EventStatus.Approved;

        // Mark pool as having active event (set here, not on propose)
        pidHasActiveEvent[ev.pid] = true;

        // Auto-lock LP in MasterChef
        masterChef.setPoolEventLock(ev.pid, ev.startTimestamp, ev.endTimestamp);

        emit EventApproved(eventId);
    }

    /// @notice Admin reject event. Reward is returned to the creator.
    function rejectEvent(uint256 eventId) external onlyOwner {
        EventData storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        if (ev.status != EventStatus.Pending) revert NotPending();

        ev.status = EventStatus.Rejected;

        // Free up pool slot
        pidHasActiveEvent[ev.pid] = false;

        // Return deposited rewards to creator
        uint256 deposited = eventDeposited[eventId];
        if (deposited > 0) {
            eventDeposited[eventId] = 0;
            ev.rewardToken.safeTransfer(ev.creator, deposited);
        }

        emit EventRejected(eventId, deposited);
    }

    /* ---------------------------------------------------------------------- */
    /*                          JOIN EVENT (opt-in)                            */
    /* ---------------------------------------------------------------------- */

    /// @notice Join event. Required for Tier 2 (participation) and Tier 3 (lucky draw).
    ///         User must already have staked LP in this pool.
    function joinEvent(uint256 eventId) external {
        EventData storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        if (ev.status != EventStatus.Approved) revert NotApproved();
        if (block.timestamp >= ev.endTimestamp) revert EventEnded();
        if (isParticipant[eventId][msg.sender]) revert AlreadyJoined();
        if (participantCount[eventId] >= maxParticipantsPerEvent) revert MaxParticipantsReached();

        isParticipant[eventId][msg.sender] = true;
        participantCount[eventId] += 1;
        participantList[eventId].push(msg.sender);

        emit ParticipantJoined(eventId, msg.sender);
    }

    /* ---------------------------------------------------------------------- */
    /*                       LUCKY DRAW: COMMIT-REVEAL                        */
    /* ---------------------------------------------------------------------- */

    /// @notice Admin commit hash for lucky draw (before finalize).
    ///         commitHash = keccak256(abi.encodePacked(secretSeed))
    /// @notice Commit hash MUST be done before the event ends for fairness.
    function commitLuckyDraw(uint256 eventId, bytes32 commitHash) external onlyOwner {
        EventData storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        if (ev.status != EventStatus.Approved) revert NotApproved();
        if (ev.luckyDrawCommitted) revert AlreadyCommitted();

        TierConfig storage tier = tiers[eventId];
        if (!tier.luckyDrawEnabled) revert InvalidRewardsConfig();

        ev.luckyDrawCommitHash = commitHash;
        ev.luckyDrawCommitted = true;

        emit LuckyDrawCommitted(eventId, commitHash);
    }

    /// @notice Admin reveal seed for lucky draw (during finalize).
    function _revealAndSelectLuckyWinners(
        uint256 eventId,
        uint256 secretSeed
    ) internal {
        EventData storage ev = events[eventId];
        TierConfig storage tier = tiers[eventId];

        // Verify commit
        if (ev.luckyDrawCommitHash != keccak256(abi.encodePacked(secretSeed)))
            revert InvalidReveal();

        ev.luckyDrawSeed = secretSeed;

        // Combine seed with on-chain data for final randomness
        uint256 finalSeed = uint256(keccak256(abi.encodePacked(
            secretSeed,
            block.prevrandao,
            block.timestamp,
            eventId
        )));

        // Select winners from participant list
        address[] storage participants = participantList[eventId];
        uint256 totalParticipants = participants.length;

        if (totalParticipants == 0) return;

        uint8 winnersToSelect = tier.luckyDrawWinners;
        if (winnersToSelect > totalParticipants) {
            winnersToSelect = uint8(totalParticipants);
        }

        // Fisher-Yates shuffle (partial) to select random winners
        // We work on a copy of indices to avoid modifying storage
        uint256[] memory indices = new uint256[](totalParticipants);
        for (uint256 i = 0; i < totalParticipants; i++) {
            indices[i] = i;
        }

        for (uint256 i = 0; i < winnersToSelect; i++) {
            uint256 remaining = totalParticipants - i;
            uint256 rand = uint256(keccak256(abi.encodePacked(finalSeed, i))) % remaining;
            uint256 selectedIdx = indices[i + rand];

            // Swap
            indices[i + rand] = indices[i];
            indices[i] = selectedIdx;

            address winner = participants[selectedIdx];

            // Skip tier 1 winners (they already got top reward)
            bool isTier1 = false;
            for (uint256 j = 0; j < tier.topN; j++) {
                if (ev.topWinners[j] == winner) {
                    isTier1 = true;
                    break;
                }
            }

            if (!isTier1) {
                luckyDrawWinnerList[eventId].push(winner);
                isLuckyWinner[eventId][winner] = true;
            } else {
                // Need one more winner, extend loop if possible
                if (winnersToSelect < totalParticipants) {
                    winnersToSelect++;
                }
            }

            // Cap at max lucky draw winners
            if (luckyDrawWinnerList[eventId].length >= tier.luckyDrawWinners) break;
        }
    }

    /* ---------------------------------------------------------------------- */
    /*                              FINALIZE                                  */
    /* ---------------------------------------------------------------------- */

    /// @notice Finalize event. Read leaderboard, calculate tier 2, select lucky draw.
    /// @param secretSeed Seed for lucky draw (must match commitHash). Pass 0 if no lucky draw.
    function finalize(uint256 eventId, uint256 secretSeed) external onlyOwner {
        EventData storage ev = events[eventId];
        TierConfig storage tier = tiers[eventId];

        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        if (ev.status == EventStatus.Finalized || ev.status == EventStatus.Completed)
            revert AlreadyFinalized();
        if (ev.status != EventStatus.Approved) revert NotApproved();
        if (block.timestamp < ev.endTimestamp) revert NotEnded();

        // ── TIER 1: Top Stakers ──
        (address[] memory top, uint256[] memory amts) = leaderboard
            .getTopStakers(ev.pid, tier.topN);

        for (uint256 i = 0; i < tier.topN; i++) {
            ev.topWinners[i] = top[i];
            ev.topWinnerStakes[i] = amts[i];
        }

        // ── TIER 2: Participation (all participants who stake >= minStake) ──
        if (tier.participationEnabled) {
            address[] storage participants = participantList[eventId];
            uint256 qualifiedCount = 0;

            for (uint256 i = 0; i < participants.length; i++) {
                address user = participants[i];
                (uint256 stakedAmount,,) = masterChef.userInfo(ev.pid, user);

                if (stakedAmount >= tier.participationMinStake) {
                    isParticipationQualified[eventId][user] = true;
                    qualifiedCount++;
                }
            }
            ev.participationQualified = qualifiedCount;
        }

        // ── TIER 3: Lucky Draw ──
        if (tier.luckyDrawEnabled && ev.luckyDrawCommitted) {
            _revealAndSelectLuckyWinners(eventId, secretSeed);
        }

        ev.finalizedBlock = block.number;
        ev.status = EventStatus.Finalized;

        emit EventFinalized(
            eventId,
            tier.topN,
            ev.participationQualified,
            luckyDrawWinnerList[eventId].length
        );

        emit LuckyDrawRevealed(eventId, secretSeed);
    }

    /* ---------------------------------------------------------------------- */
    /*                                 CLAIM                                  */
    /* ---------------------------------------------------------------------- */

    /// @notice Claim reward. Check all tiers the user qualifies for.
    function claim(uint256 eventId) external nonReentrant {
        EventData storage ev = events[eventId];
        TierConfig storage tier = tiers[eventId];

        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        if (ev.status != EventStatus.Finalized && ev.status != EventStatus.Completed)
            revert NotFinalized();
        if (claimed[eventId][msg.sender]) revert AlreadyClaimed();

        uint256 totalReward = 0;
        uint8 highestTier = 0;

        // ── CHECK TIER 1: Top Staker ──
        for (uint256 i = 0; i < tier.topN; i++) {
            if (ev.topWinners[i] == msg.sender) {
                totalReward += tier.topRewards[i];
                highestTier = 1;
                break;
            }
        }

        // ── CHECK TIER 2: Participation ──
        if (tier.participationEnabled && isParticipationQualified[eventId][msg.sender]) {
            if (ev.participationQualified > 0) {
                uint256 share = tier.participationTotalReward / ev.participationQualified;
                totalReward += share;
                if (highestTier == 0) highestTier = 2;
            }
        }

        // ── CHECK TIER 3: Lucky Draw ──
        if (tier.luckyDrawEnabled && isLuckyWinner[eventId][msg.sender]) {
            totalReward += tier.luckyDrawPerWinner;
            if (highestTier == 0) highestTier = 3;
        }

        if (totalReward == 0) revert NotWinner();

        // Check per-event available (not cross-event)
        uint256 eventAvailable = eventDeposited[eventId] - eventTotalClaimed[eventId];
        if (totalReward > eventAvailable) revert RewardBalanceLow();

        // Also check actual contract balance
        uint256 bal = ev.rewardToken.balanceOf(address(this));
        if (bal < totalReward) revert RewardBalanceLow();

        claimed[eventId][msg.sender] = true;
        eventTotalClaimed[eventId] += totalReward;

        // Track tier 1 claims for completion check
        for (uint256 i = 0; i < tier.topN; i++) {
            if (ev.topWinners[i] == msg.sender) {
                ev.tier1ClaimedCount++;
                break;
            }
        }

        ev.rewardToken.safeTransfer(msg.sender, totalReward);

        emit Claimed(eventId, msg.sender, highestTier, totalReward);

        // Auto-complete: if all tier 1 winners have claimed
        _tryComplete(eventId);
    }

    /* ---------------------------------------------------------------------- */
    /*                          COMPLETE EVENT                                */
    /* ---------------------------------------------------------------------- */

    /// @notice Mark event as completed. Callable by admin manually or auto after all tier 1 claims.
    function completeEvent(uint256 eventId) external {
        _tryComplete(eventId);
    }

    function _tryComplete(uint256 eventId) internal {
        EventData storage ev = events[eventId];
        TierConfig storage tier = tiers[eventId];

        if (ev.status != EventStatus.Finalized) return;

        // Check: all tier 1 winners have claimed (or address(0) = empty slot)
        bool allClaimed = true;
        for (uint256 i = 0; i < tier.topN; i++) {
            if (ev.topWinners[i] != address(0) && !claimed[eventId][ev.topWinners[i]]) {
                allClaimed = false;
                break;
            }
        }

        if (!allClaimed) return;

        ev.status = EventStatus.Completed;

        // Free up pool slot — now a new event can be created for this pool
        pidHasActiveEvent[ev.pid] = false;

        emit EventCompleted(eventId);
    }

    /// @notice Admin force-complete (if winners do not claim for a long time).
    function forceComplete(uint256 eventId) external onlyOwner {
        EventData storage ev = events[eventId];
        if (ev.status != EventStatus.Finalized) revert NotFinalized();

        ev.status = EventStatus.Completed;
        pidHasActiveEvent[ev.pid] = false;

        emit EventCompleted(eventId);
    }

    /* ---------------------------------------------------------------------- */
    /*                      ADMIN: WITHDRAW / CONFIG                          */
    /* ---------------------------------------------------------------------- */

    /// @notice Admin withdraw remaining reward (only after completed or rejected).
    function withdrawReward(
        uint256 eventId,
        address to,
        uint256 amount
    ) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert AmountZero();

        EventData storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();

        // Only allowed to withdraw after completed or rejected
        if (ev.status != EventStatus.Completed && ev.status != EventStatus.Rejected)
            revert WithdrawOnlyAdmin();

        uint256 available = eventDeposited[eventId] - eventTotalClaimed[eventId];
        require(amount <= available, "amount>available");

        uint256 contractBal = ev.rewardToken.balanceOf(address(this));
        require(amount <= contractBal, "amount>contract bal");

        eventDeposited[eventId] -= amount;
        ev.rewardToken.safeTransfer(to, amount);

        emit RewardWithdrawn(eventId, to, amount);
    }

    function setMaxParticipants(uint256 _max) external onlyOwner {
        maxParticipantsPerEvent = _max;
    }

    function setEventCreationFee(uint256 _fee) external onlyOwner {
        emit EventFeeUpdated(eventCreationFee, _fee);
        eventCreationFee = _fee;
    }

    function setFeeWallet(address _wallet) external onlyOwner {
        if (_wallet == address(0)) revert ZeroAddress();
        emit FeeWalletUpdated(feeWallet, _wallet);
        feeWallet = _wallet;
    }

    /* ---------------------------------------------------------------------- */
    /*                              VIEW HELPERS                              */
    /* ---------------------------------------------------------------------- */

    /// @notice Get effective status (Approved becomes Active if within time window).
    function getEventStatus(uint256 eventId) external view returns (EventStatus) {
        EventData storage ev = events[eventId];
        if (ev.status == EventStatus.Approved) {
            if (block.timestamp >= ev.startTimestamp && block.timestamp < ev.endTimestamp) {
                return EventStatus.Active;
            }
        }
        return ev.status;
    }

    function getEventSummary(uint256 eventId) external view returns (
        address creator,
        uint256 pid,
        address rewardToken,
        uint64 startTs,
        uint64 endTs,
        EventStatus status,
        uint256 deposited,
        uint256 totalClaimed,
        uint256 totalNeeded,
        uint256 participants
    ) {
        EventData storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();

        creator = ev.creator;
        pid = ev.pid;
        rewardToken = address(ev.rewardToken);
        startTs = ev.startTimestamp;
        endTs = ev.endTimestamp;
        status = ev.status;
        if (status == EventStatus.Approved &&
            block.timestamp >= ev.startTimestamp &&
            block.timestamp < ev.endTimestamp) {
            status = EventStatus.Active;
        }
        deposited = eventDeposited[eventId];
        totalClaimed = eventTotalClaimed[eventId];
        totalNeeded = getTotalRewardNeeded(eventId);
        participants = participantCount[eventId];
    }

    function getTierConfig(uint256 eventId) external view returns (
        // Tier 1
        uint8 topN,
        uint256[] memory topRewards,
        // Tier 2
        bool participationEnabled,
        uint256 participationTotalReward,
        uint256 participationMinStake,
        uint256 participationQualified,
        // Tier 3
        bool luckyDrawEnabled,
        uint8 luckyDrawWinners,
        uint256 luckyDrawPerWinner
    ) {
        TierConfig storage tier = tiers[eventId];
        EventData storage ev = events[eventId];

        topN = tier.topN;
        topRewards = new uint256[](topN);
        for (uint256 i = 0; i < topN; i++) {
            topRewards[i] = tier.topRewards[i];
        }

        participationEnabled = tier.participationEnabled;
        participationTotalReward = tier.participationTotalReward;
        participationMinStake = tier.participationMinStake;
        participationQualified = ev.participationQualified;

        luckyDrawEnabled = tier.luckyDrawEnabled;
        luckyDrawWinners = tier.luckyDrawWinners;
        luckyDrawPerWinner = tier.luckyDrawPerWinner;
    }

    function getTopWinners(uint256 eventId) external view returns (
        address[] memory addrs,
        uint256[] memory stakes,
        uint256[] memory rewards,
        bool[] memory hasClaimed
    ) {
        EventData storage ev = events[eventId];
        TierConfig storage tier = tiers[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();

        uint8 n = tier.topN;
        addrs = new address[](n);
        stakes = new uint256[](n);
        rewards = new uint256[](n);
        hasClaimed = new bool[](n);

        for (uint256 i = 0; i < n; i++) {
            addrs[i] = ev.topWinners[i];
            stakes[i] = ev.topWinnerStakes[i];
            rewards[i] = tier.topRewards[i];
            hasClaimed[i] = claimed[eventId][ev.topWinners[i]];
        }
    }

    function getLuckyDrawWinners(uint256 eventId) external view returns (
        address[] memory winners,
        uint256 perWinnerReward
    ) {
        TierConfig storage tier = tiers[eventId];
        winners = luckyDrawWinnerList[eventId];
        perWinnerReward = tier.luckyDrawPerWinner;
    }

    /// @notice Check how much reward a user can claim.
    function getClaimableReward(uint256 eventId, address user) external view returns (
        uint256 totalReward,
        bool tier1,
        bool tier2,
        bool tier3
    ) {
        EventData storage ev = events[eventId];
        TierConfig storage tier = tiers[eventId];

        if (claimed[eventId][user]) return (0, false, false, false);
        if (ev.status != EventStatus.Finalized && ev.status != EventStatus.Completed)
            return (0, false, false, false);

        // Tier 1
        for (uint256 i = 0; i < tier.topN; i++) {
            if (ev.topWinners[i] == user) {
                totalReward += tier.topRewards[i];
                tier1 = true;
                break;
            }
        }

        // Tier 2
        if (tier.participationEnabled && isParticipationQualified[eventId][user]) {
            if (ev.participationQualified > 0) {
                totalReward += tier.participationTotalReward / ev.participationQualified;
                tier2 = true;
            }
        }

        // Tier 3
        if (tier.luckyDrawEnabled && isLuckyWinner[eventId][user]) {
            totalReward += tier.luckyDrawPerWinner;
            tier3 = true;
        }
    }

    function getLiveLeaderboard(uint256 eventId) external view returns (
        address[] memory addrs,
        uint256[] memory amts
    ) {
        EventData storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        (addrs, amts) = leaderboard.getTopStakers(ev.pid, tiers[eventId].topN);
    }

    function getParticipants(uint256 eventId) external view returns (address[] memory) {
        return participantList[eventId];
    }

    /* ---------------------------------------------------------------------- */
    /*                                 Internal                               */
    /* ---------------------------------------------------------------------- */

    function _sendNative(address to, uint256 amount) internal {
        (bool ok, ) = payable(to).call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
    }
}
