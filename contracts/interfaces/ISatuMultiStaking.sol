// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title Interface for SatuMultiStaking
/// @notice Minimal interface used by external contracts (leaderboard, event rewards, etc.)
interface ISatuMultiStaking {
    /// @notice Returns how many pools exist.
    function poolLength() external view returns (uint256);

    /// @notice View function to see pending rewards for a user.
    /// @param _pid Pool id
    /// @param _user User address
    function pendingReward(
        uint256 _pid,
        address _user
    ) external view returns (uint256);

    /// @notice View top-3 leaderboard for a pool (addresses and their staked amounts).
    /// @param _pid Pool id
    /// @return addrs Array of top-3 staker addresses
    /// @return amounts Array of their current staked amounts
    function getTopStakers(
        uint256 _pid
    )
        external
        view
        returns (address[3] memory addrs, uint256[3] memory amounts);

    /// @notice View staker count for a pool.
    /// @param _pid Pool id
    function getStakerCount(uint256 _pid) external view returns (uint256);

    /// @notice View current stake amount of a user in a pool.
    /// @param _pid Pool id
    /// @param _user User address
    function getUserStake(
        uint256 _pid,
        address _user
    ) external view returns (uint256);
}
