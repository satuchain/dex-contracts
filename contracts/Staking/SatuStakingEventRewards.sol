// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    SafeERC20
} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {
    ReentrancyGuard
} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {ISatuMultiStaking} from "../interfaces/ISatuMultiStaking.sol";

interface IStakingFactorySubmitter {
    function isSubmitterOf(uint256 pid, address caller) external view returns (bool);
}

/**
 * @title SatuStakingEventRewards
 * @notice Top-3 leaderboard event rewards with AUTO snapshot/finalize on first claim.
 *
 * - No admin action required after endTimestamp
 * - First claim after endTimestamp auto-snapshots winners from staking.getTopStakers(pid)
 * - Auto-finalizes and opens claim immediately after endTimestamp (or now)
 * - Owner can pause/unpause event or emergency stop claims (anti-cheat)
 *
 * Notes:
 * - Reward token is ANY ERC20 (USDT, SATU, etc.)
 * - Reward budget is "deposited[eventId]" inside this contract
 * - Per-event accounting: deposited / claimedTotal
 *
 * IMPORTANT (verification friendliness):
 * - Use NON-IMMUTABLE staking storage to avoid explorer verify issues with immutables+viaIR.
 */
contract SatuStakingEventRewards is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // -----------------------------
    // Types
    // -----------------------------
    struct EventConfig {
        uint256 pid;
        IERC20 rewardToken; // ANY ERC20 (SATU, USDT, etc.)
        uint8 rewardTokenDecimals; // UI-only
        uint64 startTimestamp;
        uint64 endTimestamp;
        uint256[3] rewardAmounts; // fixed rewards top1/top2/top3
        uint16 minStakeBps; // winner must keep >= minStakeBps of snapshot stake (0 disables)
        // Snapshot
        bool snapshotTaken;
        address[3] snapshotWinners;
        uint256[3] snapshotStakeAmounts;
        uint256 snapshotBlock;
        // Claim window
        uint64 claimStartTimestamp; // auto-set when finalized
        bool finalized;
        // Admin safety
        bool paused; // pause claims (anti-cheat / incident)
        bool emergencyStop; // permanently stop claims for this event (optional)
    }

    // ✅ CHANGED: NOT immutable (keeps interface & getter name the same)
    ISatuMultiStaking public staking;

    /// @notice Staking Factory reference (for submitter permission checks).
    address public stakingFactory;

    uint256 public eventCount;
    mapping(uint256 => EventConfig) public events;
    mapping(uint256 => mapping(address => bool)) public claimed;

    // Per-event accounting
    mapping(uint256 => uint256) public deposited;
    mapping(uint256 => uint256) public claimedTotal;

    // Anti-overlap (chain per pid)
    mapping(uint256 => uint256) private pidLastEventId;
    mapping(uint256 => uint256) private prevEventId;
    mapping(uint256 => bool) private hasPrevEvent;
    mapping(uint256 => uint256) private nextEventId;
    mapping(uint256 => bool) private hasNextEvent;

    // -----------------------------
    // Events
    // -----------------------------
    event EventCreated(
        uint256 indexed eventId,
        uint256 indexed pid,
        address rewardToken,
        uint8 rewardTokenDecimals,
        uint64 startTs,
        uint64 endTs,
        uint256[3] rewardAmounts,
        uint16 minStakeBps
    );

    event EventUpdated(
        uint256 indexed eventId,
        uint64 startTs,
        uint64 endTs,
        uint256[3] rewardAmounts,
        uint16 minStakeBps
    );

    event RewardDeposited(
        uint256 indexed eventId,
        address indexed from,
        uint256 amount
    );

    event SnapshotTaken(
        uint256 indexed eventId,
        address[3] winners,
        uint256[3] stakeAmounts,
        uint256 snapshotBlock
    );

    event EventFinalized(uint256 indexed eventId, uint64 claimStartTimestamp);

    event EventPaused(uint256 indexed eventId, bool paused);
    event EmergencyStop(uint256 indexed eventId, bool stopped);

    event Claimed(
        uint256 indexed eventId,
        address indexed winner,
        uint256 amount
    );

    event RewardWithdrawn(
        uint256 indexed eventId,
        address indexed to,
        uint256 amount
    );

    // -----------------------------
    // Errors
    // -----------------------------
    error EventNotFound();
    error InvalidTimestamp();
    error ZeroToken();
    error RewardZero();
    error MinStakeTooHigh();
    error AlreadyFinalized();
    error SnapshotAlreadyTaken();
    error EventNotEnded();
    error ClaimNotStarted();
    error AlreadyClaimed();
    error NotWinner();
    error StakeTooLow();
    error AmountZero();
    error ToZero();
    error WithdrawExceedsUnused();
    error EventPausedErr();
    error EventStopped();
    error EventNotStarted();
    error StakingZero();

    // -----------------------------
    // Constructor
    // -----------------------------
    constructor(address _staking, address initialOwner) Ownable(initialOwner) {
        if (_staking == address(0)) revert StakingZero();
        staking = ISatuMultiStaking(_staking);
    }

    // -----------------------------
    // View: last event by pid
    // -----------------------------
    function getLastEventIdByPid(uint256 pid) external view returns (uint256) {
        return pidLastEventId[pid];
    }

    // -----------------------------
    // Create / Update
    // -----------------------------
    /// @notice Admin creates event for any pid (no restriction).
    function createEvent(
        uint256 _pid,
        IERC20 _rewardToken,
        uint8 _rewardTokenDecimals,
        uint64 _startTs,
        uint64 _endTs,
        uint256[3] calldata _rewardAmounts,
        uint16 _minStakeBps
    ) external onlyOwner returns (uint256 eventId) {
        return _createEvent(_pid, _rewardToken, _rewardTokenDecimals, _startTs, _endTs, _rewardAmounts, _minStakeBps);
    }

    /// @notice Submitter creates event for their own community pool (permission checked via factory).
    function createEventBySubmitter(
        uint256 _pid,
        IERC20 _rewardToken,
        uint8 _rewardTokenDecimals,
        uint64 _startTs,
        uint64 _endTs,
        uint256[3] calldata _rewardAmounts,
        uint16 _minStakeBps
    ) external returns (uint256 eventId) {
        require(stakingFactory != address(0), "factory not set");
        require(
            IStakingFactorySubmitter(stakingFactory).isSubmitterOf(_pid, msg.sender),
            "not pool submitter"
        );
        return _createEvent(_pid, _rewardToken, _rewardTokenDecimals, _startTs, _endTs, _rewardAmounts, _minStakeBps);
    }

    function setStakingFactory(address _factory) external onlyOwner {
        stakingFactory = _factory;
    }

    function _createEvent(
        uint256 _pid,
        IERC20 _rewardToken,
        uint8 _rewardTokenDecimals,
        uint64 _startTs,
        uint64 _endTs,
        uint256[3] calldata _rewardAmounts,
        uint16 _minStakeBps
    ) internal returns (uint256 eventId) {
        if (address(_rewardToken) == address(0)) revert ZeroToken();
        if (!(_startTs < _endTs)) revert InvalidTimestamp();

        uint256 totalReward = _rewardAmounts[0] +
            _rewardAmounts[1] +
            _rewardAmounts[2];
        if (totalReward == 0) revert RewardZero();
        if (_minStakeBps > 10_000) revert MinStakeTooHigh();

        // Anti-overlap per pid: new start must be >= previous end
        uint256 lastId = pidLastEventId[_pid];
        if (
            address(events[lastId].rewardToken) != address(0) &&
            events[lastId].pid == _pid
        ) {
            require(
                _startTs >= events[lastId].endTimestamp,
                "pid event overlap"
            );
        }

        eventId = eventCount++;
        events[eventId] = EventConfig({
            pid: _pid,
            rewardToken: _rewardToken,
            rewardTokenDecimals: _rewardTokenDecimals,
            startTimestamp: _startTs,
            endTimestamp: _endTs,
            rewardAmounts: _rewardAmounts,
            minStakeBps: _minStakeBps,
            snapshotTaken: false,
            snapshotWinners: [address(0), address(0), address(0)],
            snapshotStakeAmounts: [uint256(0), uint256(0), uint256(0)],
            snapshotBlock: 0,
            claimStartTimestamp: 0,
            finalized: false,
            paused: false,
            emergencyStop: false
        });

        // Chain links for this pid
        uint256 prevId = pidLastEventId[_pid];
        if (
            address(events[prevId].rewardToken) != address(0) &&
            events[prevId].pid == _pid
        ) {
            prevEventId[eventId] = prevId;
            hasPrevEvent[eventId] = true;

            nextEventId[prevId] = eventId;
            hasNextEvent[prevId] = true;
        }
        pidLastEventId[_pid] = eventId;

        emit EventCreated(
            eventId,
            _pid,
            address(_rewardToken),
            _rewardTokenDecimals,
            _startTs,
            _endTs,
            _rewardAmounts,
            _minStakeBps
        );
    }

    function updateEvent(
        uint256 eventId,
        uint64 _startTs,
        uint64 _endTs,
        uint256[3] calldata _rewardAmounts,
        uint16 _minStakeBps
    ) external onlyOwner {
        EventConfig storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        if (ev.finalized) revert AlreadyFinalized();
        if (ev.snapshotTaken) revert SnapshotAlreadyTaken();

        if (!(_startTs < _endTs)) revert InvalidTimestamp();

        uint256 totalReward = _rewardAmounts[0] +
            _rewardAmounts[1] +
            _rewardAmounts[2];
        if (totalReward == 0) revert RewardZero();
        if (_minStakeBps > 10_000) revert MinStakeTooHigh();

        // Anti-overlap with previous event in chain
        if (hasPrevEvent[eventId]) {
            uint256 prevId = prevEventId[eventId];
            require(
                _startTs >= events[prevId].endTimestamp,
                "pid prev overlap"
            );
        }
        // Anti-overlap with next event in chain
        if (hasNextEvent[eventId]) {
            uint256 nextId = nextEventId[eventId];
            require(
                _endTs <= events[nextId].startTimestamp,
                "pid next overlap"
            );
        }

        ev.startTimestamp = _startTs;
        ev.endTimestamp = _endTs;
        ev.rewardAmounts = _rewardAmounts;
        ev.minStakeBps = _minStakeBps;

        emit EventUpdated(
            eventId,
            _startTs,
            _endTs,
            _rewardAmounts,
            _minStakeBps
        );
    }

    // -----------------------------
    // Admin safety controls
    // -----------------------------
    function setEventPaused(uint256 eventId, bool paused_) external onlyOwner {
        EventConfig storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        ev.paused = paused_;
        emit EventPaused(eventId, paused_);
    }

    function setEmergencyStop(
        uint256 eventId,
        bool stopped
    ) external onlyOwner {
        EventConfig storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        ev.emergencyStop = stopped;
        emit EmergencyStop(eventId, stopped);
    }

    // Optional: owner can force snapshot only after end
    function forceSnapshot(uint256 eventId) external onlyOwner {
        _ensureSnapshot(eventId);
    }

    /// @notice M-7 FIX: Public finalize — anyone can lock in the snapshot right after endTimestamp.
    ///         Prevents last-minute staker exploit (whale stakes after endTs but before first claim).
    ///         Anyone (user, bot, admin) can call this to lock winners immediately after event ends.
    function finalizeEvent(uint256 eventId) external {
        EventConfig storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        if (ev.emergencyStop) revert EventStopped();
        if (ev.paused) revert EventPausedErr();
        if (block.timestamp < ev.endTimestamp) revert EventNotEnded();

        if (!ev.finalized) {
            _ensureSnapshot(eventId);

            uint64 cs = uint64(block.timestamp);
            if (cs < ev.endTimestamp) cs = ev.endTimestamp;

            ev.claimStartTimestamp = cs;
            ev.finalized = true;

            emit EventFinalized(eventId, cs);
        }
    }

    // -----------------------------
    // Funding
    // -----------------------------
    function depositReward(uint256 eventId, uint256 amount) external {
        EventConfig storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        if (amount == 0) revert AmountZero();

        ev.rewardToken.safeTransferFrom(msg.sender, address(this), amount);
        deposited[eventId] += amount;

        emit RewardDeposited(eventId, msg.sender, amount);
    }

    /// @notice Owner can withdraw unused reward for THIS event only.
    /// @dev Unused = deposited[eventId] - claimedTotal[eventId]
    function withdrawUnusedReward(
        uint256 eventId,
        address to,
        uint256 amount
    ) external onlyOwner {
        if (to == address(0)) revert ToZero();

        EventConfig storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        if (amount == 0) revert AmountZero();

        // H-1 FIX: After snapshot taken, reserve top-3 rewards for winners.
        //          Admin can only withdraw excess above what winners are owed.
        uint256 unused = deposited[eventId] - claimedTotal[eventId];
        if (ev.snapshotTaken) {
            // Compute rewards still owed to non-claimed winners
            uint256 owedToWinners = 0;
            for (uint256 i = 0; i < 3; i++) {
                address winner = ev.snapshotWinners[i];
                if (winner != address(0) && !claimed[eventId][winner]) {
                    owedToWinners += ev.rewardAmounts[i];
                }
            }
            // Only excess above owedToWinners can be withdrawn
            uint256 withdrawable = unused > owedToWinners ? unused - owedToWinners : 0;
            if (amount > withdrawable) revert WithdrawExceedsUnused();
        } else {
            if (amount > unused) revert WithdrawExceedsUnused();
        }

        uint256 bal = ev.rewardToken.balanceOf(address(this));
        require(amount <= bal, "amount > balance");

        ev.rewardToken.safeTransfer(to, amount);
        deposited[eventId] -= amount; // keep unused consistent

        emit RewardWithdrawn(eventId, to, amount);
    }

    // -----------------------------
    // Auto snapshot + auto finalize
    // -----------------------------
    function _ensureSnapshot(uint256 eventId) internal {
        EventConfig storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();
        if (ev.snapshotTaken) return;

        if (block.timestamp < ev.endTimestamp) revert EventNotEnded();

        (address[3] memory top, uint256[3] memory amounts) = staking
            .getTopStakers(ev.pid);

        ev.snapshotWinners = top;
        ev.snapshotStakeAmounts = amounts;
        ev.snapshotBlock = block.number;
        ev.snapshotTaken = true;

        emit SnapshotTaken(eventId, top, amounts, ev.snapshotBlock);
    }

    function _autoFinalizeIfNeeded(uint256 eventId) internal {
        EventConfig storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();

        if (ev.emergencyStop) revert EventStopped();
        if (ev.paused) revert EventPausedErr();

        if (block.timestamp < ev.startTimestamp) revert EventNotStarted();

        if (!ev.finalized) {
            if (block.timestamp < ev.endTimestamp) revert EventNotEnded();

            _ensureSnapshot(eventId);

            uint64 cs = uint64(block.timestamp);
            if (cs < ev.endTimestamp) cs = ev.endTimestamp;

            ev.claimStartTimestamp = cs;
            ev.finalized = true;

            emit EventFinalized(eventId, cs);
        }
    }

    // -----------------------------
    // Claim (fixed rewards)
    // -----------------------------
    function claim(uint256 eventId) external nonReentrant {
        EventConfig storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();

        _autoFinalizeIfNeeded(eventId);

        if (block.timestamp < ev.claimStartTimestamp) revert ClaimNotStarted();
        if (claimed[eventId][msg.sender]) revert AlreadyClaimed();

        uint256 idx = 3;
        for (uint256 i = 0; i < 3; i++) {
            if (ev.snapshotWinners[i] == msg.sender) {
                idx = i;
                break;
            }
        }
        if (idx >= 3) revert NotWinner();

        uint256 reward = ev.rewardAmounts[idx];
        if (reward == 0) revert RewardZero();

        // Optional anti-cheat: must keep min % of snapshot stake
        if (ev.minStakeBps > 0) {
            uint256 snapStake = ev.snapshotStakeAmounts[idx];
            if (snapStake > 0) {
                uint256 requiredStake = (snapStake * ev.minStakeBps) / 10_000;
                uint256 currentStake = staking.getUserStake(ev.pid, msg.sender);
                if (currentStake < requiredStake) revert StakeTooLow();
            }
        }

        uint256 unused = deposited[eventId] - claimedTotal[eventId];
        require(unused >= reward, "event rewards insufficient");

        uint256 bal = ev.rewardToken.balanceOf(address(this));
        require(bal >= reward, "contract balance low");

        claimed[eventId][msg.sender] = true;
        claimedTotal[eventId] += reward;

        ev.rewardToken.safeTransfer(msg.sender, reward);
        emit Claimed(eventId, msg.sender, reward);
    }

    // -----------------------------
    // View helpers (UI)
    // -----------------------------
    function getEventRewardSummary(
        uint256 eventId
    )
        external
        view
        returns (
            uint256 totalNeeded,
            uint256 currentBalance,
            uint256 eventUnused
        )
    {
        EventConfig storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();

        totalNeeded =
            ev.rewardAmounts[0] +
            ev.rewardAmounts[1] +
            ev.rewardAmounts[2];
        currentBalance = ev.rewardToken.balanceOf(address(this));
        eventUnused = deposited[eventId] - claimedTotal[eventId];
    }

    function getEventStatus(
        uint256 eventId
    ) external view returns (string memory) {
        EventConfig storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();

        if (ev.emergencyStop) return "stopped";
        if (ev.paused) return "paused";

        if (block.timestamp < ev.startTimestamp) return "upcoming";
        if (block.timestamp <= ev.endTimestamp) return "ongoing";

        if (!ev.snapshotTaken) return "ended_auto_snapshot";
        if (!ev.finalized) return "ended_auto_finalize";

        if (block.timestamp < ev.claimStartTimestamp)
            return "waiting_claim_start";
        return "claim_open";
    }

    function getEventDetail(
        uint256 eventId
    )
        external
        view
        returns (
            uint256 pid,
            address rewardToken,
            uint8 rewardTokenDecimals,
            uint64 startTs,
            uint64 endTs,
            uint256[3] memory rewardAmounts,
            uint16 minStakeBps,
            bool snapshotTaken,
            address[3] memory snapshotWinners,
            uint256[3] memory snapshotStakeAmounts,
            uint256 snapshotBlock,
            uint64 claimStartTimestamp,
            bool finalized,
            bool paused,
            bool emergencyStop
        )
    {
        EventConfig storage ev = events[eventId];
        if (address(ev.rewardToken) == address(0)) revert EventNotFound();

        pid = ev.pid;
        rewardToken = address(ev.rewardToken);
        rewardTokenDecimals = ev.rewardTokenDecimals;
        startTs = ev.startTimestamp;
        endTs = ev.endTimestamp;
        rewardAmounts = ev.rewardAmounts;
        minStakeBps = ev.minStakeBps;
        snapshotTaken = ev.snapshotTaken;
        snapshotWinners = ev.snapshotWinners;
        snapshotStakeAmounts = ev.snapshotStakeAmounts;
        snapshotBlock = ev.snapshotBlock;
        claimStartTimestamp = ev.claimStartTimestamp;
        finalized = ev.finalized;
        paused = ev.paused;
        emergencyStop = ev.emergencyStop;
    }

    function hasClaimed(
        uint256 eventId,
        address user
    ) external view returns (bool) {
        return claimed[eventId][user];
    }
}
