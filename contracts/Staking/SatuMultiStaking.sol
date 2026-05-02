// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    SafeERC20
} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {
    ReentrancyGuard
} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {ISatuRewardVault} from "../interfaces/ISatuRewardVault.sol";

/* -------------------------------------------------------------------------- */
/*                           Satu Multi Staking (V3)                          */
/* -------------------------------------------------------------------------- */
/**
 * @title SatuMultiStaking
 * @notice Chain-agnostic multi-pool staking for ERC20 and Native coin.
 *
 * Features:
 *  - Multiple pools (each pool defines stake token + reward token + emission schedule)
 *  - ERC20 stake OR native stake (native represented by address(0))
 *  - Flexible pools (withdraw anytime) OR locked pools (withdraw blocked until lock ends)
 *  - Harvest anytime (STRICT: reverts if RewardVault balance is insufficient)
 *  - Deposit window (timestamp-based) + optional whitelist (DEPOSIT ONLY)
 *  - Boost multiplier (basis points)
 *  - Reward halving schedule (block-based)
 *  - Staker count + Top-3 leaderboard by stake amount
 *  - Global blacklist (blocks deposit/harvest/compound, but NEVER blocks withdrawing principal)
 *
 * @dev Rewards are NOT stored or minted inside this contract.
 *      Rewards are paid by RewardVault via rewardVault.payReward().
 *      STRICT mode: payReward must revert if vault has insufficient balance.
 *
 * Compatible with SatuChain and any EVM chain.
 */
