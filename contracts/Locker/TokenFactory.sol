// LOKASI FILE : contracts/TokenFactory.sol
// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

/*
|--------------------------------------------------------------------------
|  ███████╗ █████╗ ████████╗██╗   ██╗██████╗ ███████╗██╗  ██╗
|  ██╔════╝██╔══██╗╚══██╔══╝██║   ██║██╔══██╗██╔════╝╚██╗██╔╝
|  ███████╗███████║   ██║   ██║   ██║██║  ██║█████╗   ╚███╔╝
|  ╚════██║██╔══██║   ██║   ██║   ██║██║  ██║██╔══╝   ██╔██╗
|  ███████║██║  ██║   ██║   ╚██████╔╝██████╔╝███████╗██╔╝ ██╗
|  ╚══════╝╚═╝  ╚═╝   ╚═╝    ╚═════╝ ╚═════╝ ╚══════╝╚═╝  ╚═╝
|
|  Satudex Token Generator
|  Built by Satuchain Developer
|  Standard ERC20 Token Factory
|
|  Website   : https://satuchain.com
|  Product   : Satudex Token Generator
|  Network   : Satuchain / EVM Compatible
|  Router    : Uniswap V2 Compatible
|  License   : MIT
|--------------------------------------------------------------------------
*/

import "./StandardToken.sol";

