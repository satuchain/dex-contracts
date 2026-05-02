// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    SafeERC20
} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title SatuRewardVault
 * @notice Reward vault used by SatuMultiStaking (or any staking contract).
 *
 * Security hardening:
 *  - setStakingContract() is ONE-TIME ONLY (cannot be changed after first set)
 *  - rescue() cannot drain reserved rewards (reservedAmount per token)
 *  - payReward() increments analytics, reserved is managed by owner via markReserved/unmarkReserved
 */
contract SatuRewardVault is Ownable {
    using SafeERC20 for IERC20;

    /// @notice The only address allowed to call `payReward()`.
    address public stakingContract;
    bool public stakingContractSet;

    /// @notice Authorized factory contract (can refund rejected pools).
    address public stakingFactory;

    /// @notice Reserved balance per token (rewards owed to stakers, cannot be rescued).
    mapping(address => uint256) public reservedAmount;

    event StakingContractUpdated(address indexed staking);
    event RewardFunded(address indexed token, address indexed from, uint256 amount);
    event RewardPaid(address indexed token, address indexed to, uint256 amount);
    event Rescue(address indexed token, address indexed to, uint256 amount);
    event ReservedUpdated(address indexed token, uint256 amount);

    error NotStaking();
    error NotFactoryOrStaking();
    error ZeroAddress();
    error AmountZero();
    error InsufficientBalance();
    error StakingAlreadySet();
    error RescueExceedsUnreserved();

    modifier onlyStaking() {
        if (msg.sender != stakingContract) revert NotStaking();
        _;
    }

    constructor(address initialOwner) Ownable(initialOwner) {}

    /// @notice Set staking contract (ONE-TIME ONLY for security).
    function setStakingContract(address _staking) external onlyOwner {
        if (_staking == address(0)) revert ZeroAddress();
        if (stakingContractSet) revert StakingAlreadySet(); // C28 FIX: one-time only

        stakingContract = _staking;
        stakingContractSet = true;
        emit StakingContractUpdated(_staking);
    }

    /// @notice Fund vault with reward token. Owner must approve first.
    function fund(address token, uint256 amount) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        if (amount == 0) revert AmountZero();

        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        emit RewardFunded(token, msg.sender, amount);
    }

    /// @notice Anyone can fund the vault (creators depositing rewards).
    function fundFrom(address token, uint256 amount) external {
        if (token == address(0)) revert ZeroAddress();
        if (amount == 0) revert AmountZero();

        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        emit RewardFunded(token, msg.sender, amount);
    }

    /// @notice Set factory address (can refund rejected pool rewards).
    function setStakingFactory(address _factory) external onlyOwner {
        if (_factory == address(0)) revert ZeroAddress();
        stakingFactory = _factory;
    }

    modifier onlyFactoryOrStaking() {
        if (msg.sender != stakingFactory && msg.sender != stakingContract && msg.sender != owner())
            revert NotFactoryOrStaking();
        _;
    }

    /// @notice Mark reward as reserved. Callable by staking, factory, or owner.
    function markReserved(address token, uint256 amount) external onlyFactoryOrStaking {
        if (token == address(0)) revert ZeroAddress();

        reservedAmount[token] += amount;
        emit ReservedUpdated(token, reservedAmount[token]);
    }

    function unmarkReserved(address token, uint256 amount) external onlyFactoryOrStaking {
        if (token == address(0)) revert ZeroAddress();
        if (amount > reservedAmount[token]) amount = reservedAmount[token];

        reservedAmount[token] -= amount;
        emit ReservedUpdated(token, reservedAmount[token]);
    }

    /// @notice Factory-only: atomic refund of rejected pool reward to creator.
    ///         Unmarks reserved + transfers in single call.
    function refundReward(
        address token,
        address to,
        uint256 amount
    ) external {
        if (msg.sender != stakingFactory) revert NotFactoryOrStaking();
        if (token == address(0) || to == address(0)) revert ZeroAddress();
        if (amount == 0) revert AmountZero();

        // Unmark reserved
        uint256 res = reservedAmount[token];
        if (amount > res) revert InsufficientBalance();
        reservedAmount[token] = res - amount;
        emit ReservedUpdated(token, reservedAmount[token]);

        // Transfer to creator
        IERC20(token).safeTransfer(to, amount);
        emit RewardPaid(token, to, amount);
    }

    /// @notice Pay reward to user. Only callable by staking contract. STRICT.
    function payReward(
        address token,
        address to,
        uint256 amount
    ) external onlyStaking {
        if (token == address(0)) revert ZeroAddress();
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert AmountZero();

        uint256 bal = IERC20(token).balanceOf(address(this));
        if (bal < amount) revert InsufficientBalance();

        // Decrement reserved (if reserved was marked)
        uint256 res = reservedAmount[token];
        if (res >= amount) {
            reservedAmount[token] = res - amount;
            emit ReservedUpdated(token, reservedAmount[token]);
        } else if (res > 0) {
            reservedAmount[token] = 0;
            emit ReservedUpdated(token, 0);
        }

        IERC20(token).safeTransfer(to, amount);
        emit RewardPaid(token, to, amount);
    }

    /// @notice Rescue unreserved tokens. Cannot drain reserved rewards.
    function rescue(
        address token,
        address to,
        uint256 amount
    ) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        if (to == address(0)) revert ZeroAddress();

        uint256 bal = IERC20(token).balanceOf(address(this));
        uint256 reserved = reservedAmount[token];

        // C27 FIX: cannot rescue reserved rewards
        uint256 available = bal > reserved ? bal - reserved : 0;
        if (amount > available) revert RescueExceedsUnreserved();

        IERC20(token).safeTransfer(to, amount);
        emit Rescue(token, to, amount);
    }

    /// @notice View: how much token is actually free to rescue.
    function rescuable(address token) external view returns (uint256) {
        uint256 bal = IERC20(token).balanceOf(address(this));
        uint256 reserved = reservedAmount[token];
        return bal > reserved ? bal - reserved : 0;
    }
}
