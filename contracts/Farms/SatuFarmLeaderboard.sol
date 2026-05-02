// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title SatuFarmLeaderboard
/// @notice On-chain Top 10 stakers per pool (pid). Updated by SatuMasterChefNative via hook.
/// @dev O(10) update. MasterChef is set once and is the only caller allowed to update rankings.
contract SatuFarmLeaderboard is Ownable {
    uint8 public constant MAX_TOP = 10;

    address public masterChef;
    bool public masterChefSet;

    // pid => top addresses (index 0 = rank 1)
    mapping(uint256 => address[MAX_TOP]) public topAddr;
    mapping(uint256 => uint256[MAX_TOP]) public topAmount;

    event MasterChefSet(address indexed masterChef);
    event TopUpdated(
        uint256 indexed pid,
        address indexed user,
        uint256 newAmount
    );

    error NotMasterChef();
    error ZeroAddress();
    error InvalidN();
    error MasterChefAlreadySet();

    constructor(address initialOwner) Ownable(initialOwner) {
        if (initialOwner == address(0)) revert ZeroAddress();
    }

    /// @notice Set the MasterChef address (one-time).
    function setMasterChef(address _mc) external onlyOwner {
        if (_mc == address(0)) revert ZeroAddress();
        if (masterChefSet) revert MasterChefAlreadySet();

        masterChef = _mc;
        masterChefSet = true;

        emit MasterChefSet(_mc);
    }

    modifier onlyMasterChef() {
        if (!masterChefSet || msg.sender != masterChef) revert NotMasterChef();
        _;
    }

    /// @notice Called by MasterChef after a user's stake amount has changed.
    /// @param pid Pool id
    /// @param user User address
    /// @param newAmount New staked amount for that user in this pid
    function onStakeChanged(
        uint256 pid,
        address user,
        uint256 newAmount
    ) external onlyMasterChef {
        _upsert(pid, user, newAmount);
        emit TopUpdated(pid, user, newAmount);
    }

    /// @notice Returns top N stakers for a pool.
    function getTopStakers(
        uint256 pid,
        uint8 n
    ) external view returns (address[] memory addrs, uint256[] memory amts) {
        if (n == 0 || n > MAX_TOP) revert InvalidN();

        addrs = new address[](n);
        amts = new uint256[](n);

        for (uint256 i = 0; i < n; i++) {
            addrs[i] = topAddr[pid][i];
            amts[i] = topAmount[pid][i];
        }
    }

    /* ---------------------------------------------------------------------- */
    /*                        Internal: O(10) Ranking                          */
    /* ---------------------------------------------------------------------- */

    function _removeIfExists(uint256 pid, address user) internal {
        for (uint256 i = 0; i < MAX_TOP; i++) {
            if (topAddr[pid][i] == user) {
                // shift left
                for (uint256 j = i; j + 1 < MAX_TOP; j++) {
                    topAddr[pid][j] = topAddr[pid][j + 1];
                    topAmount[pid][j] = topAmount[pid][j + 1];
                }
                // clear last slot
                topAddr[pid][MAX_TOP - 1] = address(0);
                topAmount[pid][MAX_TOP - 1] = 0;
                return;
            }
        }
    }

    function _upsert(uint256 pid, address user, uint256 newAmount) internal {
        _removeIfExists(pid, user);

        // If user fully unstaked, do not re-insert.
        if (newAmount == 0) return;

        // Find insert position
        uint256 pos = MAX_TOP;
        for (uint256 i = 0; i < MAX_TOP; i++) {
            if (newAmount > topAmount[pid][i]) {
                pos = i;
                break;
            }
        }

        // Not in top list
        if (pos == MAX_TOP) return;

        // shift right from the end down to pos
        for (uint256 j = MAX_TOP - 1; j > pos; j--) {
            topAddr[pid][j] = topAddr[pid][j - 1];
            topAmount[pid][j] = topAmount[pid][j - 1];
        }

        topAddr[pid][pos] = user;
        topAmount[pid][pos] = newAmount;
    }
}