contract SatuMultiStaking is Ownable, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 private constant ACC_REWARD_PRECISION = 1e12;
    uint256 private constant BP_DIVISOR = 10_000;

    /// @notice Sentinel address for native coin staking.
    address public constant NATIVE_TOKEN = address(0);

    // -------------------------------------------------------------------------
    // Custom errors (cheaper than revert strings)
    // -------------------------------------------------------------------------
    error Locked();
    error PoolPaused();
    error RefundMode();
    error NotStarted();
    error DepositNotStarted();
    error DepositEnded();
    error NotWhitelisted();
    error Blacklisted();
    error InvalidAmount();
    error Insufficient();
    error NativeTransferFailed();

    /// @dev NEW: emergencyWithdraw only allowed in emergency refund mode OR cancelled pool.
    error EmergencyOnly();
    error NotAuthorizedFactory();
    error BoostTooHighForFactory();

    // -------------------------------------------------------------------------
    // Data structures
    // -------------------------------------------------------------------------
    struct PoolInfo {
        // Tokens
        IERC20 stakeToken; // ignored if isNativeStake=true
        IERC20 rewardToken; // reward token paid by RewardVault
        // Emissions
        uint256 startBlock;
        uint256 endBlock;
        uint256 lastRewardBlock;
        uint256 rewardPerBlock; // base emission per block
        uint256 accRewardPerShare; // scaled by ACC_REWARD_PRECISION
        uint256 totalStaked;
        // Lock / boost
        uint256 lockDuration; // blocks; if >0 => withdraw blocked until lockEndBlock
        bool autoCompoundEnabled; // only allowed if stakeToken == rewardToken AND !isNativeStake
        uint16 boostMultiplierBP; // 10,000 = 1x
        // Flags
        bool isPaused; // pool-level pause
        bool isCancelled; // rewards stop (users can exit)
        bool emergencyRefundMode; // rewards stop (users can exit)
        // Deposit controls (DEPOSIT ONLY)
        uint64 startTimestamp; // 0 = disabled
        uint64 endTimestamp; // 0 = disabled
        bool whitelistEnabled; // deposit requires poolWhitelist[pid][user] == true
        bool isNativeStake; // stake is native coin
        bool isFactoryCreated; // true if created by SatuStakingFactory (community pool)
        // Halving (block-based)
        uint256 halvingInterval; // blocks (0 = disabled)
        uint256 nextHalvingBlock; // next halving boundary
        uint8 maxHalvings;
        uint8 halvingCount;
        // Stats / leaderboard
        uint256 stakerCount; // number of users with amount > 0
        address[3] topStakers; // top-3 by staked amount
    }

    struct UserInfo {
        uint256 amount;
        uint256 rewardDebt;
        uint256 lockEndBlock; // updated on deposit/compound if lockDuration > 0
    }

    PoolInfo[] public poolInfo;
    mapping(uint256 => mapping(address => UserInfo)) public userInfo;

    /// @notice Owed rewards when vault was underfunded (retried on next harvest).
    mapping(uint256 => mapping(address => uint256)) public userOwedReward;

    /// @notice Pool whitelist used ONLY for deposits.
    mapping(uint256 => mapping(address => bool)) public poolWhitelist;

    /// @notice Global blacklist blocks deposit/harvest/compound across ALL pools.
    /// @dev Withdrawal of principal is always allowed.
    mapping(address => bool) public isBlacklisted;

    /// @notice Reward vault that holds reward tokens.
    ISatuRewardVault public rewardVault;

    /// @notice Authorized factory contract that can create community pools.
    address public stakingFactory;

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------
    event RewardVaultUpdated(address indexed newVault);
    event BlacklistUpdated(address indexed user, bool blocked);

    event PoolCreated(
        uint256 indexed pid,
        address stakeToken,
        address rewardToken,
        uint256 startBlock,
        uint256 endBlock,
        uint256 rewardPerBlock,
        uint256 lockDuration,
        bool autoCompound,
        uint16 boostMultiplierBP,
        bool isNativeStake
    );

    event PoolConfigUpdated(
        uint256 indexed pid,
        uint256 lockDuration,
        bool autoCompoundEnabled,
        uint16 boostMultiplierBP
    );

    event PoolDepositControlsUpdated(
        uint256 indexed pid,
        uint64 startTimestamp,
        uint64 endTimestamp,
        bool whitelistEnabled
    );

    event WhitelistUpdated(
        uint256 indexed pid,
        address indexed user,
        bool allowed
    );
    event PoolPauseUpdated(uint256 indexed pid, bool paused);
    event PoolCancelled(uint256 indexed pid);
    event EmergencyRefundModeUpdated(uint256 indexed pid, bool enabled);

    event Deposit(address indexed user, uint256 indexed pid, uint256 amount);
    event Withdraw(address indexed user, uint256 indexed pid, uint256 amount);
    event EmergencyWithdraw(
        address indexed user,
        uint256 indexed pid,
        uint256 amount
    );

    event Harvest(address indexed user, uint256 indexed pid, uint256 amount);
    event Compound(address indexed user, uint256 indexed pid, uint256 amount);

    event HalvingConfigUpdated(
        uint256 indexed pid,
        uint256 halvingInterval,
        uint8 maxHalvings
    );
    event HalvingApplied(
        uint256 indexed pid,
        uint8 halvingCount,
        uint256 newRewardPerBlock,
        uint256 nextHalvingBlock
    );

    // -------------------------------------------------------------------------
    // Constructor
    // -------------------------------------------------------------------------
    constructor(
        address initialOwner,
        address _rewardVault
    ) Ownable(initialOwner) {
        require(_rewardVault != address(0), "vault=0");
        rewardVault = ISatuRewardVault(_rewardVault);
        emit RewardVaultUpdated(_rewardVault);
    }

    // -------------------------------------------------------------------------
    // Modifiers
    // -------------------------------------------------------------------------
    modifier notBlacklisted() {
        if (isBlacklisted[msg.sender]) revert Blacklisted();
        _;
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------
    function poolLength() external view returns (uint256) {
        return poolInfo.length;
    }

    /// @notice Pending rewards for a user (simulation; does NOT check vault balance).
    function pendingReward(
        uint256 pid,
        address userAddr
    ) external view returns (uint256) {
        PoolInfo memory pool = poolInfo[pid];
        UserInfo memory user = userInfo[pid][userAddr];
        if (user.amount == 0) return 0;

        uint256 acc = pool.accRewardPerShare;
        uint256 supply = pool.totalStaked;
        uint256 currentBlock = block.number;

        if (
            currentBlock > pool.lastRewardBlock &&
            supply != 0 &&
            !pool.isCancelled &&
            !pool.emergencyRefundMode
        ) {
            uint256 from = _max(pool.lastRewardBlock, pool.startBlock);
            uint256 to = _min(currentBlock, pool.endBlock);
            if (to > from) {
                (uint256 reward, ) = _simulateRewardWithHalvingView(
                    pool,
                    from,
                    to
                );
                acc += (reward * ACC_REWARD_PRECISION) / supply;
            }
        }

        return (user.amount * acc) / ACC_REWARD_PRECISION - user.rewardDebt;
    }

    /// @notice Returns the top-3 stakers (addresses + current staked amounts).
    function getTopStakers(
        uint256 pid
    )
        external
        view
        returns (address[3] memory addrs, uint256[3] memory amounts)
    {
        PoolInfo storage pool = poolInfo[pid];
        for (uint256 i = 0; i < 3; i++) {
            addrs[i] = pool.topStakers[i];
            if (addrs[i] != address(0)) {
                amounts[i] = userInfo[pid][addrs[i]].amount;
            }
        }
    }

    /// @notice Number of active stakers (users with amount > 0).
    function getStakerCount(uint256 pid) external view returns (uint256) {
        return poolInfo[pid].stakerCount;
    }

    /// @notice Current stake of a user in a pool (used by external event contracts).
    function getUserStake(
        uint256 pid,
        address userAddr
    ) external view returns (uint256) {
        return userInfo[pid][userAddr].amount;
    }

    // -------------------------------------------------------------------------
    // Admin: global controls
    // -------------------------------------------------------------------------
    function setRewardVault(address newVault) external onlyOwner {
        require(newVault != address(0), "vault=0");
        rewardVault = ISatuRewardVault(newVault);
        emit RewardVaultUpdated(newVault);
    }

    function setStakingFactory(address _factory) external onlyOwner {
        stakingFactory = _factory;
    }

    function setBlacklist(address user, bool blocked) external onlyOwner {
        isBlacklisted[user] = blocked;
        emit BlacklistUpdated(user, blocked);
    }

    function batchSetBlacklist(
        address[] calldata users,
        bool blocked
    ) external onlyOwner {
        for (uint256 i = 0; i < users.length; i++) {
            isBlacklisted[users[i]] = blocked;
            emit BlacklistUpdated(users[i], blocked);
        }
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    // -------------------------------------------------------------------------
    // Admin: pool management
    // -------------------------------------------------------------------------
    function createPool(
        IERC20 _stakeToken,
        IERC20 _rewardToken,
        uint256 _startBlock,
        uint256 _endBlock,
        uint256 _rewardPerBlock,
        uint256 _lockDuration,
        bool _autoCompound,
        uint16 _boostMultiplierBP,
        bool _isNativeStake
    ) external onlyOwner {
        require(_startBlock < _endBlock, "bad block range");
        require(_rewardPerBlock > 0, "reward=0");
        require(address(_rewardToken) != address(0), "reward token 0");
        require(
            _boostMultiplierBP >= 1000 && _boostMultiplierBP <= 50000,
            "boost out of range"
        );

        if (_isNativeStake) {
            require(
                address(_stakeToken) == NATIVE_TOKEN,
                "native stakeToken must be 0"
            );
            require(!_autoCompound, "compound not for native");
        } else {
            require(address(_stakeToken) != address(0), "invalid stake token");
        }

        poolInfo.push(
            PoolInfo({
                stakeToken: _stakeToken,
                rewardToken: _rewardToken,
                startBlock: _startBlock,
                endBlock: _endBlock,
                lastRewardBlock: _startBlock,
                rewardPerBlock: _rewardPerBlock,
                accRewardPerShare: 0,
                totalStaked: 0,
                lockDuration: _lockDuration,
                autoCompoundEnabled: _autoCompound,
                boostMultiplierBP: _boostMultiplierBP,
                isPaused: false,
                isCancelled: false,
                emergencyRefundMode: false,
                startTimestamp: 0,
                endTimestamp: 0,
                whitelistEnabled: false,
                isNativeStake: _isNativeStake,
                isFactoryCreated: false, // admin-created pool
                halvingInterval: 0,
                nextHalvingBlock: 0,
                maxHalvings: 0,
                halvingCount: 0,
                stakerCount: 0,
                topStakers: [address(0), address(0), address(0)]
            })
        );

        uint256 pid = poolInfo.length - 1;

        emit PoolCreated(
            pid,
            _isNativeStake ? NATIVE_TOKEN : address(_stakeToken),
            address(_rewardToken),
            _startBlock,
            _endBlock,
            _rewardPerBlock,
            _lockDuration,
            _autoCompound,
            _boostMultiplierBP,
            _isNativeStake
        );
    }

    /// @notice Called by authorized factory to create community pool. Boost capped.
    function createPoolByFactory(
        IERC20 _stakeToken,
        IERC20 _rewardToken,
        uint256 _startBlock,
        uint256 _endBlock,
        uint256 _rewardPerBlock,
        uint256 _lockDuration,
        uint16 _boostMultiplierBP
    ) external returns (uint256 pid) {
        if (msg.sender != stakingFactory) revert NotAuthorizedFactory();
        // Cap boost for community pools (max 1.5x = 15000 BP)
        if (_boostMultiplierBP > 15000) revert BoostTooHighForFactory();

        require(_startBlock < _endBlock, "bad block range");
        require(_rewardPerBlock > 0, "reward=0");
        require(address(_rewardToken) != address(0), "reward token 0");
        require(
            _boostMultiplierBP >= 10000 && _boostMultiplierBP <= 15000,
            "boost out of range"
        );
        require(address(_stakeToken) != address(0), "invalid stake token");
        // Lock duration capped to pool duration
        require(
            _lockDuration <= (_endBlock - _startBlock),
            "lock > duration"
        );

        poolInfo.push(
            PoolInfo({
                stakeToken: _stakeToken,
                rewardToken: _rewardToken,
                startBlock: _startBlock,
                endBlock: _endBlock,
                lastRewardBlock: _startBlock,
                rewardPerBlock: _rewardPerBlock,
                accRewardPerShare: 0,
                totalStaked: 0,
                lockDuration: _lockDuration,
                autoCompoundEnabled: false, // disabled for community
                boostMultiplierBP: _boostMultiplierBP,
                isPaused: false,
                isCancelled: false,
                emergencyRefundMode: false,
                startTimestamp: 0,
                endTimestamp: 0,
                whitelistEnabled: false,
                isNativeStake: false, // ERC20 only for community (safer)
                isFactoryCreated: true, // community pool via factory
                halvingInterval: 0,
                nextHalvingBlock: 0,
                maxHalvings: 0,
                halvingCount: 0,
                stakerCount: 0,
                topStakers: [address(0), address(0), address(0)]
            })
        );

        pid = poolInfo.length - 1;

        emit PoolCreated(
            pid,
            address(_stakeToken),
            address(_rewardToken),
            _startBlock,
            _endBlock,
            _rewardPerBlock,
            _lockDuration,
            false,
            _boostMultiplierBP,
            false
        );
    }

    function setPoolConfig(
        uint256 pid,
        uint256 lockDuration,
        bool autoCompoundEnabled,
        uint16 boostMultiplierBP
    ) external onlyOwner {
        PoolInfo storage pool = poolInfo[pid];
        require(
            boostMultiplierBP >= 1000 && boostMultiplierBP <= 50000,
            "boost out of range"
        );

        // M-2 FIX: Factory-created pools must respect community boost cap (1.5x max)
        if (pool.isFactoryCreated) {
            require(boostMultiplierBP <= 15000, "factory pool: boost max 1.5x");
            require(!autoCompoundEnabled, "factory pool: no auto-compound");
        }

        // Cap lockDuration to pool duration (prevent trap)
        if (lockDuration > 0 && pool.endBlock > pool.startBlock) {
            require(
                lockDuration <= (pool.endBlock - pool.startBlock),
                "lock > pool duration"
            );
        }

        if (pool.isNativeStake) {
            require(!autoCompoundEnabled, "native: compound disabled");
        } else if (autoCompoundEnabled) {
            require(
                address(pool.stakeToken) == address(pool.rewardToken),
                "compound requires stake==reward"
            );
        }

        // C11 FIX: Update pool BEFORE mutating reward-affecting fields
        _updatePool(pid);

        pool.lockDuration = lockDuration;
        pool.autoCompoundEnabled = autoCompoundEnabled;
        pool.boostMultiplierBP = boostMultiplierBP;

        emit PoolConfigUpdated(
            pid,
            lockDuration,
            autoCompoundEnabled,
            boostMultiplierBP
        );
    }

    /// @notice Timestamp-based deposit controls (DEPOSIT ONLY).
    function setPoolDepositControls(
        uint256 pid,
        uint64 startTs,
        uint64 endTs,
        bool whitelistEnabled
    ) external onlyOwner {
        PoolInfo storage pool = poolInfo[pid];
        if (endTs != 0) require(startTs < endTs, "timestamp invalid");

        pool.startTimestamp = startTs;
        pool.endTimestamp = endTs;
        pool.whitelistEnabled = whitelistEnabled;

        emit PoolDepositControlsUpdated(pid, startTs, endTs, whitelistEnabled);
    }

    function setPoolWhitelist(
        uint256 pid,
        address user,
        bool allowed
    ) external onlyOwner {
        poolWhitelist[pid][user] = allowed;
        emit WhitelistUpdated(pid, user, allowed);
    }

    function batchSetPoolWhitelist(
        uint256 pid,
        address[] calldata users,
        bool allowed
    ) external onlyOwner {
        for (uint256 i = 0; i < users.length; i++) {
            poolWhitelist[pid][users[i]] = allowed;
            emit WhitelistUpdated(pid, users[i], allowed);
        }
    }

    function setPoolPause(uint256 pid, bool paused_) external onlyOwner {
        poolInfo[pid].isPaused = paused_;
        emit PoolPauseUpdated(pid, paused_);
    }

    function cancelPool(uint256 pid) external onlyOwner {
        PoolInfo storage pool = poolInfo[pid];
        require(!pool.isCancelled, "already cancelled");
        _updatePool(pid);
        pool.isCancelled = true;
        emit PoolCancelled(pid);
    }

    function setEmergencyRefundMode(
        uint256 pid,
        bool enabled
    ) external onlyOwner {
        PoolInfo storage pool = poolInfo[pid];
        _updatePool(pid);
        pool.emergencyRefundMode = enabled;
        emit EmergencyRefundModeUpdated(pid, enabled);
    }

    function setHalvingConfig(
        uint256 pid,
        uint256 halvingInterval,
        uint8 maxHalvings
    ) external onlyOwner {
        // A1 FIX: Update pool BEFORE changing halving schedule
        _updatePool(pid);

        PoolInfo storage pool = poolInfo[pid];

        pool.halvingInterval = halvingInterval;
        pool.maxHalvings = maxHalvings;
        // H-2 FIX: Reset halvingCount on new config (fresh schedule)
        pool.halvingCount = 0;

        if (halvingInterval == 0 || maxHalvings == 0) {
            pool.nextHalvingBlock = 0;
        } else {
            uint256 start = pool.startBlock;
            if (pool.lastRewardBlock > start) start = pool.lastRewardBlock;
            pool.nextHalvingBlock = start + halvingInterval;
        }

        emit HalvingConfigUpdated(pid, halvingInterval, maxHalvings);
    }

    // -------------------------------------------------------------------------
    // User functions
    // -------------------------------------------------------------------------
    function deposit(
        uint256 pid,
        uint256 amount
    ) external payable nonReentrant whenNotPaused notBlacklisted {
        PoolInfo storage pool = poolInfo[pid];
        UserInfo storage user = userInfo[pid][msg.sender];

        if (pool.isPaused) revert PoolPaused();
        if (block.number < pool.startBlock) revert NotStarted();
        if (pool.emergencyRefundMode) revert RefundMode();
        if (pool.isCancelled) revert RefundMode(); // C23 FIX: prevent deposit to cancelled pool
        if (block.number >= pool.endBlock) revert DepositEnded(); // C36 FIX: no deposits after pool ends

        // Deposit window (DEPOSIT ONLY)
        if (pool.startTimestamp != 0 && block.timestamp < pool.startTimestamp)
            revert DepositNotStarted();
        if (pool.endTimestamp != 0 && block.timestamp > pool.endTimestamp)
            revert DepositEnded();

        // Whitelist (DEPOSIT ONLY)
        if (pool.whitelistEnabled && !poolWhitelist[pid][msg.sender])
            revert NotWhitelisted();

        uint256 actualAmount;
        if (pool.isNativeStake) {
            if (msg.value == 0) revert InvalidAmount();
            if (amount > 0 && amount != msg.value) revert InvalidAmount();
            actualAmount = msg.value;
        } else {
            if (msg.value != 0) revert InvalidAmount();
            if (amount == 0) revert InvalidAmount();
            actualAmount = amount;
        }

        _updatePool(pid);

        // Auto-harvest on deposit (STRICT via vault)
        _harvestInternal(pid, msg.sender, user, pool);

        bool isNewStaker = (user.amount == 0);

        // C1 FIX: Measure actual received to prevent FoT/deflationary token drain
        if (!pool.isNativeStake) {
            uint256 balBefore = pool.stakeToken.balanceOf(address(this));
            pool.stakeToken.safeTransferFrom(
                msg.sender,
                address(this),
                actualAmount
            );
            uint256 balAfter = pool.stakeToken.balanceOf(address(this));
            uint256 received = balAfter - balBefore;
            if (received != actualAmount) revert InvalidAmount(); // reject FoT/rebase tokens
        }

        user.amount += actualAmount;
        pool.totalStaked += actualAmount;

        if (isNewStaker) pool.stakerCount += 1;

        if (pool.lockDuration > 0) {
            uint256 newLockEnd = block.number + pool.lockDuration;
            // M-4 FIX: Cap lockEndBlock to pool.endBlock (prevent lock past pool end)
            if (newLockEnd > pool.endBlock) newLockEnd = pool.endBlock;
            if (newLockEnd > user.lockEndBlock) user.lockEndBlock = newLockEnd;
        }

        user.rewardDebt =
            (user.amount * pool.accRewardPerShare) /
            ACC_REWARD_PRECISION;

        _updateLeaderboard(pid, msg.sender);
        emit Deposit(msg.sender, pid, actualAmount);
    }

    function harvest(
        uint256 pid
    ) external nonReentrant whenNotPaused notBlacklisted {
        PoolInfo storage pool = poolInfo[pid];
        UserInfo storage user = userInfo[pid][msg.sender];

        if (pool.isPaused) revert PoolPaused();
        if (pool.emergencyRefundMode) revert RefundMode();
        if (user.amount == 0) revert InvalidAmount();

        _updatePool(pid);
        _harvestInternal(pid, msg.sender, user, pool);

        user.rewardDebt =
            (user.amount * pool.accRewardPerShare) /
            ACC_REWARD_PRECISION;
    }

    /// @notice Withdraw principal. This MUST NOT depend on RewardVault balance.
    function withdraw(
        uint256 pid,
        uint256 amount
    ) external nonReentrant whenNotPaused {
        PoolInfo storage pool = poolInfo[pid];
        UserInfo storage user = userInfo[pid][msg.sender];

        if (pool.isPaused) revert PoolPaused();
        if (amount == 0) revert InvalidAmount();
        if (user.amount < amount) revert Insufficient();

        if (pool.lockDuration > 0 && block.number < user.lockEndBlock)
            revert Locked();

        _updatePool(pid);

        user.amount -= amount;
        pool.totalStaked -= amount;

        if (pool.isNativeStake) {
            (bool ok, ) = payable(msg.sender).call{value: amount}("");
            if (!ok) revert NativeTransferFailed();
        } else {
            pool.stakeToken.safeTransfer(msg.sender, amount);
        }

        if (user.amount == 0 && pool.stakerCount > 0) {
            pool.stakerCount -= 1;
        }

        user.rewardDebt =
            (user.amount * pool.accRewardPerShare) /
            ACC_REWARD_PRECISION;

        _updateLeaderboard(pid, msg.sender);
        emit Withdraw(msg.sender, pid, amount);
    }

    /**
     * @notice Emergency exit: principal-only exit WITHOUT rewards.
     * @dev SAFER:
     *  - Only allowed when pool is in emergencyRefundMode OR pool is cancelled.
     *  - Lock cannot be bypassed unless emergencyRefundMode is enabled.
     *  - Does NOT call RewardVault.
     *  - Updates pool accounting first to avoid harming other users' reward math.
     *
     * This keeps "withdraw principal always possible" in true emergency,
     * but prevents "lock bypass" in normal operations.
     */
    function emergencyWithdraw(uint256 pid) external nonReentrant {
        PoolInfo storage pool = poolInfo[pid];
        UserInfo storage user = userInfo[pid][msg.sender];

        uint256 amt = user.amount;
        if (amt == 0) revert InvalidAmount();

        // ✅ Only allow emergencyWithdraw in true emergency context
        if (!pool.emergencyRefundMode && !pool.isCancelled)
            revert EmergencyOnly();

        // H-3 FIX: Bypass lock if emergencyRefundMode OR isCancelled (both = emergency state).
        //          Entry condition already requires emergencyRefundMode || isCancelled.
        //          Keeping lock enforcement only makes sense in normal operation, which is
        //          already prevented by the entry check above.
        // (No lock check needed — user is in emergency context)

        // ✅ Keep reward accounting consistent for other stakers
        _updatePool(pid);

        pool.totalStaked -= amt;

        // Forfeit any pending rewards
        user.amount = 0;
        user.rewardDebt = 0;
        user.lockEndBlock = 0;

        if (pool.isNativeStake) {
            (bool ok, ) = payable(msg.sender).call{value: amt}("");
            if (!ok) revert NativeTransferFailed();
        } else {
            pool.stakeToken.safeTransfer(msg.sender, amt);
        }

        if (pool.stakerCount > 0) pool.stakerCount -= 1;

        _updateLeaderboard(pid, msg.sender);
        emit EmergencyWithdraw(msg.sender, pid, amt);
    }

    /// @notice Auto-compound reward into stake (only if stakeToken == rewardToken and not native).
    function compound(
        uint256 pid
    ) external nonReentrant whenNotPaused notBlacklisted {
        PoolInfo storage pool = poolInfo[pid];

        if (pool.isPaused) revert PoolPaused();
        if (pool.emergencyRefundMode) revert RefundMode();
        if (pool.isNativeStake) revert InvalidAmount();
        if (!pool.autoCompoundEnabled) revert InvalidAmount();
        if (address(pool.stakeToken) != address(pool.rewardToken))
            revert InvalidAmount();

        UserInfo storage user = userInfo[pid][msg.sender];
        if (user.amount == 0) revert InvalidAmount();

        _updatePool(pid);

        uint256 pending = (user.amount * pool.accRewardPerShare) /
            ACC_REWARD_PRECISION -
            user.rewardDebt;
        if (pending == 0) revert InvalidAmount();

        // STRICT: pull reward from vault -> this contract
        rewardVault.payReward(
            address(pool.rewardToken),
            address(this),
            pending
        );

        user.amount += pending;
        pool.totalStaked += pending;

        if (pool.lockDuration > 0) {
            uint256 newLockEnd = block.number + pool.lockDuration;
            // M-4 FIX: Cap to pool.endBlock
            if (newLockEnd > pool.endBlock) newLockEnd = pool.endBlock;
            if (newLockEnd > user.lockEndBlock) user.lockEndBlock = newLockEnd;
        }

        user.rewardDebt =
            (user.amount * pool.accRewardPerShare) /
            ACC_REWARD_PRECISION;

        _updateLeaderboard(pid, msg.sender);
        emit Compound(msg.sender, pid, pending);
    }

    // -------------------------------------------------------------------------
    // Internal: harvest
    // -------------------------------------------------------------------------
    function _harvestInternal(
        uint256 pid,
        address to,
        UserInfo storage user,
        PoolInfo storage pool
    ) internal {
        uint256 pending = (user.amount * pool.accRewardPerShare) /
            ACC_REWARD_PRECISION -
            user.rewardDebt;

        // Add previously owed rewards (from vault underfund)
        uint256 owed = userOwedReward[pid][to];
        if (owed > 0) {
            pending += owed;
            userOwedReward[pid][to] = 0;
        }

        if (pending == 0) return;

        // C35 FIX: soft-fail if vault underfunded — track as owed, don't revert
        try rewardVault.payReward(address(pool.rewardToken), to, pending) {
            emit Harvest(to, pid, pending);
        } catch {
            userOwedReward[pid][to] = pending;
        }
    }

    // -------------------------------------------------------------------------
    // Internal: pool update + halving
    // -------------------------------------------------------------------------
    function _updatePool(uint256 pid) internal {
        PoolInfo storage pool = poolInfo[pid];

        uint256 current = block.number;
        if (current <= pool.lastRewardBlock) return;

        uint256 supply = pool.totalStaked;
        if (supply == 0 || pool.isCancelled || pool.emergencyRefundMode) {
            pool.lastRewardBlock = current;
            return;
        }

        uint256 from = _max(pool.lastRewardBlock, pool.startBlock);
        uint256 to = _min(current, pool.endBlock);
        if (to <= from) {
            pool.lastRewardBlock = current;
            return;
        }

        (
            uint256 reward,
            uint256 newNextHalvingBlock
        ) = _simulateRewardWithHalving(pid, pool, from, to);

        if (reward > 0) {
            pool.accRewardPerShare += (reward * ACC_REWARD_PRECISION) / supply;
        }

        if (pool.halvingInterval > 0 && pool.maxHalvings > 0) {
            pool.nextHalvingBlock = newNextHalvingBlock;
        }

        pool.lastRewardBlock = current;
    }

    function _simulateRewardWithHalving(
        uint256 pid,
        PoolInfo storage pool,
        uint256 from,
        uint256 to
    ) internal returns (uint256 reward, uint256 newNextHalvingBlock) {
        uint256 cursor = from;
        reward = 0;

        if (
            pool.halvingInterval == 0 ||
            pool.maxHalvings == 0 ||
            pool.nextHalvingBlock == 0
        ) {
            uint256 blocks_ = to - cursor;
            reward =
                (blocks_ * pool.rewardPerBlock * pool.boostMultiplierBP) /
                BP_DIVISOR;
            return (reward, pool.nextHalvingBlock);
        }

        while (
            pool.halvingCount < pool.maxHalvings &&
            pool.nextHalvingBlock != 0 &&
            pool.nextHalvingBlock < to
        ) {
            uint256 segmentTo = pool.nextHalvingBlock;
            if (segmentTo > cursor) {
                uint256 blocksSeg = segmentTo - cursor;
                reward +=
                    (blocksSeg * pool.rewardPerBlock * pool.boostMultiplierBP) /
                    BP_DIVISOR;
                cursor = segmentTo;
            }

            pool.rewardPerBlock = pool.rewardPerBlock / 2;
            pool.halvingCount += 1;
            pool.nextHalvingBlock += pool.halvingInterval;

            emit HalvingApplied(
                pid,
                pool.halvingCount,
                pool.rewardPerBlock,
                pool.nextHalvingBlock
            );
        }

        if (cursor < to) {
            uint256 blocks2 = to - cursor;
            reward +=
                (blocks2 * pool.rewardPerBlock * pool.boostMultiplierBP) /
                BP_DIVISOR;
        }

        newNextHalvingBlock = pool.nextHalvingBlock;
    }

    function _simulateRewardWithHalvingView(
        PoolInfo memory pool,
        uint256 from,
        uint256 to
    ) internal pure returns (uint256 reward, uint256 newNextHalvingBlock) {
        uint256 cursor = from;
        reward = 0;

        uint256 rewardPerBlock = pool.rewardPerBlock;
        uint8 halvingCount = pool.halvingCount;
        uint256 nextHalvingBlock = pool.nextHalvingBlock;

        if (
            pool.halvingInterval == 0 ||
            pool.maxHalvings == 0 ||
            nextHalvingBlock == 0
        ) {
            uint256 blocks_ = to - cursor;
            reward =
                (blocks_ * rewardPerBlock * pool.boostMultiplierBP) /
                BP_DIVISOR;
            return (reward, nextHalvingBlock);
        }

        while (
            halvingCount < pool.maxHalvings &&
            nextHalvingBlock != 0 &&
            nextHalvingBlock < to
        ) {
            uint256 segmentTo = nextHalvingBlock;
            if (segmentTo > cursor) {
                uint256 blocksSeg = segmentTo - cursor;
                reward +=
                    (blocksSeg * rewardPerBlock * pool.boostMultiplierBP) /
                    BP_DIVISOR;
                cursor = segmentTo;
            }

            rewardPerBlock = rewardPerBlock / 2;
            halvingCount += 1;
            nextHalvingBlock += pool.halvingInterval;
        }

        if (cursor < to) {
            uint256 blocks2 = to - cursor;
            reward +=
                (blocks2 * rewardPerBlock * pool.boostMultiplierBP) /
                BP_DIVISOR;
        }

        newNextHalvingBlock = nextHalvingBlock;
    }

    // -------------------------------------------------------------------------
    // Internal: leaderboard (top-3)
    // -------------------------------------------------------------------------
    function _updateLeaderboard(uint256 pid, address userAddr) internal {
        PoolInfo storage pool = poolInfo[pid];
        address[3] storage top = pool.topStakers;

        uint256 userAmount = userInfo[pid][userAddr].amount;

        // If user exited, remove from top list if present
        if (userAmount == 0) {
            for (uint256 i = 0; i < 3; i++) {
                if (top[i] == userAddr) {
                    for (uint256 j = i; j < 2; j++) top[j] = top[j + 1];
                    top[2] = address(0);
                    break;
                }
            }
            return;
        }

        // Remove user from list first (then re-insert at correct position)
        for (uint256 i2 = 0; i2 < 3; i2++) {
            if (top[i2] == userAddr) {
                for (uint256 j2 = i2; j2 < 2; j2++) top[j2] = top[j2 + 1];
                top[2] = address(0);
                break;
            }
        }

        // Insert user into sorted top-3 (descending)
        for (uint256 i = 0; i < 3; i++) {
            address cur = top[i];
            if (cur == address(0)) {
                for (uint256 j = 2; j > i; j--) top[j] = top[j - 1];
                top[i] = userAddr;
                return;
            } else {
                uint256 other = userInfo[pid][cur].amount;
                if (userAmount > other) {
                    for (uint256 j2 = 2; j2 > i; j2--) top[j2] = top[j2 - 1];
                    top[i] = userAddr;
                    return;
                }
            }
        }
    }

    // -------------------------------------------------------------------------
    // Utils
    // -------------------------------------------------------------------------
    function _max(uint256 a, uint256 b) private pure returns (uint256) {
        return a > b ? a : b;
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }

    // Accept native coin (Satu native / etc.)
    receive() external payable {}
    fallback() external payable {}
}
