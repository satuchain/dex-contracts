// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * ============================================================================
 *  SatuMasterChefNative (LP-only)
 *
 *  - Users stake LP tokens (UniswapV2-style pairs) ONLY.
 *  - Rewards are paid in native token (tSTU) via SatuNativeRewardVault.
 *  - Soft-fail reward flow: if vault fails or is underfunded, user actions
 *    (deposit / withdraw / harvest) DO NOT revert (rewards are simply skipped).
 *  - Per-pool lock duration (staking-style): users cannot withdraw before lock.
 *  - Optional whitelist / anti-bot & EOA-only mode.
 *  - Global & per-user total harvested tracking for UI/analytics.
 *  - Reward halving with configurable epochs & floor.
 *  - Optional linear vesting of rewards (streaming / locked rewards).
 *  - Optional referral rewards (e.g., 5% of harvested reward to referrer).
 *  - Optional auto-refill of vault from this contract's native balance (via vault.fund()).
 *
 *  Analytics:
 *  - poolUserCount[pid]         : current number of active stakers (amount > 0).
 *  - isStaker[pid][user]        : whether user is currently counted as staker.
 *  - userMaxStaked[pid][user]   : historical max LP staked by user in this pool.
 *  - poolTopStaker[pid]         : address of top historical staker for this pool.
 *  - poolTopStakedAmount[pid]   : max LP amount ever held by top staker.
 *
 *  Leaderboard Hook (optional):
 *  - Optional hook contract to maintain Top 1-10 on-chain.
 *  - Hook is called whenever user stake amount changes.
 *  - Soft-fail via try/catch so farming never breaks if hook fails.
 * ============================================================================
 */

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {
    ReentrancyGuard
} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    SafeERC20
} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/* -------------------------------------------------------------------------- */
/*                                   Interfaces                               */
/* -------------------------------------------------------------------------- */

interface ISatuNativeRewardVault {
    function distributeReward(address to, uint256 amount) external returns (uint256 sentAmount);
    function fund() external payable;
}

interface IUniswapV2Pair {
    function factory() external view returns (address);
}

interface IUniswapV2Factory {
    function getPair(
        address tokenA,
        address tokenB
    ) external view returns (address);
}

/// @notice Optional leaderboard hook (Top 1-10 on-chain)
interface IFarmLeaderboardHook {
    function onStakeChanged(
        uint256 pid,
        address user,
        uint256 newAmount
    ) external;
}

/* -------------------------------------------------------------------------- */
/*                                   Contract                                 */
/* -------------------------------------------------------------------------- */

