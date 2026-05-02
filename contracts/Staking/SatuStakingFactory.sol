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

interface IMultiStaking {
    function createPoolByFactory(
        IERC20 stakeToken,
        IERC20 rewardToken,
        uint256 startBlock,
        uint256 endBlock,
        uint256 rewardPerBlock,
        uint256 lockDuration,
        uint16 boostMultiplierBP
    ) external returns (uint256 pid);

    function poolLength() external view returns (uint256);
}

interface IRewardVault {
    function fundFrom(address token, uint256 amount) external;
    function markReserved(address token, uint256 amount) external;
    function unmarkReserved(address token, uint256 amount) external;
    function refundReward(address token, address to, uint256 amount) external;
}

interface IUniswapV2Pair {
    function factory() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function totalSupply() external view returns (uint256);
}

interface IUniswapV2Factory {
    function getPair(address tokenA, address tokenB) external view returns (address);
}

interface IERC20Meta {
    function decimals() external view returns (uint8);
    function totalSupply() external view returns (uint256);
}

/**
 * ============================================================================
 *  SatuStakingFactory — Permissionless Staking Pool Creation + Anti-Rug
 *
 *  Flow:
 *  1. Creator submits: stakeToken, rewardToken, duration, emission, mode(lock/flex)
 *  2. Creator pays listing fee (50,000 STU) → marketing wallet
 *  3. Creator deposits TOTAL reward needed (reward * duration * boost)
 *  4. Creator locks LP (80% of stakeToken primary DEX pair) — 30 days min
 *  5. Status: PENDING
 *  6. Admin reviews: approve → pool LIVE on MultiStaking
 *                   reject → LP + reward returned
 *
 *  Anti-Rug Protection:
 *  - LP locked in Factory (anti-rug DEX liquidity)
 *  - Reward locked in Vault until pool ends + grace period
 *  - Token probe: reject FoT/rebase tokens
 *  - Primary pair validation (TOKEN_X/WSTU or TOKEN_X/USDT)
 *  - Boost capped at 1.5x for community pools
 *  - Admin can extendLpLock or forceUnlockLp
 *  - Token blacklist
 *
 *  Constraints:
 *  - Lock mode: lockDuration = poolDuration
 *  - Flex mode: lockDuration = 0
 *  - Min duration: 7 days
 *  - Max duration: 365 days
 *  - Min LP lock: 80% of primary pair totalSupply
 *  - LP lock period: max(30 days, poolDuration + 7 days grace)
 * ============================================================================
 */
