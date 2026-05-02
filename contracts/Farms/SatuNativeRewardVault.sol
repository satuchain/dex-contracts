// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {
    ReentrancyGuard
} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title SatuNativeRewardVault
/// @notice Native reward vault for SATU Testnet (tSTU). MasterChef/Farm pulls rewards from here.
/// @dev This vault distributes **native coin** (tSTU). For WSTU (ERC20) rewards, use an ERC20 vault.
contract SatuNativeRewardVault is Ownable, ReentrancyGuard {
    /* ---------------------------------------------------------------------- */
    /*                                  Storage                               */
    /* ---------------------------------------------------------------------- */

    /// @notice MasterChef/Farm contract allowed to call distributeReward().
    address public masterChef;
    bool public masterChefSet;

    /// @notice Emergency pause flag (blocks reward distribution when true).
    bool public emergencyPause;

    /// @notice Total native (tSTU) distributed by this vault.
    uint256 public totalDistributed;
    mapping(address => uint256) public rewardSentToUser;

    /// @notice Total native (tSTU) received by this vault.
    uint256 public totalReceived;
    mapping(address => uint256) public totalFundedBy;

    /* ---------------------------------------------------------------------- */
    /*                                   Events                               */
    /* ---------------------------------------------------------------------- */

    event MasterChefSet(address indexed masterChef);

    /// @dev requestedAmount = amount requested by MasterChef
    ///      sentAmount      = actual amount sent (clamped by vault balance)
    event RewardDistributed(
        address indexed to,
        uint256 requestedAmount,
        uint256 sentAmount
    );

    event EmergencyPauseSet(bool status);
    event EmergencyWithdraw(address indexed to, uint256 amount);
    event Funded(address indexed from, uint256 amount);

    /* ---------------------------------------------------------------------- */
    /*                                   Errors                               */
    /* ---------------------------------------------------------------------- */

    error NotMasterChef();
    error MasterChefAlreadySet();
    error VaultIsPaused();
    error VaultNotPaused();
    error ZeroAddress();
    error NativeTransferFailed();
    error ZeroValue();

    /* ---------------------------------------------------------------------- */
    /*                                 Constructor                            */
    /* ---------------------------------------------------------------------- */

    constructor(address initialOwner) Ownable(initialOwner) {
        if (initialOwner == address(0)) revert ZeroAddress();
    }

    /* ---------------------------------------------------------------------- */
    /*                                 Modifiers                              */
    /* ---------------------------------------------------------------------- */

    modifier onlyMasterChef() {
        if (!masterChefSet || msg.sender != masterChef) revert NotMasterChef();
        _;
    }

    modifier whenNotPaused() {
        if (emergencyPause) revert VaultIsPaused();
        _;
    }

    /* ---------------------------------------------------------------------- */
    /*                               Internal                                 */
    /* ---------------------------------------------------------------------- */

    function _safeSendNative(address to, uint256 amount) internal {
        if (amount == 0) return;
        (bool ok, ) = payable(to).call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
    }

    function _recordFunding(address from, uint256 amount) internal {
        totalReceived += amount;
        totalFundedBy[from] += amount;
        emit Funded(from, amount);
    }

    /* ---------------------------------------------------------------------- */
    /*                          Admin: set MasterChef                          */
    /* ---------------------------------------------------------------------- */

    /// @notice Sets the MasterChef/Farm address (one-time only).
    function setMasterChef(address _masterChef) external onlyOwner {
        if (masterChefSet) revert MasterChefAlreadySet();
        if (_masterChef == address(0)) revert ZeroAddress();

        masterChef = _masterChef;
        masterChefSet = true;

        emit MasterChefSet(_masterChef);
    }

    /* ---------------------------------------------------------------------- */
    /*                                  Funding                               */
    /* ---------------------------------------------------------------------- */

    /// @notice Funds the vault with native SATU Testnet coin (tSTU).
    function fund() external payable nonReentrant {
        if (msg.value == 0) revert ZeroValue();
        _recordFunding(msg.sender, msg.value);
    }

    /* ---------------------------------------------------------------------- */
    /*                           Reward Distribution                           */
    /* ---------------------------------------------------------------------- */

    /// @notice Called by MasterChef to distribute native rewards (tSTU) to a user.
    function distributeReward(
        address to,
        uint256 amount
    ) external onlyMasterChef whenNotPaused nonReentrant returns (uint256 sendAmount) {
        if (to == address(0)) revert ZeroAddress();

        if (amount == 0) {
            emit RewardDistributed(to, 0, 0);
            return 0;
        }

        uint256 bal = address(this).balance;
        if (bal == 0) {
            emit RewardDistributed(to, amount, 0);
            return 0;
        }

        sendAmount = amount > bal ? bal : amount;

        _safeSendNative(to, sendAmount);

        totalDistributed += sendAmount;
        rewardSentToUser[to] += sendAmount;

        emit RewardDistributed(to, amount, sendAmount);
    }

    /* ---------------------------------------------------------------------- */
    /*                           Emergency Controls                            */
    /* ---------------------------------------------------------------------- */

    /// @notice Enables/disables emergency pause (blocks distribution when enabled).
    function setEmergencyPause(bool paused) external onlyOwner {
        emergencyPause = paused;
        emit EmergencyPauseSet(paused);
    }

    /// @notice Emergency native withdrawal (only when paused).
    function emergencyWithdrawNative(
        address to,
        uint256 amount
    ) external onlyOwner nonReentrant {
        if (!emergencyPause) revert VaultNotPaused();
        if (to == address(0)) revert ZeroAddress();

        uint256 bal = address(this).balance;
        if (bal == 0) {
            emit EmergencyWithdraw(to, 0);
            return;
        }

        uint256 sendAmount = amount > bal ? bal : amount;

        _safeSendNative(to, sendAmount);
        emit EmergencyWithdraw(to, sendAmount);
    }

    /* ---------------------------------------------------------------------- */
    /*                                   Views                                */
    /* ---------------------------------------------------------------------- */

    function vaultBalance() external view returns (uint256) {
        return address(this).balance;
    }

    function userStats(
        address user
    ) external view returns (uint256 funded, uint256 rewarded) {
        funded = totalFundedBy[user];
        rewarded = rewardSentToUser[user];
    }

    /// @notice Quick helper for UI.
    function status()
        external
        view
        returns (
            bool _masterChefSet,
            address _masterChef,
            bool _paused,
            uint256 _vaultBal
        )
    {
        _masterChefSet = masterChefSet;
        _masterChef = masterChef;
        _paused = emergencyPause;
        _vaultBal = address(this).balance;
    }

    /* ---------------------------------------------------------------------- */
    /*                                  Receive                               */
    /* ---------------------------------------------------------------------- */

    receive() external payable {
        if (msg.value == 0) return;
        _recordFunding(msg.sender, msg.value);
    }
}
