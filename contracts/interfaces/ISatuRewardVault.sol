// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title Interface for SatuRewardVault
/// @notice Minimal interface used by SatuMultiStaking to pull rewards from vault.
interface ISatuRewardVault {
    function payReward(address token, address to, uint256 amount) external;
}
