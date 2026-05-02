// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title Multicall3 (compatible with widely used Multicall3 deployments)
/// @notice Aggregate multiple calls in a single RPC call.
/// @dev Minimal, single-file implementation (no imports).
contract Multicall3 {
    struct Call {
        address target;
        bytes callData;
    }

    struct Call3 {
        address target;
        bool allowFailure;
        bytes callData;
    }

    struct Call3Value {
        address target;
        bool allowFailure;
        uint256 value;
        bytes callData;
    }

    struct Result {
        bool success;
        bytes returnData;
    }

    error CallFailed(uint256 index, address target, bytes reason);
    error ValueMismatch(uint256 expected, uint256 actual);

    /// @notice Returns the block hash for given block number.
    function getBlockHash(
        uint256 blockNumber
    ) external view returns (bytes32 blockHash) {
        blockHash = blockhash(blockNumber);
    }

    /// @notice Returns current block number.
    function getBlockNumber() external view returns (uint256 blockNumber) {
        blockNumber = block.number;
    }

    /// @notice Returns current block timestamp.
    function getCurrentBlockTimestamp()
        external
        view
        returns (uint256 timestamp)
    {
        timestamp = block.timestamp;
    }

    /// @notice Returns ETH (tSTU) balance for an address.
    function getEthBalance(
        address addr
    ) external view returns (uint256 balance) {
        balance = addr.balance;
    }

    /// @notice Returns the chain id.
    function getChainId() external view returns (uint256 chainId) {
        chainId = block.chainid;
    }

    /// @notice Aggregates calls and reverts if any fails.
    function aggregate(
        Call[] calldata calls
    )
        external
        payable
        returns (uint256 blockNumber, bytes[] memory returnData)
    {
        blockNumber = block.number;
        uint256 len = calls.length;
        returnData = new bytes[](len);

        for (uint256 i = 0; i < len; i++) {
            (bool ok, bytes memory ret) = calls[i].target.call(
                calls[i].callData
            );
            if (!ok) revert CallFailed(i, calls[i].target, ret);
            returnData[i] = ret;
        }
    }

    /// @notice Aggregates calls with per-call allowFailure.
    function aggregate3(
        Call3[] calldata calls
    ) external payable returns (Result[] memory returnData) {
        uint256 len = calls.length;
        returnData = new Result[](len);

        for (uint256 i = 0; i < len; i++) {
            (bool ok, bytes memory ret) = calls[i].target.call(
                calls[i].callData
            );
            if (!ok && !calls[i].allowFailure)
                revert CallFailed(i, calls[i].target, ret);
            returnData[i] = Result(ok, ret);
        }
    }

    /// @notice Aggregates calls with ETH value attached per-call.
    function aggregate3Value(
        Call3Value[] calldata calls
    ) external payable returns (Result[] memory returnData) {
        uint256 len = calls.length;
        returnData = new Result[](len);

        uint256 totalValue;
        for (uint256 i = 0; i < len; i++) {
            totalValue += calls[i].value;
        }
        if (totalValue != msg.value)
            revert ValueMismatch(totalValue, msg.value);

        for (uint256 i = 0; i < len; i++) {
            (bool ok, bytes memory ret) = calls[i].target.call{
                value: calls[i].value
            }(calls[i].callData);
            if (!ok && !calls[i].allowFailure)
                revert CallFailed(i, calls[i].target, ret);
            returnData[i] = Result(ok, ret);
        }
    }

    receive() external payable {}
}
