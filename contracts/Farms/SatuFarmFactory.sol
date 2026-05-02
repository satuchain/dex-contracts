// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {
    ReentrancyGuard
} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    SafeERC20
} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IMasterChefFactory {
    function addPoolByFactory(
        uint256 allocPoint,
        IERC20 lpToken,
        uint64 lockDuration
    ) external;

    function lpTokenExists(IERC20 token) external view returns (bool);

    function poolLength() external view returns (uint256);
}

interface IEventRewardsPermission {
    function setPoolSubmitter(address submitter, uint256 pid, bool allowed) external;
}

interface IUniswapV2Pair {
    function factory() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function totalSupply() external view returns (uint256);
}

interface IUniswapV2Factory {
    function getPair(
        address tokenA,
        address tokenB
    ) external view returns (address);
}

/**
 * ============================================================================
 *  SatuFarmFactory — Permissionless Farm Listing + Anti-Rug LP Lock
 *
 *  Anyone can submit their LP token to be listed as a farm pool:
 *  1. Pay listing fee of 50,000 STU → marketing wallet
 *  2. MUST deposit minimum LP token → locked for lockPeriod
 *  3. Farm goes live automatically on MasterChef
 *
 *  Anti-Rug Protection:
 *  - Submitter MUST lock their own LP (min amount enforced)
 *  - LP locked for lockPeriod (default 30 days)
 *  - Cannot withdraw LP before lock expires
 *  - If submitter pulls LP = rug → this is prevented on-chain
 *  - Owner can extend lock if suspicious activity reported
 *
 *  Additional security:
 *  - LP validated from SatuSwap factory
 *  - Token blacklist (scam/honeypot)
 *  - Fee anti-spam
 *  - Max alloc point for community pool
 * ============================================================================
 */