contract SatuMasterChefNative is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /* ---------------------------------------------------------------------- */
    /*                                  Structs                               */
    /* ---------------------------------------------------------------------- */

    struct PoolInfo {
        IERC20 lpToken;
        uint256 allocPoint;
        uint256 lastRewardBlock;
        uint256 accRewardPerShare; // 1e12 precision
        uint64 lockDuration;
        bool isActive;
    }

    struct UserInfo {
        uint256 amount;
        uint256 rewardDebt;
        uint64 lastDepositTime;
    }

    struct VestingInfo {
        uint256 locked; // locked (unvested) rewards
        uint64 lastUpdate; // last timestamp vesting was updated
    }

    /* ---------------------------------------------------------------------- */
    /*                                 Constants                              */
    /* ---------------------------------------------------------------------- */

    uint256 private constant ACC_REWARD_PRECISION = 1e12;
    uint256 private constant BPS_DENOMINATOR = 10_000;
    uint256 private constant MAX_FACTORY_ALLOC_POINT = 500;

    /* ---------------------------------------------------------------------- */
    /*                                  Storage                               */
    /* ---------------------------------------------------------------------- */

    IUniswapV2Factory public immutable factory;
    address public immutable wrappedNative; // e.g. WSTU (wrapped native)
    address public immutable rewardVault; // SatuNativeRewardVault (native vault)
    uint256 public immutable startBlock;

    uint256 public rewardPerBlock;
    uint256 public totalAllocPoint;
    bool public paused;

    PoolInfo[] public poolInfo;
    mapping(uint256 => mapping(address => UserInfo)) public userInfo;
    mapping(uint256 => mapping(address => VestingInfo)) public vestingInfo;

    mapping(IERC20 => bool) public lpTokenExists;

    /* ---------------------------------------------------------------------- */
    /*                      Leaderboard Hook (Top 1-10)                        */
    /* ---------------------------------------------------------------------- */

    IFarmLeaderboardHook public leaderboardHook;

    event LeaderboardHookUpdated(
        address indexed oldHook,
        address indexed newHook
    );

    /* ---------------------------------------------------------------------- */
    /*                        Global Harvest / Analytics                       */
    /* ---------------------------------------------------------------------- */

    /// @notice Total rewards successfully sent (user + referrals) via vault.
    uint256 public totalHarvested;

    /// @notice Total net reward received by each user (only as user).
    mapping(address => uint256) public userTotalHarvested;

    /// @notice Rewards owed to user but unpaid (vault was empty/paused).
    mapping(uint256 => mapping(address => uint256)) public userOwedReward;

    /// @notice Total reward distributed for each pool (user + referrals).
    mapping(uint256 => uint256) public poolTotalHarvested;

    /* ---------------------------------------------------------------------- */
    /*                              Halving Config                             */
    /* ---------------------------------------------------------------------- */

    bool public halvingEnabled;
    uint256 public halvingEpochBlocks;
    uint256 public halvingRateBps;
    uint256 public minimumRewardFloor;
    uint256 public maxEpoch;
    bool public autoDisableHalvingOnFloor;

    uint256 public currentEpoch;
    uint256 public lastHalvingBlock;

    /* ---------------------------------------------------------------------- */
    /*                            Whitelist / Anti-bot                         */
    /* ---------------------------------------------------------------------- */

    bool public whitelistEnabled;
    mapping(address => bool) public isWhitelisted;

    bool public eoaOnlyEnabled;

    /* ---------------------------------------------------------------------- */
    /*                         Reward Vesting / Streaming                      */
    /* ---------------------------------------------------------------------- */

    bool public vestingEnabled;
    uint256 public vestingDuration;
    uint256 public vestingImmediateUnlockBps;

    /* ---------------------------------------------------------------------- */
    /*                          Referral Reward System                         */
    /* ---------------------------------------------------------------------- */

    bool public referralEnabled;
    uint256 public referralRateBps;

    mapping(address => address) public referrerOf;
    mapping(address => uint256) public referralRewards;
    mapping(address => uint256) public referredVolume;

    /* ---------------------------------------------------------------------- */
    /*                          Auto-Refill Vault Logic                        */
    /* ---------------------------------------------------------------------- */

    bool public autoRefillEnabled;
    uint256 public vaultMinBalance;

    /* ---------------------------------------------------------------------- */
    /*                          Event Lock (per pool)                          */
    /* ---------------------------------------------------------------------- */

    /// @notice Authorized EventRewards contract that can lock/unlock pools.
    address public eventRewardsContract;

    /// @notice Authorized FarmFactory contract that can add community pools.
    address public farmFactory;

    /// @notice Pool withdraw locked FROM this timestamp (0 = no lock).
    mapping(uint256 => uint64) public poolEventLockFrom;
    /// @notice Pool withdraw locked UNTIL this timestamp (0 = no lock).
    mapping(uint256 => uint64) public poolEventLockUntil;

    /* ---------------------------------------------------------------------- */
    /*                               Staker Analytics                          */
    /* ---------------------------------------------------------------------- */

    mapping(uint256 => uint256) public poolUserCount;
    mapping(uint256 => mapping(address => bool)) public isStaker;
    mapping(uint256 => mapping(address => uint256)) public userMaxStaked;
    mapping(uint256 => address) public poolTopStaker;
    mapping(uint256 => uint256) public poolTopStakedAmount;

    /* ---------------------------------------------------------------------- */
    /*                                  Errors                                 */
    /* ---------------------------------------------------------------------- */

    error InvalidPid();
    error ZeroAddress();
    error AlreadyExists();
    error InvalidLpToken();
    error CannotRescueLpToken();
    error PausedError();
    error ZeroAmount();
    error NotWhitelisted();
    error EOARequired();
    error StillLocked();
    error EventLocked();
    error InvalidReferrer();
    error NotAuthorizedEventRewards();
    error NotAuthorizedFactory();
    error FactoryAllocTooHigh();

    /* ---------------------------------------------------------------------- */
    /*                                  Events                                 */
    /* ---------------------------------------------------------------------- */

    event PoolAdded(
        uint256 indexed pid,
        address lpToken,
        uint256 allocPoint,
        uint64 lockDuration
    );
    event PoolUpdated(
        uint256 indexed pid,
        uint256 allocPoint,
        uint64 lockDuration,
        bool isActive
    );

    event Deposit(address indexed user, uint256 indexed pid, uint256 amount);
    event Withdraw(address indexed user, uint256 indexed pid, uint256 amount);

    /// @dev userReward/referralReward = amount actually paid (after vault clamp/softfail)
    event Harvest(
        address indexed user,
        uint256 indexed pid,
        uint256 userReward,
        uint256 referralReward,
        uint256 newlyLocked
    );

    event EmergencyWithdraw(
        address indexed user,
        uint256 indexed pid,
        uint256 amount
    );

    event RewardPerBlockUpdated(uint256 oldValue, uint256 newValue);
    event Paused(bool status);

    event HalvingApplied(
        uint256 indexed epoch,
        uint256 oldRewardPerBlock,
        uint256 newRewardPerBlock
    );
    event HalvingConfigUpdated(
        bool enabled,
        uint256 epochBlocks,
        uint256 rateBps,
        uint256 minRewardFloor,
        uint256 maxEpoch_,
        bool autoDisable
    );

    event WhitelistStatusUpdated(bool enabled);
    event WhitelistUserUpdated(address indexed user, bool allowed);

    event EOAOnlyStatusUpdated(bool enabled);

    event VestingConfigUpdated(
        bool enabled,
        uint256 duration,
        uint256 immediateUnlockBps
    );
    event VestingUpdated(
        address indexed user,
        uint256 indexed pid,
        uint256 unlocked,
        uint256 remainingLocked
    );

    event ReferralConfigUpdated(bool enabled, uint256 rateBps);
    event ReferralRegistered(address indexed user, address indexed referrer);
    event ReferralPaid(
        address indexed user,
        address indexed referrer,
        uint256 indexed pid,
        uint256 amount
    );

    event VaultRefillConfigUpdated(bool enabled, uint256 minBalanceWei);
    event VaultAutoRefilled(uint256 amount);

    event PoolStakerStatsUpdated(
        uint256 indexed pid,
        uint256 userCount,
        address indexed topStaker,
        uint256 topStakedAmount
    );

    event EventRewardsContractUpdated(address indexed oldAddr, address indexed newAddr);
    event FarmFactoryUpdated(address indexed oldAddr, address indexed newAddr);
    event PoolEventLockSet(uint256 indexed pid, uint64 lockUntil);

    /* ---------------------------------------------------------------------- */
    /*                                  Modifiers                              */
    /* ---------------------------------------------------------------------- */

    modifier validPid(uint256 pid) {
        if (pid >= poolInfo.length) revert InvalidPid();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert PausedError();
        _;
    }

    /* ---------------------------------------------------------------------- */
    /*                                 Constructor                             */
    /* ---------------------------------------------------------------------- */

    constructor(
        address _initialOwner,
        address _factory,
        address _wrappedNative,
        address _rewardVault,
        uint256 _rewardPerBlock,
        uint256 _startBlock
    ) Ownable(_initialOwner) {
        if (_factory == address(0)) revert ZeroAddress();
        if (_wrappedNative == address(0)) revert ZeroAddress();
        if (_rewardVault == address(0)) revert ZeroAddress();
        if (_rewardPerBlock == 0) revert ZeroAmount();

        factory = IUniswapV2Factory(_factory);
        wrappedNative = _wrappedNative;
        rewardVault = _rewardVault;
        rewardPerBlock = _rewardPerBlock;
        startBlock = _startBlock;

        // Defaults: halving
        halvingEnabled = true;
        halvingEpochBlocks = 200_000;
        halvingRateBps = 9_000; // 90%
        minimumRewardFloor = 0.002 ether; // native floor (tSTU)
        maxEpoch = 20;
        autoDisableHalvingOnFloor = true;

        currentEpoch = 0;
        lastHalvingBlock = _startBlock;

        // Defaults: vesting & referral
        vestingEnabled = false;
        vestingDuration = 0;
        vestingImmediateUnlockBps = 10_000;

        referralEnabled = false;
        referralRateBps = 500; // 5%

        // Defaults: whitelist / EOA
        whitelistEnabled = false;
        eoaOnlyEnabled = false;

        // Defaults: auto-refill
        autoRefillEnabled = false;
        vaultMinBalance = 0;
    }

    /* ---------------------------------------------------------------------- */
    /*                              Helper Views                               */
    /* ---------------------------------------------------------------------- */

    function poolLength() external view returns (uint256) {
        return poolInfo.length;
    }

    /// @dev Simulates halving to give accurate pending reward estimate.
    function pendingReward(
        uint256 pid,
        address _user
    ) external view validPid(pid) returns (uint256) {
        PoolInfo memory pool = poolInfo[pid];
        UserInfo memory user = userInfo[pid][_user];

        uint256 acc = pool.accRewardPerShare;
        uint256 lpSupply = pool.lpToken.balanceOf(address(this));

        if (
            block.number > pool.lastRewardBlock &&
            lpSupply > 0 &&
            totalAllocPoint > 0 &&
            pool.allocPoint > 0
        ) {
            // Simulate halving for accurate view
            uint256 simRewardPerBlock = rewardPerBlock;
            uint256 simEpoch = currentEpoch;
            uint256 simLastHalving = lastHalvingBlock;

            if (halvingEnabled) {
                while (
                    simEpoch < maxEpoch &&
                    block.number >= simLastHalving + halvingEpochBlocks
                ) {
                    uint256 newReward = (simRewardPerBlock * halvingRateBps) / BPS_DENOMINATOR;
                    if (newReward < minimumRewardFloor) newReward = minimumRewardFloor;
                    if (newReward == simRewardPerBlock) break;
                    simRewardPerBlock = newReward;
                    simEpoch++;
                    simLastHalving += halvingEpochBlocks;
                }
            }

            uint256 multiplier = block.number - pool.lastRewardBlock;
            uint256 reward = (multiplier * simRewardPerBlock * pool.allocPoint) /
                totalAllocPoint;
            acc += (reward * ACC_REWARD_PRECISION) / lpSupply;
        }

        uint256 accumulatedReward = (user.amount * acc) / ACC_REWARD_PRECISION;
        return accumulatedReward > user.rewardDebt ? accumulatedReward - user.rewardDebt : 0;
    }

    /* ---------------------------------------------------------------------- */
    /*                         Leaderboard Hook Admin                          */
    /* ---------------------------------------------------------------------- */

    function setLeaderboardHook(address hook) external onlyOwner {
        address old = address(leaderboardHook);
        leaderboardHook = IFarmLeaderboardHook(hook);
        emit LeaderboardHookUpdated(old, hook);
    }

    function _notifyLeaderboard(
        uint256 pid,
        address user,
        uint256 newAmount
    ) internal {
        address hook = address(leaderboardHook);
        if (hook == address(0)) return;

        try leaderboardHook.onStakeChanged(pid, user, newAmount) {
            // ok
        } catch {
            // ignore
        }
    }

    /* ---------------------------------------------------------------------- */
    /*                              Internal Guards                             */
    /* ---------------------------------------------------------------------- */

    function _enforceEOA(address user) internal view {
        if (eoaOnlyEnabled && user.code.length > 0) revert EOARequired();
    }

    function _enforceWhitelist(address user) internal view {
        if (whitelistEnabled && !isWhitelisted[user]) revert NotWhitelisted();
    }

    function _beforeUserAction(address user) internal view {
        _enforceEOA(user);
        _enforceWhitelist(user);
    }

    function _isValidLp(address lp) internal view returns (bool) {
        try IUniswapV2Pair(lp).factory() returns (address lpFactory) {
            return lpFactory == address(factory);
        } catch {
            return false;
        }
    }

    /* ---------------------------------------------------------------------- */
    /*                           Staker Analytics Helpers                       */
    /* ---------------------------------------------------------------------- */

    function _updateStakerStatsOnDeposit(
        uint256 pid,
        address userAddr,
        uint256 prevAmount,
        uint256 newAmount
    ) internal {
        if (newAmount == prevAmount) return;

        if (prevAmount == 0 && newAmount > 0 && !isStaker[pid][userAddr]) {
            isStaker[pid][userAddr] = true;
            poolUserCount[pid] += 1;

            emit PoolStakerStatsUpdated(
                pid,
                poolUserCount[pid],
                poolTopStaker[pid],
                poolTopStakedAmount[pid]
            );
        }

        if (newAmount > userMaxStaked[pid][userAddr]) {
            userMaxStaked[pid][userAddr] = newAmount;

            if (newAmount > poolTopStakedAmount[pid]) {
                poolTopStakedAmount[pid] = newAmount;
                poolTopStaker[pid] = userAddr;

                emit PoolStakerStatsUpdated(
                    pid,
                    poolUserCount[pid],
                    userAddr,
                    newAmount
                );
            }
        }
    }

    function _updateStakerStatsOnWithdraw(
        uint256 pid,
        address userAddr,
        uint256 prevAmount,
        uint256 newAmount
    ) internal {
        if (newAmount == prevAmount) return;

        if (prevAmount > 0 && newAmount == 0 && isStaker[pid][userAddr]) {
            isStaker[pid][userAddr] = false;
            if (poolUserCount[pid] > 0) poolUserCount[pid] -= 1;

            emit PoolStakerStatsUpdated(
                pid,
                poolUserCount[pid],
                poolTopStaker[pid],
                poolTopStakedAmount[pid]
            );
        }
        // NOTE: poolTopStakedAmount & poolTopStaker are historical max.
    }

    /* ---------------------------------------------------------------------- */
    /*                                   Admin                                  */
    /* ---------------------------------------------------------------------- */

    function setPaused(bool _paused) external onlyOwner {
        paused = _paused;
        emit Paused(_paused);
    }

    function addPool(
        uint256 _allocPoint,
        IERC20 _lpToken,
        uint64 _lockDuration,
        bool _withUpdate
    ) external onlyOwner {
        address lp = address(_lpToken);
        if (lp == address(0)) revert ZeroAddress();
        if (lpTokenExists[_lpToken]) revert AlreadyExists();
        if (!_isValidLp(lp)) revert InvalidLpToken();

        if (_withUpdate) massUpdatePools();

        uint256 lastReward = block.number > startBlock
            ? block.number
            : startBlock;
        totalAllocPoint += _allocPoint;

        poolInfo.push(
            PoolInfo({
                lpToken: _lpToken,
                allocPoint: _allocPoint,
                lastRewardBlock: lastReward,
                accRewardPerShare: 0,
                lockDuration: _lockDuration,
                isActive: true
            })
        );

        lpTokenExists[_lpToken] = true;

        emit PoolAdded(poolInfo.length - 1, lp, _allocPoint, _lockDuration);
    }

    function setPool(
        uint256 pid,
        uint256 _allocPoint,
        uint64 _lockDuration,
        bool _isActive,
        bool _withUpdate
    ) external onlyOwner validPid(pid) {
        if (_withUpdate) massUpdatePools();

        PoolInfo storage pool = poolInfo[pid];
        totalAllocPoint = totalAllocPoint - pool.allocPoint + _allocPoint;

        pool.allocPoint = _allocPoint;
        pool.lockDuration = _lockDuration;
        pool.isActive = _isActive;

        emit PoolUpdated(pid, _allocPoint, _lockDuration, _isActive);
    }

    function updateRewardPerBlock(
        uint256 _newRewardPerBlock
    ) external onlyOwner {
        if (_newRewardPerBlock == 0) revert ZeroAmount();
        massUpdatePools();
        emit RewardPerBlockUpdated(rewardPerBlock, _newRewardPerBlock);
        rewardPerBlock = _newRewardPerBlock;
    }

    /* ---------------------------------------------------------------------- */
    /*                               Halving Admin                              */
    /* ---------------------------------------------------------------------- */

    function setHalvingConfig(
        bool _enabled,
        uint256 _epochBlocks,
        uint256 _rateBps,
        uint256 _minRewardFloor,
        uint256 _maxEpoch,
        bool _autoDisable
    ) external onlyOwner {
        require(_epochBlocks > 0, "epochBlocks=0");
        require(_rateBps <= BPS_DENOMINATOR, "rateBps>100%");
        require(_maxEpoch > 0, "maxEpoch=0");

        halvingEnabled = _enabled;
        halvingEpochBlocks = _epochBlocks;
        halvingRateBps = _rateBps;
        minimumRewardFloor = _minRewardFloor;
        maxEpoch = _maxEpoch;
        autoDisableHalvingOnFloor = _autoDisable;

        emit HalvingConfigUpdated(
            _enabled,
            _epochBlocks,
            _rateBps,
            _minRewardFloor,
            _maxEpoch,
            _autoDisable
        );
    }

    /* ---------------------------------------------------------------------- */
    /*                          Whitelist / EOA Admin                           */
    /* ---------------------------------------------------------------------- */

    function setWhitelistEnabled(bool _enabled) external onlyOwner {
        whitelistEnabled = _enabled;
        emit WhitelistStatusUpdated(_enabled);
    }

    function setWhitelisted(address user, bool allowed) external onlyOwner {
        isWhitelisted[user] = allowed;
        emit WhitelistUserUpdated(user, allowed);
    }

    function setEOAOnlyEnabled(bool _enabled) external onlyOwner {
        eoaOnlyEnabled = _enabled;
        emit EOAOnlyStatusUpdated(_enabled);
    }

    /* ---------------------------------------------------------------------- */
    /*                             Vesting Admin                                */
    /* ---------------------------------------------------------------------- */

    function setVestingConfig(
        bool _enabled,
        uint256 _duration,
        uint256 _immediateUnlockBps
    ) external onlyOwner {
        require(_immediateUnlockBps <= BPS_DENOMINATOR, "immediate>100%");
        vestingEnabled = _enabled;
        vestingDuration = _duration;
        vestingImmediateUnlockBps = _immediateUnlockBps;

        emit VestingConfigUpdated(_enabled, _duration, _immediateUnlockBps);
    }

    /* ---------------------------------------------------------------------- */
    /*                            Referral Admin                                */
    /* ---------------------------------------------------------------------- */

    function setReferralConfig(
        bool _enabled,
        uint256 _rateBps
    ) external onlyOwner {
        require(_rateBps <= BPS_DENOMINATOR, "rate>100%");
        referralEnabled = _enabled;
        referralRateBps = _rateBps;

        emit ReferralConfigUpdated(_enabled, _rateBps);
    }

    function setReferrer(address _referrer) external {
        if (_referrer == address(0)) revert InvalidReferrer();
        if (_referrer == msg.sender) revert InvalidReferrer();
        if (referrerOf[msg.sender] != address(0)) revert InvalidReferrer();

        referrerOf[msg.sender] = _referrer;
        emit ReferralRegistered(msg.sender, _referrer);
    }

    /* ---------------------------------------------------------------------- */
    /*                          Auto-refill Vault Admin                         */
    /* ---------------------------------------------------------------------- */

    function setVaultRefillConfig(
        bool _enabled,
        uint256 _minBalanceWei
    ) external onlyOwner {
        autoRefillEnabled = _enabled;
        vaultMinBalance = _minBalanceWei;
        emit VaultRefillConfigUpdated(_enabled, _minBalanceWei);
    }

    /* ---------------------------------------------------------------------- */
    /*                       Event Lock (per pool) Admin                        */
    /* ---------------------------------------------------------------------- */

    /// @notice Set the authorized EventRewards contract.
    function setEventRewardsContract(address _eventRewards) external onlyOwner {
        address old = eventRewardsContract;
        eventRewardsContract = _eventRewards;
        emit EventRewardsContractUpdated(old, _eventRewards);
    }

    /// @notice Lock withdraw for a pool between lockFrom → lockUntil. Callable by owner or EventRewards.
    function setPoolEventLock(uint256 pid, uint64 lockFrom, uint64 lockUntil) external validPid(pid) {
        if (msg.sender != owner() && msg.sender != eventRewardsContract)
            revert NotAuthorizedEventRewards();

        poolEventLockFrom[pid] = lockFrom;
        poolEventLockUntil[pid] = lockUntil;
        emit PoolEventLockSet(pid, lockUntil);
    }

    /* ---------------------------------------------------------------------- */
    /*                     Farm Factory (Community Pools)                       */
    /* ---------------------------------------------------------------------- */

    /// @notice Set the authorized FarmFactory contract.
    function setFarmFactory(address _factory) external onlyOwner {
        address old = farmFactory;
        farmFactory = _factory;
        emit FarmFactoryUpdated(old, _factory);
    }

    /// @notice Add a community pool. Only callable by authorized FarmFactory.
    function addPoolByFactory(
        uint256 _allocPoint,
        IERC20 _lpToken,
        uint64 _lockDuration
    ) external {
        if (msg.sender != farmFactory) revert NotAuthorizedFactory();
        if (_allocPoint > MAX_FACTORY_ALLOC_POINT) revert FactoryAllocTooHigh();

        address lp = address(_lpToken);
        if (lp == address(0)) revert ZeroAddress();
        if (lpTokenExists[_lpToken]) revert AlreadyExists();
        if (!_isValidLp(lp)) revert InvalidLpToken();

        uint256 lastReward = block.number > startBlock
            ? block.number
            : startBlock;
        totalAllocPoint += _allocPoint;

        poolInfo.push(
            PoolInfo({
                lpToken: _lpToken,
                allocPoint: _allocPoint,
                lastRewardBlock: lastReward,
                accRewardPerShare: 0,
                lockDuration: _lockDuration,
                isActive: true
            })
        );

        lpTokenExists[_lpToken] = true;

        emit PoolAdded(poolInfo.length - 1, lp, _allocPoint, _lockDuration);
    }

    /* ---------------------------------------------------------------------- */
    /*                       Rescue Token (Non-LP only)                         */
    /* ---------------------------------------------------------------------- */

    function rescueTokens(
        address token,
        uint256 amount,
        address to
    ) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        if (to == address(0)) revert ZeroAddress();

        for (uint256 i = 0; i < poolInfo.length; i++) {
            if (address(poolInfo[i].lpToken) == token)
                revert CannotRescueLpToken();
        }

        IERC20(token).safeTransfer(to, amount);
    }

    /* ---------------------------------------------------------------------- */
    /*                               Pool Updates                               */
    /* ---------------------------------------------------------------------- */

    function _applyHalvingIfNeeded() internal {
        if (!halvingEnabled) return;

        // Apply ALL missed epochs (not just one)
        while (
            halvingEnabled &&
            currentEpoch < maxEpoch &&
            block.number >= lastHalvingBlock + halvingEpochBlocks
        ) {
            uint256 oldReward = rewardPerBlock;
            uint256 newReward = (oldReward * halvingRateBps) / BPS_DENOMINATOR;

            if (newReward < minimumRewardFloor) {
                newReward = minimumRewardFloor;
                if (autoDisableHalvingOnFloor) halvingEnabled = false;
            }

            if (newReward == oldReward) break;

            rewardPerBlock = newReward;
            currentEpoch += 1;
            lastHalvingBlock += halvingEpochBlocks;

            emit HalvingApplied(currentEpoch, oldReward, newReward);
        }
    }

    function massUpdatePools() public {
        _applyHalvingIfNeeded();

        uint256 len = poolInfo.length;
        for (uint256 pid = 0; pid < len; pid++) {
            updatePool(pid);
        }
    }

    function updatePool(uint256 pid) public validPid(pid) {
        _applyHalvingIfNeeded(); // C2 fix: apply halving on every pool update

        PoolInfo storage pool = poolInfo[pid];

        if (block.number <= pool.lastRewardBlock) return;

        uint256 lpSupply = pool.lpToken.balanceOf(address(this));

        if (lpSupply == 0 || pool.allocPoint == 0 || totalAllocPoint == 0) {
            pool.lastRewardBlock = block.number;
            return;
        }

        uint256 multiplier = block.number - pool.lastRewardBlock;
        uint256 reward = (multiplier * rewardPerBlock * pool.allocPoint) /
            totalAllocPoint;

        pool.accRewardPerShare += (reward * ACC_REWARD_PRECISION) / lpSupply;
        pool.lastRewardBlock = block.number;
    }

    /* ---------------------------------------------------------------------- */
    /*                           Core Reward Logic                               */
    /* ---------------------------------------------------------------------- */

    function _updateVestingAndSplit(
        uint256 pid,
        address _user,
        uint256 baseUserReward
    ) internal returns (uint256 immediateToUser, uint256 newlyLocked) {
        immediateToUser = 0;
        newlyLocked = 0;

        if (!vestingEnabled || vestingDuration == 0) {
            return (baseUserReward, 0);
        }

        VestingInfo storage v = vestingInfo[pid][_user];

        // 1) unlock from previous locked rewards
        uint256 unlocked = 0;
        if (v.locked > 0 && v.lastUpdate > 0) {
            uint256 elapsed = block.timestamp - v.lastUpdate;
            if (elapsed >= vestingDuration) {
                unlocked = v.locked;
                v.locked = 0;
            } else {
                unlocked = (v.locked * elapsed) / vestingDuration;
                v.locked -= unlocked;
            }
        }

        // 2) split new reward into immediate + newly locked
        uint256 immediatePortion = (baseUserReward *
            vestingImmediateUnlockBps) / BPS_DENOMINATOR;
        if (immediatePortion > baseUserReward)
            immediatePortion = baseUserReward;

        newlyLocked = baseUserReward - immediatePortion;
        if (newlyLocked > 0) v.locked += newlyLocked;

        // 3) total immediate payout = unlocked + immediate portion
        immediateToUser = unlocked + immediatePortion;

        v.lastUpdate = uint64(block.timestamp);

        emit VestingUpdated(_user, pid, unlocked, v.locked);
    }

    function _autoRefillVaultIfNeeded() internal {
        if (!autoRefillEnabled || vaultMinBalance == 0) return;

        uint256 vaultBal = address(rewardVault).balance;
        if (vaultBal >= vaultMinBalance) return;

        uint256 shortfall = vaultMinBalance - vaultBal;
        uint256 available = address(this).balance;
        if (available == 0) return;

        uint256 topUp = shortfall > available ? available : shortfall;

        // Use vault.fund() so vault analytics (Funded/totalReceived) are tracked.
        try ISatuNativeRewardVault(rewardVault).fund{value: topUp}() {
            emit VaultAutoRefilled(topUp);
        } catch {
            // ignore
        }
    }

    /// @dev Returns the paid amount. Vault may clamp or fail (soft-fail).
    function _safeNativeReward(
        address to,
        uint256 amount
    ) internal returns (uint256 paid) {
        if (amount == 0) return 0;

        _autoRefillVaultIfNeeded();

        try ISatuNativeRewardVault(rewardVault).distributeReward(to, amount) returns (uint256 sentAmount) {
            paid = sentAmount;
        } catch {
            paid = 0;
        }
    }

    function _harvestReward(
        uint256 pid,
        address _user,
        PoolInfo storage pool,
        UserInfo storage user
    ) internal returns (uint256 totalPaid) {
        uint256 pending = (user.amount * pool.accRewardPerShare) /
            ACC_REWARD_PRECISION -
            user.rewardDebt;

        // Add any previously owed (unpaid) rewards
        uint256 owed = userOwedReward[pid][_user];
        if (owed > 0) {
            pending += owed;
            userOwedReward[pid][_user] = 0;
        }

        if (pending == 0) return 0;

        // Referral calc
        uint256 baseUserReward = pending;
        uint256 referralReward = 0;

        address ref = referrerOf[_user];
        if (
            referralEnabled &&
            ref != address(0) &&
            ref != _user &&
            referralRateBps > 0
        ) {
            referralReward = (pending * referralRateBps) / BPS_DENOMINATOR;
            if (referralReward > pending) referralReward = pending;
            baseUserReward = pending - referralReward;
        }

        // Vesting split (user side)
        (uint256 wantToUser, uint256 newlyLocked) = _updateVestingAndSplit(
            pid,
            _user,
            baseUserReward
        );

        uint256 paidToUser = 0;
        uint256 paidToRef = 0;

        if (wantToUser > 0) {
            paidToUser = _safeNativeReward(_user, wantToUser);
            if (paidToUser > 0) {
                userTotalHarvested[_user] += paidToUser;
            }
            // Track unpaid portion so user can claim later
            uint256 unpaidUser = wantToUser - paidToUser;
            if (unpaidUser > 0) {
                userOwedReward[pid][_user] += unpaidUser;
            }
        }

        if (referralReward > 0 && ref != address(0) && ref != _user) {
            paidToRef = _safeNativeReward(ref, referralReward);
            if (paidToRef > 0) {
                referralRewards[ref] += paidToRef;
                referredVolume[ref] += pending;
                emit ReferralPaid(_user, ref, pid, paidToRef);
            }
        }

        totalPaid = paidToUser + paidToRef;

        if (totalPaid > 0) {
            totalHarvested += totalPaid;
            poolTotalHarvested[pid] += totalPaid;
        }

        emit Harvest(_user, pid, paidToUser, paidToRef, newlyLocked);
    }

    /* ---------------------------------------------------------------------- */
    /*                               User Actions                               */
    /* ---------------------------------------------------------------------- */

    function deposit(
        uint256 pid,
        uint256 amount
    ) external nonReentrant validPid(pid) whenNotPaused {
        _beforeUserAction(msg.sender);

        PoolInfo storage pool = poolInfo[pid];
        require(pool.isActive, "pool inactive");

        UserInfo storage user = userInfo[pid][msg.sender];
        uint256 prevAmount = user.amount;

        updatePool(pid);

        if (user.amount > 0) {
            _harvestReward(pid, msg.sender, pool, user);
        }

        if (amount > 0) {
            pool.lpToken.safeTransferFrom(msg.sender, address(this), amount);
            user.amount += amount;
            user.lastDepositTime = uint64(block.timestamp);
        }

        _updateStakerStatsOnDeposit(pid, msg.sender, prevAmount, user.amount);
        _notifyLeaderboard(pid, msg.sender, user.amount);

        user.rewardDebt =
            (user.amount * pool.accRewardPerShare) /
            ACC_REWARD_PRECISION;

        emit Deposit(msg.sender, pid, amount);
    }

    function withdraw(
        uint256 pid,
        uint256 amount
    ) external nonReentrant validPid(pid) whenNotPaused {
        _beforeUserAction(msg.sender);

        PoolInfo storage pool = poolInfo[pid];
        UserInfo storage user = userInfo[pid][msg.sender];

        require(user.amount >= amount, "withdraw: not enough");

        // Event lock: block withdraw only during active event window (from → until)
        if (amount > 0 && poolEventLockUntil[pid] > 0) {
            if (
                block.timestamp >= uint256(poolEventLockFrom[pid]) &&
                block.timestamp < uint256(poolEventLockUntil[pid])
            ) revert EventLocked();
        }

        if (pool.lockDuration > 0 && amount > 0) {
            uint256 unlockTime = uint256(user.lastDepositTime) +
                uint256(pool.lockDuration);
            if (block.timestamp < unlockTime) revert StillLocked();
        }

        uint256 prevAmount = user.amount;

        updatePool(pid);
        _harvestReward(pid, msg.sender, pool, user);

        if (amount > 0) {
            user.amount -= amount;
            pool.lpToken.safeTransfer(msg.sender, amount);
        }

        _updateStakerStatsOnWithdraw(pid, msg.sender, prevAmount, user.amount);
        _notifyLeaderboard(pid, msg.sender, user.amount);

        user.rewardDebt =
            (user.amount * pool.accRewardPerShare) /
            ACC_REWARD_PRECISION;

        emit Withdraw(msg.sender, pid, amount);
    }

    function harvest(
        uint256 pid
    ) external nonReentrant validPid(pid) whenNotPaused {
        _beforeUserAction(msg.sender);

        PoolInfo storage pool = poolInfo[pid];
        UserInfo storage user = userInfo[pid][msg.sender];

        updatePool(pid);
        _harvestReward(pid, msg.sender, pool, user);

        user.rewardDebt =
            (user.amount * pool.accRewardPerShare) /
            ACC_REWARD_PRECISION;
    }

    function emergencyWithdraw(
        uint256 pid
    ) external nonReentrant validPid(pid) {
        // H2: NO whitelist/EOA check here — emergency withdraw must always work
        // to prevent user funds from being stuck

        // Event lock: block emergency withdraw during active event window (from → until)
        if (poolEventLockUntil[pid] > 0) {
            if (
                block.timestamp >= uint256(poolEventLockFrom[pid]) &&
                block.timestamp < uint256(poolEventLockUntil[pid])
            ) revert EventLocked();
        }

        PoolInfo storage pool = poolInfo[pid];
        UserInfo storage user = userInfo[pid][msg.sender];

        // Pool lock: enforce lockDuration even on emergency (prevent lock bypass)
        if (pool.lockDuration > 0 && user.lastDepositTime > 0) {
            uint256 unlockTime = uint256(user.lastDepositTime) + uint256(pool.lockDuration);
            if (block.timestamp < unlockTime) revert StillLocked();
        }

        uint256 prevAmount = user.amount;
        uint256 amount = user.amount;

        user.amount = 0;
        user.rewardDebt = 0;
        user.lastDepositTime = 0;

        // Clear vesting to prevent locked rewards from being stuck forever
        VestingInfo storage v = vestingInfo[pid][msg.sender];
        v.locked = 0;
        v.lastUpdate = 0;

        pool.lpToken.safeTransfer(msg.sender, amount);

        _updateStakerStatsOnWithdraw(pid, msg.sender, prevAmount, 0);
        _notifyLeaderboard(pid, msg.sender, 0);

        emit EmergencyWithdraw(msg.sender, pid, amount);
    }

    /* ---------------------------------------------------------------------- */
    /*                                   Receive                                */
    /* ---------------------------------------------------------------------- */

    receive() external payable {}
}
