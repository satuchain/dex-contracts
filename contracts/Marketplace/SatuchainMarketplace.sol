// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC2981} from "@openzeppelin/contracts/interfaces/IERC2981.sol";
import {ERC165Checker} from "@openzeppelin/contracts/utils/introspection/ERC165Checker.sol";

contract SatuchainMarketplace is Ownable, ReentrancyGuard, Pausable {
    using Address for address payable;

    error InvalidTreasury();
    error InvalidFee();
    error InvalidPrice();
    error ListingNotActive();
    error ListingAlreadyActive();
    error NotTokenOwner();
    error NotSeller();
    error InvalidBuyer();
    error IncorrectPayment();
    error ListingExpired();
    error InvalidExpiry();
    error TransferNotApproved();
    error RoyaltyExceedsSalePrice();

    uint96 public constant MAX_MARKETPLACE_FEE_BPS = 1_000;
    bytes4 private constant _INTERFACE_ID_ERC2981 = 0x2a55205a;

    struct Listing {
        address seller;
        uint256 price;
        uint64 expiresAt;
        bool active;
    }

    address public treasury;
    uint96 public marketplaceFeeBps;

    mapping(address nft => mapping(uint256 tokenId => Listing)) private _listings;

    event ListingCreated(
        address indexed nft,
        uint256 indexed tokenId,
        address indexed seller,
        uint256 price,
        uint64 expiresAt
    );

    event ListingCancelled(
        address indexed nft,
        uint256 indexed tokenId,
        address indexed seller
    );

    event ItemSold(
        address indexed nft,
        uint256 indexed tokenId,
        address indexed buyer,
        address seller,
        uint256 salePrice,
        uint256 marketplaceFee,
        address royaltyReceiver,
        uint256 royaltyAmount
    );

    event TreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);
    event MarketplaceFeeUpdated(uint96 oldFeeBps, uint96 newFeeBps);

    constructor(address initialOwner, address treasury_, uint96 marketplaceFeeBps_)
        Ownable(initialOwner)
    {
        if (treasury_ == address(0)) revert InvalidTreasury();
        if (marketplaceFeeBps_ > MAX_MARKETPLACE_FEE_BPS) revert InvalidFee();

        treasury = treasury_;
        marketplaceFeeBps = marketplaceFeeBps_;
    }

    function createListing(address nft, uint256 tokenId, uint256 price, uint64 expiresAt)
        external
        whenNotPaused
    {
        if (price == 0) revert InvalidPrice();
        if (expiresAt != 0 && expiresAt <= block.timestamp) revert InvalidExpiry();

        IERC721 token = IERC721(nft);
        address ownerOfToken = token.ownerOf(tokenId);

        if (ownerOfToken != msg.sender) revert NotTokenOwner();

        Listing storage current = _listings[nft][tokenId];
        if (current.active) revert ListingAlreadyActive();

        if (!_isMarketplaceApproved(token, tokenId)) revert TransferNotApproved();

        _listings[nft][tokenId] = Listing({
            seller: msg.sender,
            price: price,
            expiresAt: expiresAt,
            active: true
        });

        emit ListingCreated(nft, tokenId, msg.sender, price, expiresAt);
    }

    function cancelListing(address nft, uint256 tokenId) external {
        Listing memory listing = _listings[nft][tokenId];
        if (!listing.active) revert ListingNotActive();
        if (listing.seller != msg.sender) revert NotSeller();

        delete _listings[nft][tokenId];

        emit ListingCancelled(nft, tokenId, msg.sender);
    }

    function buy(address nft, uint256 tokenId) external payable nonReentrant whenNotPaused {
        if (msg.sender == address(0)) revert InvalidBuyer();

        Listing memory listing = _listings[nft][tokenId];
        if (!listing.active) revert ListingNotActive();
        if (listing.expiresAt != 0 && block.timestamp > listing.expiresAt) revert ListingExpired();
        if (msg.value != listing.price) revert IncorrectPayment();

        IERC721 token = IERC721(nft);
        address currentOwner = token.ownerOf(tokenId);

        if (currentOwner != listing.seller) revert NotTokenOwner();
        if (!_isMarketplaceApproved(token, tokenId)) revert TransferNotApproved();

        delete _listings[nft][tokenId];

        token.safeTransferFrom(listing.seller, msg.sender, tokenId);

        (address royaltyReceiver, uint256 royaltyAmount) = _getRoyaltyInfo(nft, tokenId, listing.price);
        uint256 marketplaceFee = (listing.price * marketplaceFeeBps) / 10_000;

        if (marketplaceFee + royaltyAmount > listing.price) revert RoyaltyExceedsSalePrice();

        uint256 sellerProceeds = listing.price - marketplaceFee - royaltyAmount;

        if (marketplaceFee > 0) {
            payable(treasury).sendValue(marketplaceFee);
        }

        if (royaltyAmount > 0 && royaltyReceiver != address(0)) {
            payable(royaltyReceiver).sendValue(royaltyAmount);
        }

        payable(listing.seller).sendValue(sellerProceeds);

        emit ItemSold(
            nft,
            tokenId,
            msg.sender,
            listing.seller,
            listing.price,
            marketplaceFee,
            royaltyReceiver,
            royaltyAmount
        );
    }

    function setTreasury(address newTreasury) external onlyOwner {
        if (newTreasury == address(0)) revert InvalidTreasury();

        address oldTreasury = treasury;
        treasury = newTreasury;

        emit TreasuryUpdated(oldTreasury, newTreasury);
    }

    function setMarketplaceFeeBps(uint96 newFeeBps) external onlyOwner {
        if (newFeeBps > MAX_MARKETPLACE_FEE_BPS) revert InvalidFee();

        uint96 oldFeeBps = marketplaceFeeBps;
        marketplaceFeeBps = newFeeBps;

        emit MarketplaceFeeUpdated(oldFeeBps, newFeeBps);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function getListing(address nft, uint256 tokenId) external view returns (Listing memory) {
        return _listings[nft][tokenId];
    }

    function isListed(address nft, uint256 tokenId) external view returns (bool) {
        return _listings[nft][tokenId].active;
    }

    function _isMarketplaceApproved(IERC721 token, uint256 tokenId) internal view returns (bool) {
        return (
            token.getApproved(tokenId) == address(this) ||
            token.isApprovedForAll(token.ownerOf(tokenId), address(this))
        );
    }

    function _getRoyaltyInfo(address nft, uint256 tokenId, uint256 salePrice)
        internal
        view
        returns (address receiver, uint256 royaltyAmount)
    {
        if (!ERC165Checker.supportsInterface(nft, _INTERFACE_ID_ERC2981)) {
            return (address(0), 0);
        }

        try IERC2981(nft).royaltyInfo(tokenId, salePrice) returns (address r, uint256 amount) {
            return (r, amount);
        } catch {
            return (address(0), 0);
        }
    }
}