contract TokenFactory {
    uint256 public constant BPS_DENOMINATOR = 10000;

    uint256 public constant DEFAULT_MAX_HOLD_BPS = 200;
    uint256 public constant DEFAULT_MAX_TX_BPS = 200;
    uint256 public constant MAX_ALLOWED_LIMIT_BPS = 10000;

    string public constant PLATFORM_NAME = "Satudex Token Generator";
    string public constant PLATFORM_TAGLINE = "Built by Satuchain Developer";
    string public constant PLATFORM_WEBSITE = "https://satuchain.com";
    string public constant PLATFORM_STANDARD = "Standard ERC20 Token Factory";

    address public owner;
    address public feeReceiver;
    address public router;

    uint256 public creationFee;
    bool public feeEnabled;

    address[] public allTokens;
    mapping(address => address[]) public tokensByCreator;
    mapping(address => bool) public isTokenFromFactory;

    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event FeeReceiverUpdated(address indexed oldReceiver, address indexed newReceiver);
    event RouterUpdated(address indexed oldRouter, address indexed newRouter);
    event CreationFeeUpdated(uint256 oldFee, uint256 newFee);
    event FeeEnabledUpdated(bool oldValue, bool newValue);

    event TokenCreated(
        address indexed creator,
        address indexed token,
        string name,
        string symbol,
        uint8 decimals,
        uint256 totalSupply,
        uint256 maxHoldAmount,
        uint256 maxTxAmount
    );

    event FeesWithdrawn(address indexed to, uint256 amount);

    modifier onlyOwner() {
        require(msg.sender == owner, "Not owner");
        _;
    }

    constructor(address feeReceiver_, address router_) {
        require(feeReceiver_ != address(0), "Invalid fee receiver");
        require(router_ != address(0), "Invalid router");

        owner = msg.sender;
        feeReceiver = feeReceiver_;
        router = router_;
        creationFee = 1000 ether;
        feeEnabled = true;

        emit OwnershipTransferred(address(0), msg.sender);
        emit FeeReceiverUpdated(address(0), feeReceiver_);
        emit RouterUpdated(address(0), router_);
        emit CreationFeeUpdated(0, creationFee);
        emit FeeEnabledUpdated(false, true);
    }

    function allTokensLength() external view returns (uint256) {
        return allTokens.length;
    }

    function getTokensByCreator(address creator) external view returns (address[] memory) {
        return tokensByCreator[creator];
    }

    function platformBranding()
        external
        pure
        returns (
            string memory platformName,
            string memory platformTagline,
            string memory platformWebsite,
            string memory platformStandard
        )
    {
        return (
            PLATFORM_NAME,
            PLATFORM_TAGLINE,
            PLATFORM_WEBSITE,
            PLATFORM_STANDARD
        );
    }

    function limitDefaults()
        external
        pure
        returns (
            uint256 defaultMaxHoldBps,
            uint256 defaultMaxTxBps,
            uint256 maxAllowedLimitBps,
            uint256 denominator
        )
    {
        return (
            DEFAULT_MAX_HOLD_BPS,
            DEFAULT_MAX_TX_BPS,
            MAX_ALLOWED_LIMIT_BPS,
            BPS_DENOMINATOR
        );
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "Invalid owner");

        address oldOwner = owner;
        owner = newOwner;

        emit OwnershipTransferred(oldOwner, newOwner);
    }

    function setFeeReceiver(address newReceiver) external onlyOwner {
        require(newReceiver != address(0), "Invalid receiver");

        address oldReceiver = feeReceiver;
        feeReceiver = newReceiver;

        emit FeeReceiverUpdated(oldReceiver, newReceiver);
    }

    function setRouter(address newRouter) external onlyOwner {
        require(newRouter != address(0), "Invalid router");

        address oldRouter = router;
        router = newRouter;

        emit RouterUpdated(oldRouter, newRouter);
    }

    function setCreationFee(uint256 newFee) external onlyOwner {
        uint256 oldFee = creationFee;
        creationFee = newFee;

        emit CreationFeeUpdated(oldFee, newFee);
    }

    function setFeeEnabled(bool enabled) external onlyOwner {
        bool oldValue = feeEnabled;
        feeEnabled = enabled;

        emit FeeEnabledUpdated(oldValue, enabled);
    }

    function withdrawFees() external onlyOwner {
        uint256 amount = address(this).balance;
        require(amount > 0, "No fees");

        (bool success, ) = payable(feeReceiver).call{value: amount}("");
        require(success, "Withdraw failed");

        emit FeesWithdrawn(feeReceiver, amount);
    }

    function createStandardTokenWithDefaults(
        string calldata name_,
        string calldata symbol_,
        uint8 decimals_,
        uint256 totalSupply_
    ) external payable returns (address tokenAddress) {
        return _createStandardToken(
            name_,
            symbol_,
            decimals_,
            totalSupply_,
            DEFAULT_MAX_HOLD_BPS,
            DEFAULT_MAX_TX_BPS
        );
    }

    function createStandardToken(
        string calldata name_,
        string calldata symbol_,
        uint8 decimals_,
        uint256 totalSupply_,
        uint256 maxHoldBps_,
        uint256 maxTxBps_
    ) external payable returns (address tokenAddress) {
        return _createStandardToken(
            name_,
            symbol_,
            decimals_,
            totalSupply_,
            maxHoldBps_,
            maxTxBps_
        );
    }

    function _createStandardToken(
        string calldata name_,
        string calldata symbol_,
        uint8 decimals_,
        uint256 totalSupply_,
        uint256 maxHoldBps_,
        uint256 maxTxBps_
    ) internal returns (address tokenAddress) {
        _validateCreateInput(
            name_,
            symbol_,
            totalSupply_,
            maxHoldBps_,
            maxTxBps_
        );

        uint256 maxHoldAmount_ = _amountFromBps(totalSupply_, maxHoldBps_);
        uint256 maxTxAmount_ = _amountFromBps(totalSupply_, maxTxBps_);

        StandardToken token = new StandardToken(
            name_,
            symbol_,
            decimals_,
            totalSupply_,
            msg.sender,
            router,
            maxHoldAmount_,
            maxTxAmount_
        );

        tokenAddress = address(token);

        allTokens.push(tokenAddress);
        tokensByCreator[msg.sender].push(tokenAddress);
        isTokenFromFactory[tokenAddress] = true;

        emit TokenCreated(
            msg.sender,
            tokenAddress,
            name_,
            symbol_,
            decimals_,
            totalSupply_,
            maxHoldAmount_,
            maxTxAmount_
        );
    }

    function _validateCreateInput(
        string calldata name_,
        string calldata symbol_,
        uint256 totalSupply_,
        uint256 maxHoldBps_,
        uint256 maxTxBps_
    ) internal view {
        if (feeEnabled) {
            require(msg.value == creationFee, "Invalid creation fee");
        } else {
            require(msg.value == 0, "Fee disabled");
        }

        require(bytes(name_).length > 0, "Invalid name");
        require(bytes(symbol_).length > 0, "Invalid symbol");
        require(totalSupply_ > 0, "Invalid supply");

        require(maxHoldBps_ > 0, "Max hold disabled");
        require(maxTxBps_ > 0, "Max tx disabled");

        require(maxHoldBps_ <= MAX_ALLOWED_LIMIT_BPS, "Max hold too high");
        require(maxTxBps_ <= MAX_ALLOWED_LIMIT_BPS, "Max tx too high");
    }

    function _amountFromBps(uint256 totalSupply_, uint256 bps_) internal pure returns (uint256) {
        return (totalSupply_ * bps_) / BPS_DENOMINATOR;
    }

    receive() external payable {}
}