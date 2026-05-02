// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {SatuchainCollection} from "../collection/SatuchainCollection.sol";

contract SatuchainCollectionFactory is Ownable {
    error InvalidTreasury();
    error EmptyName();
    error EmptySymbol();

    event CollectionCreated(
        address indexed creator,
        address indexed collection,
        string name,
        string symbol,
        address royaltyReceiver,
        uint96 royaltyFeeNumerator
    );

    address[] private _allCollections;
    mapping(address => address[]) private _collectionsByCreator;

    constructor(address initialOwner) Ownable(initialOwner) {}

    function createCollection(
        string calldata name_,
        string calldata symbol_,
        address royaltyReceiver_,
        uint96 royaltyFeeNumerator_
    ) external returns (address collection) {
        if (bytes(name_).length == 0) revert EmptyName();
        if (bytes(symbol_).length == 0) revert EmptySymbol();

        SatuchainCollection deployed = new SatuchainCollection(
            name_,
            symbol_,
            msg.sender,
            royaltyReceiver_,
            royaltyFeeNumerator_
        );

        collection = address(deployed);

        _allCollections.push(collection);
        _collectionsByCreator[msg.sender].push(collection);

        emit CollectionCreated(
            msg.sender,
            collection,
            name_,
            symbol_,
            royaltyReceiver_,
            royaltyFeeNumerator_
        );
    }

    function allCollectionsLength() external view returns (uint256) {
        return _allCollections.length;
    }

    function getAllCollections() external view returns (address[] memory) {
        return _allCollections;
    }

    function getCollectionsByCreator(address creator) external view returns (address[] memory) {
        return _collectionsByCreator[creator];
    }
}