contract SatuStakingFactory is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 private constant BPS = 10_000;
    uint256 public constant MIN_POOL_DURATION_BLOCKS = 7 * 24 * 1200;   // 7 days @ 3s = 201,600
    uint256 public constant MAX_POOL_DURATION_BLOCKS = 365 * 24 * 1200; // 365 days
    uint256 public constant GRACE_PERIOD_BLOCKS = 7 * 24 * 1200;        // 7 days grace
    uint256 public constant MIN_LP_LOCK_DAYS = 30;

    IMultiStaking public immutable multiStaking;
    IRewardVault public immutable rewardVault;
    IUniswapV2Factory public immutable dexFactory;
    address public immutable wrappedNative; // WSTU

    address public marketingWallet;
    uint256 public listingFee; // default 50,000 STU
    uint256 public minLpLockBps; // 8000 = 80%
    uint16 public maxCommunityBoostBP; // 15000 = 1.5x
    uint256 public maxDilutionRatioBps; // 20000 = 2x (configurable)
    bool public listingOpen;

    mapping(address => bool) public blacklistedToken;
    mapping(address => uint256) public lastSubmissionBlock; // rate limit per submitter

    enum SubmissionStatus {
        Pending,   // 0 — waiting admin review
        Approved,  // 1 — live on MultiStaking
        Rejected   // 2 — LP + reward returned
    }

    enum PoolMode {
        Flexible, // 0 — lockDuration = 0
        Locked    // 1 — lockDuration = poolDuration
    }

    enum LpProtectionType {
        Lock,  // 0 — temporary lock (creator can withdraw after expiry)
        Burn   // 1 — permanent burn to dead address (forever)
    }

    /// @notice Dead address for LP burns (explorer-recognized).
    address public constant DEAD_ADDRESS = 0x000000000000000000000000000000000000dEaD;

    struct Submission {
        address creator;
        // Pool config
        address stakeToken;
        address rewardToken;
        uint256 startBlock;
        uint256 endBlock;
        uint64 startTimestamp;  // NEW: display countdown
        uint64 endTimestamp;    // NEW: display end
        uint256 rewardPerBlock;
        uint16 boostMultiplierBP;
        PoolMode mode;
        // Funding
        uint256 rewardDeposited;
        // LP protection
        address lpToken;
        uint256 lpLocked;             // amount locked OR burned
        LpProtectionType lpType;      // Lock or Burn
        uint256 snapshotTotalSupply;
        uint64 lpLockUntil;           // 0 if burned (not applicable)
        bool lpWithdrawn;             // always true if burned
        // Fee
        uint256 feePaid;
        uint64 createdAt;
        // Status
        SubmissionStatus status;
        uint256 pid; // set when approved
    }

    Submission[] public submissions;
    mapping(address => uint256) public userSubmissionCount;
    uint256 public totalFeeCollected;

    /// @notice Map pid → submissionId for permission checks.
    mapping(uint256 => uint256) public pidToSubmissionId;
    mapping(uint256 => bool) public pidHasSubmission;

    /// @notice Authorized event rewards contract (lets submitters create events for their pool).
    address public eventRewardsContract;

    /* ---------------------------------------------------------------------- */
    /*                                  Events                                 */
    /* ---------------------------------------------------------------------- */

    event PoolSubmitted(
        uint256 indexed submissionId,
        address indexed creator,
        address indexed stakeToken,
        address rewardToken,
        uint256 startBlock,
        uint256 endBlock,
        uint256 rewardPerBlock,
        PoolMode mode,
        LpProtectionType lpType
    );

    event PoolApproved(uint256 indexed submissionId, uint256 indexed pid);
    event PoolRejected(uint256 indexed submissionId);
    event RewardRefundPending(
        uint256 indexed submissionId,
        address indexed creator,
        address indexed rewardToken,
        uint256 amount
    );
    event LpWithdrawn(uint256 indexed submissionId, address indexed to, uint256 amount);
    event LpLockExtended(uint256 indexed submissionId, uint64 newLockUntil);
    event UnusedRewardWithdrawn(uint256 indexed submissionId, address indexed creator, uint256 amount);
    event ListingFeeUpdated(uint256 newFee);
    event MarketingWalletUpdated(address indexed newWallet);
    event TokenBlacklistUpdated(address indexed token, bool blacklisted);

    /* ---------------------------------------------------------------------- */
    /*                                  Errors                                 */
    /* ---------------------------------------------------------------------- */

    error ZeroAddress();
    error ListingClosed();
    error InsufficientFee();
    error InvalidTokens();
    error InvalidDuration();
    error InvalidEmission();
    error InvalidBoost();
    error TokenBlacklisted();
    error InvalidLpToken();
    error InsufficientLpLock();
    error InsufficientRewardDeposit();
    error NotPending();
    error NotSubmitter();
    error LpStillLocked();
    error LpAlreadyWithdrawn();
    error LpSupplyDiluted();
    error NotApproved();
    error NativeTransferFailed();
    error InvalidSubmission();
    error RateLimited();
    error FoTTokenNotAllowed();
    error CannotWithdrawBurned();
    error TokenNotContract();
    error InvalidTokenDecimals();
    error InvalidTokenSupply();

    /* ---------------------------------------------------------------------- */
    /*                               Constructor                              */
    /* ---------------------------------------------------------------------- */

    constructor(
        address _multiStaking,
        address _rewardVault,
        address _dexFactory,
        address _wrappedNative,
        address _marketingWallet,
        address initialOwner,
        uint256 _listingFee
    ) Ownable(initialOwner) {
        if (_multiStaking == address(0)) revert ZeroAddress();
        if (_rewardVault == address(0)) revert ZeroAddress();
        if (_dexFactory == address(0)) revert ZeroAddress();
        if (_wrappedNative == address(0)) revert ZeroAddress();
        if (_marketingWallet == address(0)) revert ZeroAddress();

        multiStaking = IMultiStaking(_multiStaking);
        rewardVault = IRewardVault(_rewardVault);
        dexFactory = IUniswapV2Factory(_dexFactory);
        wrappedNative = _wrappedNative;
        marketingWallet = _marketingWallet;
        listingFee = _listingFee;

        minLpLockBps = 8000;
        maxCommunityBoostBP = 15000; // 1.5x max for community
        maxDilutionRatioBps = 20000; // 2x supply max before withdrawal blocked
        listingOpen = true;
    }

    /* ---------------------------------------------------------------------- */
    /*                              SUBMIT POOL                                */
    /* ---------------------------------------------------------------------- */

    struct SubmitParams {
        address stakeToken;
        address rewardToken;
        uint256 startBlock;
        uint256 endBlock;
        uint64 startTimestamp;  // NEW: display countdown timestamp (0 = use startBlock derived)
        uint64 endTimestamp;    // NEW: display end countdown
        uint256 rewardPerBlock;
        uint16 boostMultiplierBP;
        PoolMode mode;
        address lpToken;       // primary pair LP (stakeToken/WSTU)
        uint256 lpAmount;      // amount of LP to lock/burn (min 80% of totalSupply)
        LpProtectionType lpType; // Lock (temporary) or Burn (permanent)
        uint256 rewardAmount;  // total reward to deposit (must cover emission * duration * boost)
    }

    /// @notice Submit a new staking pool proposal.
    ///         Creator must: pay listingFee (native), deposit LP tokens, deposit reward tokens.
    function submitPool(SubmitParams calldata p)
        external
        payable
        nonReentrant
        returns (uint256 submissionId)
    {
        if (!listingOpen) revert ListingClosed();
        if (msg.value < listingFee) revert InsufficientFee();

        // Rate limit: 1 submission per block per address
        if (lastSubmissionBlock[msg.sender] == block.number) revert RateLimited();
        lastSubmissionBlock[msg.sender] = block.number;

        // ── Token validation ──
        if (p.stakeToken == address(0) || p.rewardToken == address(0)) revert InvalidTokens();
        if (p.stakeToken == p.lpToken) revert InvalidTokens(); // LP cannot be stake
        if (blacklistedToken[p.stakeToken] || blacklistedToken[p.rewardToken])
            revert TokenBlacklisted();

        // ── Token safety probe (reject weird tokens) ──
        _probeToken(p.stakeToken);
        _probeToken(p.rewardToken);

        // ── Duration validation ──
        if (p.startBlock <= block.number + 100) revert InvalidDuration(); // min 100 blocks buffer
        if (p.endBlock <= p.startBlock) revert InvalidDuration();
        uint256 duration = p.endBlock - p.startBlock;
        if (duration < MIN_POOL_DURATION_BLOCKS) revert InvalidDuration();
        if (duration > MAX_POOL_DURATION_BLOCKS) revert InvalidDuration();

        // ── Timestamp validation (optional — for countdown UX) ──
        if (p.startTimestamp > 0) {
            // Must be at least 5 minutes in future
            require(p.startTimestamp >= block.timestamp + 300, "startTs too close");
            if (p.endTimestamp > 0) {
                require(p.endTimestamp > p.startTimestamp, "endTs <= startTs");
            }
        }

        // ── Emission validation ──
        if (p.rewardPerBlock == 0) revert InvalidEmission();

        // ── Boost validation (cap 1.5x for community) ──
        if (p.boostMultiplierBP < 10000 || p.boostMultiplierBP > maxCommunityBoostBP)
            revert InvalidBoost();

        // ── LP validation: must be stakeToken paired with WSTU (primary) ──
        _validateLpToken(p.lpToken, p.stakeToken);

        // ── LP lock amount: >= minLpLockBps% of totalSupply ──
        uint256 lpTotalSupply = IUniswapV2Pair(p.lpToken).totalSupply();
        uint256 minLpRequired = (lpTotalSupply * minLpLockBps) / BPS;
        if (p.lpAmount < minLpRequired) revert InsufficientLpLock();

        // ── Reward deposit must cover full emission ──
        uint256 totalRewardNeeded = (duration * p.rewardPerBlock * p.boostMultiplierBP) / BPS;
        if (p.rewardAmount < totalRewardNeeded) revert InsufficientRewardDeposit();

        // ── Transfer fee to marketing ──
        _sendNative(marketingWallet, listingFee);
        totalFeeCollected += listingFee;

        // Refund excess native
        if (msg.value > listingFee) {
            _sendNative(msg.sender, msg.value - listingFee);
        }

        // ── Transfer LP: either LOCK (to factory) or BURN (to dead address) ──
        address lpDestination = p.lpType == LpProtectionType.Burn
            ? DEAD_ADDRESS
            : address(this);
        _safePullTo(p.lpToken, msg.sender, lpDestination, p.lpAmount);

        // ── Transfer reward to vault (with FoT check) ──
        _safePullWithCheck(p.rewardToken, msg.sender, address(this), p.rewardAmount);
        // Forward to vault AND immediately mark reserved (C-2 fix: protect from admin rescue)
        IERC20(p.rewardToken).safeTransfer(address(rewardVault), p.rewardAmount);
        rewardVault.markReserved(p.rewardToken, p.rewardAmount);

        // ── Save submission ──
        submissionId = submissions.length;
        uint256 lockDur = p.mode == PoolMode.Locked ? duration : 0;
        bool alreadyWithdrawn = (p.lpType == LpProtectionType.Burn); // burn = unrecoverable

        submissions.push(
            Submission({
                creator: msg.sender,
                stakeToken: p.stakeToken,
                rewardToken: p.rewardToken,
                startBlock: p.startBlock,
                endBlock: p.endBlock,
                startTimestamp: p.startTimestamp,
                endTimestamp: p.endTimestamp,
                rewardPerBlock: p.rewardPerBlock,
                boostMultiplierBP: p.boostMultiplierBP,
                mode: p.mode,
                rewardDeposited: p.rewardAmount,
                lpToken: p.lpToken,
                lpLocked: p.lpAmount,
                lpType: p.lpType,
                snapshotTotalSupply: 0,
                lpLockUntil: 0,
                lpWithdrawn: alreadyWithdrawn,
                feePaid: listingFee,
                createdAt: uint64(block.timestamp),
                status: SubmissionStatus.Pending,
                pid: 0
            })
        );

        userSubmissionCount[msg.sender] += 1;

        // Silence unused warning
        lockDur;

        emit PoolSubmitted(
            submissionId,
            msg.sender,
            p.stakeToken,
            p.rewardToken,
            p.startBlock,
            p.endBlock,
            p.rewardPerBlock,
            p.mode,
            p.lpType
        );
    }

    /* ---------------------------------------------------------------------- */
    /*                         ADMIN: APPROVE / REJECT                         */
    /* ---------------------------------------------------------------------- */

    /// @notice Approve pool — creates it on MultiStaking, locks LP, marks reward reserved.
    function approvePool(uint256 submissionId) external onlyOwner nonReentrant {
        if (submissionId >= submissions.length) revert InvalidSubmission();

        Submission storage sub = submissions[submissionId];
        if (sub.status != SubmissionStatus.Pending) revert NotPending();

        sub.status = SubmissionStatus.Approved;

        // Snapshot LP totalSupply for anti-dilution check (applies to both LOCK and BURN)
        sub.snapshotTotalSupply = IUniswapV2Pair(sub.lpToken).totalSupply();

        // LP lock timer ONLY for LOCK type (burn is permanent, no timer needed)
        if (sub.lpType == LpProtectionType.Lock) {
            // Lock until: max(30 days, poolEndBlock + 7 days grace in blocks)
            uint256 poolEndTimestamp = block.timestamp +
                ((sub.endBlock - block.number) * 3); // approximate 3s/block
            uint256 lockUntilTs = poolEndTimestamp + (GRACE_PERIOD_BLOCKS * 3);
            uint256 minLockTs = block.timestamp + (MIN_LP_LOCK_DAYS * 1 days);
            if (minLockTs > lockUntilTs) lockUntilTs = minLockTs;
            sub.lpLockUntil = uint64(lockUntilTs);
        }
        // For BURN: lpLockUntil stays 0, lpWithdrawn already true from submit

        // NOTE: reward already marked reserved at submit time (C-2 fix)

        // Create pool on MultiStaking
        uint256 duration = sub.endBlock - sub.startBlock;
        uint256 lockDur = sub.mode == PoolMode.Locked ? duration : 0;

        uint256 pid = multiStaking.createPoolByFactory(
            IERC20(sub.stakeToken),
            IERC20(sub.rewardToken),
            sub.startBlock,
            sub.endBlock,
            sub.rewardPerBlock,
            lockDur,
            sub.boostMultiplierBP
        );

        sub.pid = pid;

        // Track pid → submissionId for submitter permission checks
        pidToSubmissionId[pid] = submissionId;
        pidHasSubmission[pid] = true;

        emit PoolApproved(submissionId, pid);
    }

    /// @notice Reject pool — return LP + reward to creator. Fee is forfeited.
    function rejectPool(uint256 submissionId) external onlyOwner nonReentrant {
        if (submissionId >= submissions.length) revert InvalidSubmission();

        Submission storage sub = submissions[submissionId];
        if (sub.status != SubmissionStatus.Pending) revert NotPending();

        sub.status = SubmissionStatus.Rejected;

        // C-1 FIX: Atomic reward refund via vault.refundReward (factory-only)
        if (sub.rewardDeposited > 0) {
            uint256 refund = sub.rewardDeposited;
            sub.rewardDeposited = 0; // prevent double-refund
            rewardVault.refundReward(sub.rewardToken, sub.creator, refund);
        }

        // Return LP ONLY if it was locked (not burned — burned is irreversible)
        if (sub.lpType == LpProtectionType.Lock && !sub.lpWithdrawn && sub.lpLocked > 0) {
            sub.lpWithdrawn = true;
            IERC20(sub.lpToken).safeTransfer(sub.creator, sub.lpLocked);
        }
        // If burned, LP stays at DEAD_ADDRESS forever (creator's sacrifice)

        // Return reward (owner must have admin rescue privilege — we use vault's reserved/unreserved pattern)
        // Since we marked reserved at approve time, at this point reward was NOT yet reserved.
        // Reward is in vault. Owner must use vault.rescue() to return it, OR we can call unmarkReserved.
        // For simplicity: owner manually calls rewardVault.rescue(sub.rewardToken, sub.creator, sub.rewardDeposited)
        // after rejecting. We emit the event for clarity.

        emit PoolRejected(submissionId);
    }

    /* ---------------------------------------------------------------------- */
    /*                      CREATOR: WITHDRAW LOCKED LP                        */
    /* ---------------------------------------------------------------------- */

    function withdrawLockedLp(uint256 submissionId) external nonReentrant {
        if (submissionId >= submissions.length) revert InvalidSubmission();

        Submission storage sub = submissions[submissionId];
        if (sub.lpType == LpProtectionType.Burn) revert CannotWithdrawBurned(); // burned = forever
        if (msg.sender != sub.creator) revert NotSubmitter();
        if (sub.status != SubmissionStatus.Approved) revert NotApproved();
        if (sub.lpWithdrawn) revert LpAlreadyWithdrawn();
        if (block.timestamp < uint256(sub.lpLockUntil)) revert LpStillLocked();

        // H-4 FIX: Anti-dilution check using configurable ratio (default 2x = 20000 bps)
        uint256 currentSupply = IUniswapV2Pair(sub.lpToken).totalSupply();
        if (sub.snapshotTotalSupply > 0) {
            // Safe math: ratio = currentSupply * BPS / snapshotTotalSupply
            uint256 ratioBps = (currentSupply * BPS) / sub.snapshotTotalSupply;
            if (ratioBps > maxDilutionRatioBps) revert LpSupplyDiluted();
        }

        uint256 amount = sub.lpLocked;
        sub.lpWithdrawn = true;
        IERC20(sub.lpToken).safeTransfer(sub.creator, amount);

        emit LpWithdrawn(submissionId, sub.creator, amount);
    }

    /* ---------------------------------------------------------------------- */
    /*                              ADMIN HELPERS                              */
    /* ---------------------------------------------------------------------- */

    function extendLpLock(uint256 submissionId, uint64 newLockUntil) external onlyOwner {
        if (submissionId >= submissions.length) revert InvalidSubmission();
        Submission storage sub = submissions[submissionId];
        if (sub.lpType == LpProtectionType.Burn) revert CannotWithdrawBurned(); // N/A for burn
        require(!sub.lpWithdrawn, "already withdrawn");
        require(newLockUntil > sub.lpLockUntil, "new < current");
        sub.lpLockUntil = newLockUntil;
        emit LpLockExtended(submissionId, newLockUntil);
    }

    /// @notice Admin force unlock LP → sends back to submitter only (not arbitrary).
    ///         Only applies to LOCK type — burned LP cannot be recovered.
    function forceUnlockLp(uint256 submissionId) external onlyOwner nonReentrant {
        if (submissionId >= submissions.length) revert InvalidSubmission();
        Submission storage sub = submissions[submissionId];
        if (sub.lpType == LpProtectionType.Burn) revert CannotWithdrawBurned();
        require(!sub.lpWithdrawn, "already withdrawn");

        uint256 amount = sub.lpLocked;
        sub.lpWithdrawn = true;
        IERC20(sub.lpToken).safeTransfer(sub.creator, amount);

        emit LpWithdrawn(submissionId, sub.creator, amount);
    }

    function setEventRewardsContract(address _contract) external onlyOwner {
        eventRewardsContract = _contract;
    }

    /* ---------------------------------------------------------------------- */
    /*                      SUBMITTER: Create Event Permission                 */
    /* ---------------------------------------------------------------------- */

    /// @notice Check if caller is the submitter (creator) of a pool.
    ///         EventRewards contract can use this to gate createEvent for submitters.
    function isSubmitterOf(uint256 pid, address caller) external view returns (bool) {
        if (!pidHasSubmission[pid]) return false;
        uint256 subId = pidToSubmissionId[pid];
        Submission storage sub = submissions[subId];
        return sub.creator == caller && sub.status == SubmissionStatus.Approved;
    }

    /* ---------------------------------------------------------------------- */
    /*                  SUBMITTER: Withdraw Unused Pool Reward                 */
    /* ---------------------------------------------------------------------- */

    /// @notice Submitter withdraws unused reward AFTER pool ends.
    ///         Unused = rewardDeposited - actually consumed by emissions.
    ///         Only callable by original submitter, after pool.endBlock + grace.
    function withdrawUnusedPoolReward(uint256 submissionId) external nonReentrant {
        if (submissionId >= submissions.length) revert InvalidSubmission();

        Submission storage sub = submissions[submissionId];
        if (msg.sender != sub.creator) revert NotSubmitter();
        if (sub.status != SubmissionStatus.Approved) revert NotApproved();

        // Must be after pool end + grace period
        require(block.number > sub.endBlock + GRACE_PERIOD_BLOCKS, "pool not ended + grace");

        // Compute actually consumed reward by emission:
        // consumed = (endBlock - startBlock) * rewardPerBlock * boost / BPS
        uint256 duration = sub.endBlock - sub.startBlock;
        uint256 consumed = (duration * sub.rewardPerBlock * sub.boostMultiplierBP) / BPS;

        // Unused = deposited - consumed (what wasn't emitted)
        uint256 unused = sub.rewardDeposited > consumed
            ? sub.rewardDeposited - consumed
            : 0;

        require(unused > 0, "no unused reward");

        // Clear to prevent double-withdraw
        uint256 refundAmount = unused;
        sub.rewardDeposited = consumed; // only remaining consumed remains

        // Atomic refund via vault
        rewardVault.refundReward(sub.rewardToken, sub.creator, refundAmount);

        emit UnusedRewardWithdrawn(submissionId, sub.creator, refundAmount);
    }

    function setListingFee(uint256 _fee) external onlyOwner {
        listingFee = _fee;
        emit ListingFeeUpdated(_fee);
    }

    function setMarketingWallet(address _wallet) external onlyOwner {
        if (_wallet == address(0)) revert ZeroAddress();
        marketingWallet = _wallet;
        emit MarketingWalletUpdated(_wallet);
    }

    function setListingOpen(bool _open) external onlyOwner {
        listingOpen = _open;
    }

    function setTokenBlacklist(address token, bool blacklisted) external onlyOwner {
        blacklistedToken[token] = blacklisted;
        emit TokenBlacklistUpdated(token, blacklisted);
    }

    function setLpLockConfig(uint256 _minLpLockBps) external onlyOwner {
        require(_minLpLockBps >= 5000 && _minLpLockBps <= BPS, "invalid bps");
        minLpLockBps = _minLpLockBps;
    }

    function setMaxBoostBP(uint16 _maxBoost) external onlyOwner {
        require(_maxBoost >= 10000 && _maxBoost <= 50000, "out of range");
        maxCommunityBoostBP = _maxBoost;
    }

    function setMaxDilutionRatio(uint256 _ratioBps) external onlyOwner {
        require(_ratioBps >= 11000 && _ratioBps <= 100000, "range 1.1x-10x"); // 110%-1000%
        maxDilutionRatioBps = _ratioBps;
    }

    /* ---------------------------------------------------------------------- */
    /*                               VIEW HELPERS                              */
    /* ---------------------------------------------------------------------- */

    function totalSubmissions() external view returns (uint256) {
        return submissions.length;
    }

    function getSubmission(uint256 submissionId)
        external
        view
        returns (
            address creator,
            address stakeToken,
            address rewardToken,
            uint256 startBlock,
            uint256 endBlock,
            uint256 rewardPerBlock,
            uint16 boostBP,
            PoolMode mode,
            LpProtectionType lpType,
            uint256 rewardDeposited,
            uint256 lpLocked,
            uint64 lpLockUntil,
            bool lpWithdrawn,
            SubmissionStatus status,
            uint256 pid
        )
    {
        if (submissionId >= submissions.length) revert InvalidSubmission();
        Submission storage s = submissions[submissionId];
        return (
            s.creator, s.stakeToken, s.rewardToken,
            s.startBlock, s.endBlock, s.rewardPerBlock,
            s.boostMultiplierBP, s.mode, s.lpType,
            s.rewardDeposited,
            s.lpLocked, s.lpLockUntil, s.lpWithdrawn,
            s.status, s.pid
        );
    }

    /// @notice Get countdown timings for submission (for UI countdown display).
    function getSubmissionTimings(uint256 submissionId)
        external
        view
        returns (
            uint256 startBlock,
            uint256 endBlock,
            uint64 startTimestamp,
            uint64 endTimestamp,
            uint256 secondsUntilStart,
            uint256 secondsUntilEnd,
            bool hasStarted,
            bool hasEnded
        )
    {
        if (submissionId >= submissions.length) revert InvalidSubmission();
        Submission storage s = submissions[submissionId];

        startBlock = s.startBlock;
        endBlock = s.endBlock;
        startTimestamp = s.startTimestamp;
        endTimestamp = s.endTimestamp;

        // Compute countdown (0 if timestamp not set)
        if (s.startTimestamp > 0) {
            if (block.timestamp < s.startTimestamp) {
                secondsUntilStart = s.startTimestamp - block.timestamp;
                hasStarted = false;
            } else {
                secondsUntilStart = 0;
                hasStarted = true;
            }
        } else {
            // Fallback: derive from block delta
            hasStarted = block.number >= s.startBlock;
            if (!hasStarted) {
                secondsUntilStart = (s.startBlock - block.number) * 3; // 3s/block
            }
        }

        if (s.endTimestamp > 0) {
            if (block.timestamp < s.endTimestamp) {
                secondsUntilEnd = s.endTimestamp - block.timestamp;
                hasEnded = false;
            } else {
                secondsUntilEnd = 0;
                hasEnded = true;
            }
        } else {
            hasEnded = block.number >= s.endBlock;
            if (!hasEnded) {
                secondsUntilEnd = (s.endBlock - block.number) * 3;
            }
        }
    }

    function isLpLocked(uint256 submissionId) external view returns (bool locked, uint256 remaining) {
        if (submissionId >= submissions.length) return (false, 0);
        Submission storage s = submissions[submissionId];
        if (s.lpWithdrawn) return (false, 0);
        if (block.timestamp >= uint256(s.lpLockUntil)) return (false, 0);
        return (true, uint256(s.lpLockUntil) - block.timestamp);
    }

    /* ---------------------------------------------------------------------- */
    /*                                 Internal                                */
    /* ---------------------------------------------------------------------- */

    /// @notice Basic token sanity check — rejects EOA addresses, exotic supplies, weird decimals.
    ///         This is a minimum baseline — admin review is still required for deep inspection.
    function _probeToken(address token) internal view {
        // Must be a contract (reject EOA mistakes)
        if (token.code.length == 0) revert TokenNotContract();

        // decimals must be in reasonable range (0-18)
        try IERC20Meta(token).decimals() returns (uint8 dec) {
            if (dec > 18) revert InvalidTokenDecimals();
        } catch {
            revert InvalidTokenDecimals(); // no decimals() = not standard ERC20
        }

        // totalSupply must be > 0 and < 2^128 (reject exotic/empty tokens)
        try IERC20Meta(token).totalSupply() returns (uint256 supply) {
            if (supply == 0) revert InvalidTokenSupply();
            if (supply > type(uint128).max) revert InvalidTokenSupply();
        } catch {
            revert InvalidTokenSupply();
        }
    }

    function _validateLpToken(address lpToken, address stakeToken) internal view {
        if (lpToken == address(0)) revert InvalidLpToken();

        try IUniswapV2Pair(lpToken).factory() returns (address lpFactory) {
            if (lpFactory != address(dexFactory)) revert InvalidLpToken();
            address t0 = IUniswapV2Pair(lpToken).token0();
            address t1 = IUniswapV2Pair(lpToken).token1();

            // LP must pair stakeToken with wrappedNative (primary pair)
            bool isValid = (t0 == stakeToken && t1 == wrappedNative) ||
                           (t1 == stakeToken && t0 == wrappedNative);
            if (!isValid) revert InvalidLpToken();
        } catch {
            revert InvalidLpToken();
        }
    }

    /// @notice Safe transfer with balance delta check — rejects FoT/rebase tokens.
    function _safePullWithCheck(
        address token,
        address from,
        address to,
        uint256 amount
    ) internal {
        uint256 balBefore = IERC20(token).balanceOf(to);
        IERC20(token).safeTransferFrom(from, to, amount);
        uint256 balAfter = IERC20(token).balanceOf(to);
        if (balAfter - balBefore != amount) revert FoTTokenNotAllowed();
    }

    /// @notice Transfer LP to a destination (dead address or factory). Used for burn or lock.
    ///         For DEAD destination, we skip delta check (dead addr may already have LP from others).
    function _safePullTo(
        address token,
        address from,
        address to,
        uint256 amount
    ) internal {
        if (to == DEAD_ADDRESS) {
            // For burn: creator balance must decrease by exactly amount
            uint256 fromBalBefore = IERC20(token).balanceOf(from);
            IERC20(token).safeTransferFrom(from, to, amount);
            uint256 fromBalAfter = IERC20(token).balanceOf(from);
            if (fromBalBefore - fromBalAfter != amount) revert FoTTokenNotAllowed();
        } else {
            _safePullWithCheck(token, from, to, amount);
        }
    }

    function _sendNative(address to, uint256 amount) internal {
        (bool ok, ) = payable(to).call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
    }
}