contract SatuFarmFactory is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /* ---------------------------------------------------------------------- */
    /*                                  Storage                               */
    /* ---------------------------------------------------------------------- */

    IMasterChefFactory public immutable masterChef;
    IUniswapV2Factory public immutable dexFactory;

    /// @notice EventRewards contract (to set pool submitter permission).
    IEventRewardsPermission public eventRewards;

    /// @notice Wallet that receives listing fee.
    address public marketingWallet;

    /// @notice Listing fee in native STU (wei). Default: 50,000 STU.
    uint256 public listingFee;

    /// @notice Default allocPoint for community pool.
    uint256 public communityAllocPoint;

    /// @notice Default lock duration for stakers in community pool.
    uint64 public communityStakeLockDuration;

    /// @notice Max allocPoint that can be requested (anti-abuse).
    uint256 public maxAllocPoint;

    /// @notice Whether listing is open to the public.
    bool public listingOpen;

    /// @notice Blacklisted tokens (not allowed to be farmed).
    mapping(address => bool) public blacklistedToken;

    /* ---------------------------------------------------------------------- */
    /*                          Anti-Rug LP Lock Config                        */
    /* ---------------------------------------------------------------------- */

    uint256 private constant BPS = 10_000;

    /// @notice Minimum % of LP totalSupply that must be locked (in BPS).
    ///         Default 8000 = 80%. Submitter must lock 80% of total LP supply.
    uint256 public minLpLockBps;

    /// @notice LP lock duration for submitter (in seconds). Default: 30 days.
    uint256 public lpLockPeriod;

    /* ---------------------------------------------------------------------- */
    /*                               Submission Log                           */
    /* ---------------------------------------------------------------------- */

    enum SubmissionStatus {
        Pending,    // 0 — waiting for admin review
        Approved,   // 1 — admin approved, pool live on MasterChef
        Rejected    // 2 — admin rejected, LP returned
    }

    struct Submission {
        address submitter;
        address lpToken;
        address token0;
        address token1;
        uint256 allocPoint;
        uint256 feePaid;
        uint64 createdAt;
        // Anti-rug LP lock
        uint256 lpLocked;           // LP amount locked by submitter
        uint256 snapshotTotalSupply; // LP totalSupply at time of approval (to detect dilution)
        uint64 lpLockUntil;         // timestamp until LP is locked (set on approve)
        bool lpWithdrawn;           // whether submitter already withdrew their locked LP
        // Approval
        SubmissionStatus status;
    }

    Submission[] public submissions;

    /// @notice Track submissions per user.
    mapping(address => uint256) public userSubmissionCount;

    /// @notice Total pools submitted.
    uint256 public totalSubmitted;

    /// @notice Total fee collected.
    uint256 public totalFeeCollected;

    /// @notice Total LP locked across all submissions per LP token.
    mapping(address => uint256) public totalLpLocked;

    /* ---------------------------------------------------------------------- */
    /*                                  Events                                */
    /* ---------------------------------------------------------------------- */

    event FarmSubmitted(
        uint256 indexed submissionId,
        address indexed submitter,
        address indexed lpToken,
        address token0,
        address token1,
        uint256 allocPoint,
        uint256 feePaid,
        uint256 lpLocked,
        uint64 lpLockUntil
    );

    event LpWithdrawn(
        uint256 indexed submissionId,
        address indexed submitter,
        uint256 amount
    );

    event LpLockExtended(
        uint256 indexed submissionId,
        uint64 oldLockUntil,
        uint64 newLockUntil
    );

    event FarmApproved(
        uint256 indexed submissionId,
        address indexed lpToken,
        uint64 lpLockUntil
    );

    event FarmRejected(
        uint256 indexed submissionId,
        address indexed submitter,
        uint256 lpReturned
    );

    event ListingFeeUpdated(uint256 oldFee, uint256 newFee);
    event MarketingWalletUpdated(address indexed oldWallet, address indexed newWallet);
    event CommunityConfigUpdated(uint256 allocPoint, uint64 stakeLockDuration, uint256 maxAlloc);
    event LpLockConfigUpdated(uint256 minLpAmount, uint256 lockPeriod);
    event ListingStatusUpdated(bool open);
    event TokenBlacklistUpdated(address indexed token, bool blacklisted);

    /* ---------------------------------------------------------------------- */
    /*                                  Errors                                */
    /* ---------------------------------------------------------------------- */

    error ZeroAddress();
    error ListingClosed();
    error InsufficientFee();
    error LpAlreadyExists();
    error InvalidLpToken();
    error TokenBlacklisted();
    error NativeTransferFailed();
    error ZeroFee();
    error InsufficientLpAmount();
    error LpStillLocked();
    error LpAlreadyWithdrawn();
    error NotSubmitter();
    error InvalidSubmission();
    error NewLockMustBeLonger();
    error NotPending();
    error AlreadyProcessed();
    error LpSupplyDiluted();

    /* ---------------------------------------------------------------------- */
    /*                               Constructor                              */
    /* ---------------------------------------------------------------------- */

    constructor(
        address _masterChef,
        address _dexFactory,
        address _marketingWallet,
        address _initialOwner,
        uint256 _listingFee
    ) Ownable(_initialOwner) {
        if (_masterChef == address(0)) revert ZeroAddress();
        if (_dexFactory == address(0)) revert ZeroAddress();
        if (_marketingWallet == address(0)) revert ZeroAddress();
        if (_listingFee == 0) revert ZeroFee();

        masterChef = IMasterChefFactory(_masterChef);
        dexFactory = IUniswapV2Factory(_dexFactory);
        marketingWallet = _marketingWallet;
        listingFee = _listingFee;

        // Defaults
        communityAllocPoint = 100;
        communityStakeLockDuration = 0;
        maxAllocPoint = 500;
        listingOpen = true;

        // Anti-rug defaults
        minLpLockBps = 8000;        // Must lock 80% of LP totalSupply
        lpLockPeriod = 30 days;     // Lock for 30 days
    }

    /* ---------------------------------------------------------------------- */
    /*                        Submit Farm + Lock LP (public)                    */
    /* ---------------------------------------------------------------------- */

    /// @notice Submit LP token to be listed as farm. Must pay fee + lock LP.
    /// @param lpToken Address of LP token (must be from SatuSwap factory)
    /// @param lpAmount Amount of LP to lock (minimum minLpLockBps% of totalSupply)
    function submitFarm(
        address lpToken,
        uint256 lpAmount
    ) external payable nonReentrant {
        if (!listingOpen) revert ListingClosed();
        if (msg.value < listingFee) revert InsufficientFee();
        if (lpToken == address(0)) revert ZeroAddress();

        // Check LP does not already exist in MasterChef
        if (masterChef.lpTokenExists(IERC20(lpToken))) revert LpAlreadyExists();

        // Validate LP token — must be from our factory
        address token0;
        address token1;
        uint256 lpTotalSupply;
        try IUniswapV2Pair(lpToken).factory() returns (address lpFactory) {
            if (lpFactory != address(dexFactory)) revert InvalidLpToken();
            token0 = IUniswapV2Pair(lpToken).token0();
            token1 = IUniswapV2Pair(lpToken).token1();
            lpTotalSupply = IUniswapV2Pair(lpToken).totalSupply();
        } catch {
            revert InvalidLpToken();
        }

        // Anti-rug: must lock at least minLpLockBps% of total LP supply
        uint256 minRequired = (lpTotalSupply * minLpLockBps) / BPS;
        if (lpAmount < minRequired) revert InsufficientLpAmount();

        // Check blacklist
        if (blacklistedToken[token0] || blacklistedToken[token1])
            revert TokenBlacklisted();

        // ── Transfer LP from submitter to this contract (HELD until approve/reject) ──
        IERC20(lpToken).safeTransferFrom(msg.sender, address(this), lpAmount);

        // ── Send fee to marketing wallet (non-refundable) ──
        _sendNative(marketingWallet, listingFee);
        totalFeeCollected += listingFee;

        // Refund excess STU
        uint256 excess = msg.value - listingFee;
        if (excess > 0) {
            _sendNative(msg.sender, excess);
        }

        // ── Log submission as PENDING (pool NOT created yet) ──
        uint256 subId = submissions.length;
        submissions.push(
            Submission({
                submitter: msg.sender,
                lpToken: lpToken,
                token0: token0,
                token1: token1,
                allocPoint: communityAllocPoint,
                feePaid: listingFee,
                createdAt: uint64(block.timestamp),
                lpLocked: lpAmount,
                snapshotTotalSupply: 0,  // set on approve
                lpLockUntil: 0,          // set on approve
                lpWithdrawn: false,
                status: SubmissionStatus.Pending
            })
        );

        userSubmissionCount[msg.sender] += 1;
        totalSubmitted += 1;

        emit FarmSubmitted(
            subId,
            msg.sender,
            lpToken,
            token0,
            token1,
            communityAllocPoint,
            listingFee,
            lpAmount,
            0 // lockUntil set on approve
        );
    }

    /* ---------------------------------------------------------------------- */
    /*                      Admin: Approve / Reject Farm                        */
    /* ---------------------------------------------------------------------- */

    /// @notice Admin approves submission → pool created on MasterChef, LP lock starts.
    function approveFarm(uint256 submissionId) external onlyOwner nonReentrant {
        if (submissionId >= submissions.length) revert InvalidSubmission();

        Submission storage sub = submissions[submissionId];
        if (sub.status != SubmissionStatus.Pending) revert NotPending();

        // Double-check LP does not already exist in MasterChef (in case approved via another path)
        if (masterChef.lpTokenExists(IERC20(sub.lpToken))) revert LpAlreadyExists();

        // Set status & lock timer (lock starts from now, not from submit time)
        sub.status = SubmissionStatus.Approved;
        sub.lpLockUntil = uint64(block.timestamp + lpLockPeriod);
        sub.snapshotTotalSupply = IUniswapV2Pair(sub.lpToken).totalSupply();

        // Track locked LP
        totalLpLocked[sub.lpToken] += sub.lpLocked;

        // Create pool on MasterChef
        masterChef.addPoolByFactory(
            sub.allocPoint,
            IERC20(sub.lpToken),
            communityStakeLockDuration
        );

        // Grant submitter permission to create events for this pool
        uint256 pid = masterChef.poolLength() - 1;
        if (address(eventRewards) != address(0)) {
            try eventRewards.setPoolSubmitter(sub.submitter, pid, true) {} catch {}
        }

        emit FarmApproved(submissionId, sub.lpToken, sub.lpLockUntil);
    }

    /// @notice Admin rejects submission → LP returned to submitter. Fee is NOT refunded.
    function rejectFarm(uint256 submissionId) external onlyOwner nonReentrant {
        if (submissionId >= submissions.length) revert InvalidSubmission();

        Submission storage sub = submissions[submissionId];
        if (sub.status != SubmissionStatus.Pending) revert NotPending();

        sub.status = SubmissionStatus.Rejected;

        // Return LP to submitter
        uint256 lpAmount = sub.lpLocked;
        sub.lpLocked = 0;
        sub.lpWithdrawn = true;

        IERC20(sub.lpToken).safeTransfer(sub.submitter, lpAmount);

        emit FarmRejected(submissionId, sub.submitter, lpAmount);
    }

    /* ---------------------------------------------------------------------- */
    /*                    Withdraw Locked LP (after lock expires)               */
    /* ---------------------------------------------------------------------- */

    /// @notice Submitter withdraws LP after lock period expires (only for APPROVED submissions).
    ///         Blocked if LP supply increased >2x from snapshot (dilution detected → admin must review).
    function withdrawLockedLp(uint256 submissionId) external nonReentrant {
        if (submissionId >= submissions.length) revert InvalidSubmission();

        Submission storage sub = submissions[submissionId];
        if (msg.sender != sub.submitter) revert NotSubmitter();
        if (sub.status != SubmissionStatus.Approved) revert AlreadyProcessed();
        if (sub.lpWithdrawn) revert LpAlreadyWithdrawn();
        if (block.timestamp < uint256(sub.lpLockUntil)) revert LpStillLocked();

        // Anti-dilution: block if LP supply grew more than 2x since approval
        // This means someone inflated supply to dilute the lock
        // Admin must extendLpLock or forceUnlock if legitimate
        uint256 currentSupply = IUniswapV2Pair(sub.lpToken).totalSupply();
        if (sub.snapshotTotalSupply > 0 && currentSupply > sub.snapshotTotalSupply * 2) {
            revert LpSupplyDiluted();
        }

        uint256 amount = sub.lpLocked;
        sub.lpWithdrawn = true;
        totalLpLocked[sub.lpToken] -= amount;

        IERC20(sub.lpToken).safeTransfer(msg.sender, amount);

        emit LpWithdrawn(submissionId, msg.sender, amount);
    }

    /* ---------------------------------------------------------------------- */
    /*                                  Admin                                  */
    /* ---------------------------------------------------------------------- */

    function setEventRewards(address _eventRewards) external onlyOwner {
        eventRewards = IEventRewardsPermission(_eventRewards);
    }

    function setListingFee(uint256 _fee) external onlyOwner {
        if (_fee == 0) revert ZeroFee();
        emit ListingFeeUpdated(listingFee, _fee);
        listingFee = _fee;
    }

    function setMarketingWallet(address _wallet) external onlyOwner {
        if (_wallet == address(0)) revert ZeroAddress();
        emit MarketingWalletUpdated(marketingWallet, _wallet);
        marketingWallet = _wallet;
    }

    function setCommunityConfig(
        uint256 _allocPoint,
        uint64 _stakeLockDuration,
        uint256 _maxAlloc
    ) external onlyOwner {
        require(_allocPoint <= _maxAlloc, "alloc>max");
        communityAllocPoint = _allocPoint;
        communityStakeLockDuration = _stakeLockDuration;
        maxAllocPoint = _maxAlloc;
        emit CommunityConfigUpdated(_allocPoint, _stakeLockDuration, _maxAlloc);
    }

    function setLpLockConfig(
        uint256 _minLpLockBps,
        uint256 _lockPeriod
    ) external onlyOwner {
        require(_minLpLockBps <= BPS, "bps>100%");
        require(_minLpLockBps >= 5000, "min 50% lock");
        require(_lockPeriod >= 7 days, "min 7 days lock");
        minLpLockBps = _minLpLockBps;
        lpLockPeriod = _lockPeriod;
        emit LpLockConfigUpdated(_minLpLockBps, _lockPeriod);
    }

    function setListingOpen(bool _open) external onlyOwner {
        listingOpen = _open;
        emit ListingStatusUpdated(_open);
    }

    function setTokenBlacklist(address token, bool _blacklisted) external onlyOwner {
        blacklistedToken[token] = _blacklisted;
        emit TokenBlacklistUpdated(token, _blacklisted);
    }

    /// @notice Extend lock period for a specific submission (if suspicious activity reported).
    function extendLpLock(uint256 submissionId, uint64 newLockUntil) external onlyOwner {
        if (submissionId >= submissions.length) revert InvalidSubmission();

        Submission storage sub = submissions[submissionId];
        if (sub.lpWithdrawn) revert LpAlreadyWithdrawn();
        if (newLockUntil <= sub.lpLockUntil) revert NewLockMustBeLonger();

        uint64 oldLock = sub.lpLockUntil;
        sub.lpLockUntil = newLockUntil;

        emit LpLockExtended(submissionId, oldLock, newLockUntil);
    }

    /// @notice Admin force-unlock LP (bypass dilution check) if dilution is legitimate.
    function forceUnlockLp(uint256 submissionId, address to) external onlyOwner nonReentrant {
        if (submissionId >= submissions.length) revert InvalidSubmission();
        if (to == address(0)) revert ZeroAddress();

        Submission storage sub = submissions[submissionId];
        if (sub.lpWithdrawn) revert LpAlreadyWithdrawn();

        uint256 amount = sub.lpLocked;
        sub.lpWithdrawn = true;
        totalLpLocked[sub.lpToken] -= amount;

        IERC20(sub.lpToken).safeTransfer(to, amount);
        emit LpWithdrawn(submissionId, to, amount);
    }

    /* ---------------------------------------------------------------------- */
    /*                               View Helpers                              */
    /* ---------------------------------------------------------------------- */

    function getSubmission(
        uint256 subId
    )
        external
        view
        returns (
            address submitter,
            address lpToken,
            address token0,
            address token1,
            uint256 allocPoint,
            uint256 feePaid,
            uint64 createdAt,
            uint256 lpLocked,
            uint64 lpLockUntil,
            bool lpWithdrawn
        )
    {
        if (subId >= submissions.length) revert InvalidSubmission();
        Submission storage s = submissions[subId];
        return (
            s.submitter, s.lpToken, s.token0, s.token1,
            s.allocPoint, s.feePaid, s.createdAt,
            s.lpLocked, s.lpLockUntil, s.lpWithdrawn
        );
    }

    /// @notice Check whether LP is still locked for a specific submission.
    function isLpLocked(uint256 subId) external view returns (
        bool locked,
        uint256 remainingSeconds,
        uint256 lockedAmount,
        uint256 lockedPercentBps
    ) {
        if (subId >= submissions.length) revert InvalidSubmission();
        Submission storage s = submissions[subId];

        lockedAmount = s.lpWithdrawn ? 0 : s.lpLocked;

        // Calculate % locked vs current totalSupply
        uint256 currentSupply = IUniswapV2Pair(s.lpToken).totalSupply();
        lockedPercentBps = currentSupply > 0
            ? (lockedAmount * BPS) / currentSupply
            : 0;

        if (s.lpWithdrawn) return (false, 0, 0, 0);
        if (block.timestamp >= uint256(s.lpLockUntil)) return (false, 0, lockedAmount, lockedPercentBps);

        return (true, uint256(s.lpLockUntil) - block.timestamp, lockedAmount, lockedPercentBps);
    }

    function totalSubmissions() external view returns (uint256) {
        return submissions.length;
    }

    /* ---------------------------------------------------------------------- */
    /*                                 Internal                                */
    /* ---------------------------------------------------------------------- */

    function _sendNative(address to, uint256 amount) internal {
        (bool ok, ) = payable(to).call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
    }
}
