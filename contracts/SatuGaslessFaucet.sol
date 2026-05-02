// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";

/// @title SatuGaslessFaucet
/// @notice Native tSTU faucet with per-address cooldown.
/// Supports gasless mode via a relayer/owner calling `claimFor`.
contract SatuGaslessFaucet is Ownable, ReentrancyGuard, Pausable {
    /// @notice Amount of native token sent on each successful claim (wei).
    uint256 public amountPerClaim;

    /// @notice Hard cap for amountPerClaim to prevent accidental huge payout (wei).
    uint256 public maxAmountPerClaim;

    /// @notice Cooldown duration in seconds between two claims from the same address.
    uint256 public cooldown;

    /// @notice Last claim timestamp per user (unix seconds).
    mapping(address => uint256) public lastClaim;

    event Claimed(address indexed user, uint256 amount);
    event AmountPerClaimUpdated(uint256 oldAmount, uint256 newAmount);
    event MaxAmountPerClaimUpdated(uint256 oldMax, uint256 newMax);
    event CooldownUpdated(uint256 oldCooldown, uint256 newCooldown);
    event Withdraw(address indexed to, uint256 amount);
    event Funded(address indexed from, uint256 amount);

    error AmountZero();
    error FaucetEmpty(uint256 want, uint256 have);
    error CooldownActive(uint256 nextTimestamp, uint256 remainingSeconds);
    error AmountExceedsMax(uint256 want, uint256 max);
    error ZeroAddress();
    error SendFailed();

    /// @param _amountPerClaim Amount of native token per claim (in wei).
    /// @param _cooldown Cooldown duration in seconds.
    /// @param _maxAmountPerClaim Max allowed amountPerClaim (in wei). (set 1 ether for 1 tSTU)
    constructor(
        uint256 _amountPerClaim,
        uint256 _cooldown,
        uint256 _maxAmountPerClaim
    ) payable Ownable(msg.sender) {
        if (_maxAmountPerClaim == 0) revert AmountZero();
        maxAmountPerClaim = _maxAmountPerClaim;

        cooldown = _cooldown;

        if (_amountPerClaim == 0) revert AmountZero();
        if (_amountPerClaim > maxAmountPerClaim)
            revert AmountExceedsMax(_amountPerClaim, maxAmountPerClaim);
        amountPerClaim = _amountPerClaim;
    }

    /// @notice Current faucet balance (wei).
    function faucetBalance() external view returns (uint256) {
        return address(this).balance;
    }

    /// @notice Returns when a user can claim again and the remaining seconds.
    function nextClaimTime(
        address user
    ) external view returns (uint256 nextTimestamp, uint256 remainingSeconds) {
        uint256 last = lastClaim[user];
        if (last == 0) return (block.timestamp, 0);

        uint256 next = last + cooldown;
        if (next <= block.timestamp) return (next, 0);

        return (next, next - block.timestamp);
    }

    function _claim(address user) internal whenNotPaused nonReentrant {
        if (amountPerClaim == 0) revert AmountZero();
        if (amountPerClaim > maxAmountPerClaim)
            revert AmountExceedsMax(amountPerClaim, maxAmountPerClaim);

        uint256 bal = address(this).balance;
        if (bal < amountPerClaim) revert FaucetEmpty(amountPerClaim, bal);

        uint256 last = lastClaim[user];
        if (last != 0) {
            uint256 next = last + cooldown;
            if (block.timestamp < next)
                revert CooldownActive(next, next - block.timestamp);
        }

        // effects
        lastClaim[user] = block.timestamp;

        // interaction
        (bool ok, ) = payable(user).call{value: amountPerClaim}("");
        if (!ok) revert SendFailed();

        emit Claimed(user, amountPerClaim);
    }

    /// @notice Direct claim. User pays gas themselves.
    function claim() external {
        _claim(msg.sender);
    }

    /// @notice Gasless claim called by a trusted relayer/owner.
    function claimFor(address user) external onlyOwner {
        _claim(user);
    }

    // ===== Admin functions =====

    function setAmountPerClaim(uint256 _newAmount) external onlyOwner {
        if (_newAmount == 0) revert AmountZero();
        if (_newAmount > maxAmountPerClaim)
            revert AmountExceedsMax(_newAmount, maxAmountPerClaim);
        emit AmountPerClaimUpdated(amountPerClaim, _newAmount);
        amountPerClaim = _newAmount;
    }

    function setMaxAmountPerClaim(uint256 _newMax) external onlyOwner {
        if (_newMax == 0) revert AmountZero();
        emit MaxAmountPerClaimUpdated(maxAmountPerClaim, _newMax);
        maxAmountPerClaim = _newMax;

        // optional safety: if current amount now exceeds max, clamp it
        if (amountPerClaim > _newMax) {
            emit AmountPerClaimUpdated(amountPerClaim, _newMax);
            amountPerClaim = _newMax;
        }
    }

    function setCooldown(uint256 _newCooldown) external onlyOwner {
        emit CooldownUpdated(cooldown, _newCooldown);
        cooldown = _newCooldown;
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function withdraw(
        address payable to,
        uint256 amount
    ) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        (bool ok, ) = to.call{value: amount}("");
        if (!ok) revert SendFailed();
        emit Withdraw(to, amount);
    }

    receive() external payable {
        emit Funded(msg.sender, msg.value);
    }

    fallback() external payable {
        emit Funded(msg.sender, msg.value);
    }
}
