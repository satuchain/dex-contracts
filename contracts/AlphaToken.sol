// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * AlphaToken (ALP)
 * - ERC20 18 decimals
 * - Supply: 100,000,000 ALP minted to deployer
 * - Default tax: buy 3% / sell 3% (300 bps)
 * - Tax tokens collected in contract; optional auto-swap to native tSTU via SatuDexRouter02
 * - Tax distribution: native tSTU to receiver wallets (bps sum 10000)
 * - Exemptions: tax + limits; blacklist
 * - Limits: maxTx / maxWallet (optional)
 *
 * IMPORTANT (compatibility):
 * - This uses SatuDexRouter02 function:
 *   swapExactTokensForWSTUSupportingFeeOnTransferTokens(...)
 *   which swaps token -> WSTU, unwraps, and sends native tSTU to `to`.
 */

interface IERC20 {
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function allowance(
        address owner,
        address spender
    ) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(
        address from,
        address to,
        uint256 amount
    ) external returns (bool);

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(
        address indexed owner,
        address indexed spender,
        uint256 value
    );
}

interface ISatuDexFactory {
    function getPair(
        address tokenA,
        address tokenB
    ) external view returns (address pair);
    function createPair(
        address tokenA,
        address tokenB
    ) external returns (address pair);
}

interface ISatuDexRouter02 {
    function factory() external view returns (address);
    function WETH() external view returns (address); // returns WSTU

    function swapExactTokensForWSTUSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;
}

abstract contract Context {
    function _msgSender() internal view virtual returns (address) {
        return msg.sender;
    }
}

contract Ownable is Context {
    address private _owner;
    event OwnershipTransferred(
        address indexed previousOwner,
        address indexed newOwner
    );

    constructor() {
        _transferOwnership(_msgSender());
    }

    modifier onlyOwner() {
        require(owner() == _msgSender(), "Ownable: caller is not the owner");
        _;
    }

    function owner() public view returns (address) {
        return _owner;
    }

    function transferOwnership(address newOwner) public onlyOwner {
        require(newOwner != address(0), "Ownable: new owner is zero");
        _transferOwnership(newOwner);
    }

    function renounceOwnership() external onlyOwner {
        _transferOwnership(address(0));
    }

    function _transferOwnership(address newOwner) internal {
        address oldOwner = _owner;
        _owner = newOwner;
        emit OwnershipTransferred(oldOwner, newOwner);
    }
}

contract ERC20 is Context, IERC20 {
    mapping(address => uint256) internal _balances;
    mapping(address => mapping(address => uint256)) internal _allowances;

    uint256 internal _totalSupply;
    string private _name;
    string private _symbol;

    constructor(string memory name_, string memory symbol_) {
        _name = name_;
        _symbol = symbol_;
    }

    function name() public view returns (string memory) {
        return _name;
    }

    function symbol() public view returns (string memory) {
        return _symbol;
    }

    function decimals() public pure returns (uint8) {
        return 18;
    }

    function totalSupply() public view override returns (uint256) {
        return _totalSupply;
    }

    function balanceOf(address account) public view override returns (uint256) {
        return _balances[account];
    }

    function allowance(
        address owner,
        address spender
    ) public view override returns (uint256) {
        return _allowances[owner][spender];
    }

    function approve(
        address spender,
        uint256 amount
    ) public override returns (bool) {
        _approve(_msgSender(), spender, amount);
        return true;
    }

    function transfer(
        address to,
        uint256 amount
    ) public override returns (bool) {
        _transfer(_msgSender(), to, amount);
        return true;
    }

    function transferFrom(
        address from,
        address to,
        uint256 amount
    ) public override returns (bool) {
        uint256 cur = _allowances[from][_msgSender()];
        require(cur >= amount, "ERC20: transfer exceeds allowance");
        unchecked {
            _approve(from, _msgSender(), cur - amount);
        }
        _transfer(from, to, amount);
        return true;
    }

    function _mint(address to, uint256 amount) internal {
        require(to != address(0), "ERC20: mint to zero");
        _totalSupply += amount;
        _balances[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function _burn(address from, uint256 amount) internal {
        require(from != address(0), "ERC20: burn from zero");
        uint256 bal = _balances[from];
        require(bal >= amount, "ERC20: burn exceeds balance");
        unchecked {
            _balances[from] = bal - amount;
        }
        _totalSupply -= amount;
        emit Transfer(from, address(0), amount);
    }

    function _transfer(
        address from,
        address to,
        uint256 amount
    ) internal virtual {
        require(from != address(0) && to != address(0), "ERC20: zero address");
        uint256 bal = _balances[from];
        require(bal >= amount, "ERC20: transfer exceeds balance");
        unchecked {
            _balances[from] = bal - amount;
        }
        _balances[to] += amount;
        emit Transfer(from, to, amount);
    }

    function _approve(address owner, address spender, uint256 amount) internal {
        require(
            owner != address(0) && spender != address(0),
            "ERC20: zero address"
        );
        _allowances[owner][spender] = amount;
        emit Approval(owner, spender, amount);
    }
}

contract AlphaToken is ERC20, Ownable {
    // ---------------- Tax config ----------------
    struct TaxReceiver {
        address wallet;
        uint16 bps; // out of 10000
    }

    uint16 public buyTaxBps = 300;
    uint16 public sellTaxBps = 300;

    TaxReceiver[] public buyReceivers;
    TaxReceiver[] public sellReceivers;

    mapping(address => bool) public isTaxExempt;
    mapping(address => bool) public isBlacklisted;

    // ---------------- Limits ----------------
    bool public limitsEnabled = true;
    uint256 public maxTxAmount;
    uint256 public maxWalletAmount;
    mapping(address => bool) public isLimitExempt;

    // ---------------- AMM ----------------
    ISatuDexRouter02 public router;
    address public wstu;
    address public pair;
    mapping(address => bool) public isAMMPair;

    // ---------------- Swap ----------------
    bool public swapEnabled = false;
    bool private inSwap = false;
    uint256 public swapThreshold;
    uint256 public swapMax;
    uint256 public lastSwapBlock;
    uint256 public swapCooldownBlocks = 0;

    // ---------------- Events ----------------
    event TaxesUpdated(uint16 buyTaxBps, uint16 sellTaxBps);
    event ReceiversUpdated(bool isBuy, uint256 count);
    event TaxExemptUpdated(address indexed account, bool isExempt);
    event BlacklistUpdated(address indexed account, bool isBlacklisted);

    event LimitsUpdated(
        bool enabled,
        uint256 maxTxAmount,
        uint256 maxWalletAmount
    );
    event LimitExemptUpdated(address indexed account, bool isExempt);

    event RouterUpdated(address indexed router, address indexed wstu);
    event PairUpdated(address indexed pair, bool enabled);

    event SwapConfigUpdated(
        bool enabled,
        uint256 threshold,
        uint256 maxAmount,
        uint256 cooldownBlocks
    );
    event SwapToNative(uint256 tokenIn, uint256 nativeOut);
    event NativeDistributed(uint256 amount, uint256 receivers);

    modifier lockTheSwap() {
        inSwap = true;
        _;
        inSwap = false;
    }

    constructor() ERC20("Alpha Token", "ALP") {
        uint256 supply = 100_000_000 * 1e18;
        _mint(_msgSender(), supply);

        // default limits
        maxTxAmount = supply / 100; // 1%
        maxWalletAmount = supply / 50; // 2%

        // default exemptions
        isTaxExempt[_msgSender()] = true;
        isTaxExempt[address(this)] = true;

        isLimitExempt[_msgSender()] = true;
        isLimitExempt[address(this)] = true;

        // default receivers: 100% to deployer
        buyReceivers.push(TaxReceiver({wallet: _msgSender(), bps: 10000}));
        sellReceivers.push(TaxReceiver({wallet: _msgSender(), bps: 10000}));

        // default swap thresholds (off)
        swapThreshold = supply / 10_000; // 0.01%
        swapMax = supply / 1_000; // 0.1%
    }

    // ---------------- Burn ----------------
    function burn(uint256 amount) external {
        _burn(_msgSender(), amount);
    }

    function burnFrom(address from, uint256 amount) external {
        uint256 cur = allowance(from, _msgSender());
        require(cur >= amount, "burnFrom: exceeds allowance");
        unchecked {
            _approve(from, _msgSender(), cur - amount);
        }
        _burn(from, amount);
    }

    // ---------------- Admin writes: Tax ----------------
    function setTaxes(
        uint16 _buyTaxBps,
        uint16 _sellTaxBps
    ) external onlyOwner {
        require(_buyTaxBps <= 2000 && _sellTaxBps <= 2000, "tax too high");
        buyTaxBps = _buyTaxBps;
        sellTaxBps = _sellTaxBps;
        emit TaxesUpdated(buyTaxBps, sellTaxBps);
    }

    function setBuyReceivers(
        address[] calldata wallets,
        uint16[] calldata bps
    ) external onlyOwner {
        _setReceivers(true, wallets, bps);
    }

    function setSellReceivers(
        address[] calldata wallets,
        uint16[] calldata bps
    ) external onlyOwner {
        _setReceivers(false, wallets, bps);
    }

    function _setReceivers(
        bool isBuy,
        address[] calldata wallets,
        uint16[] calldata bps
    ) internal {
        require(wallets.length == bps.length, "len mismatch");
        require(wallets.length > 0, "no receivers");
        require(wallets.length <= 10, "too many receivers");
        uint256 sum;
        for (uint256 i = 0; i < wallets.length; i++) {
            require(wallets[i] != address(0), "zero wallet");
            sum += bps[i];
        }
        require(sum == 10000, "bps must sum 10000");

        if (isBuy) {
            delete buyReceivers;
            for (uint256 i = 0; i < wallets.length; i++)
                buyReceivers.push(TaxReceiver(wallets[i], bps[i]));
            emit ReceiversUpdated(true, wallets.length);
        } else {
            delete sellReceivers;
            for (uint256 i = 0; i < wallets.length; i++)
                sellReceivers.push(TaxReceiver(wallets[i], bps[i]));
            emit ReceiversUpdated(false, wallets.length);
        }
    }

    function setTaxExempt(address account, bool exempt) external onlyOwner {
        isTaxExempt[account] = exempt;
        emit TaxExemptUpdated(account, exempt);
    }

    function setBlacklist(
        address account,
        bool blacklisted
    ) external onlyOwner {
        isBlacklisted[account] = blacklisted;
        emit BlacklistUpdated(account, blacklisted);
    }

    // ---------------- Admin writes: Limits ----------------
    function setLimits(
        bool enabled,
        uint256 _maxTxAmount,
        uint256 _maxWalletAmount
    ) external onlyOwner {
        limitsEnabled = enabled;
        maxTxAmount = _maxTxAmount;
        maxWalletAmount = _maxWalletAmount;
        emit LimitsUpdated(enabled, _maxTxAmount, _maxWalletAmount);
    }

    function setLimitExempt(address account, bool exempt) external onlyOwner {
        isLimitExempt[account] = exempt;
        emit LimitExemptUpdated(account, exempt);
    }

    // ---------------- Admin writes: Router / Pair / Swap ----------------
    function setRouter(address router_) public onlyOwner {
        require(router_ != address(0), "router zero");
        router = ISatuDexRouter02(router_);
        wstu = router.WETH();
        emit RouterUpdated(router_, wstu);
    }

    function setRouterAndCreatePair(address router_) external onlyOwner {
        setRouter(router_);
        address f = router.factory();
        address p = ISatuDexFactory(f).getPair(address(this), wstu);
        if (p == address(0)) {
            p = ISatuDexFactory(f).createPair(address(this), wstu);
        }
        pair = p;
        isAMMPair[p] = true;
        emit PairUpdated(p, true);
    }

    function setPair(address pair_, bool amm) external onlyOwner {
        require(pair_ != address(0), "pair zero");
        pair = pair_;
        isAMMPair[pair_] = amm;
        emit PairUpdated(pair_, amm);
    }

    function setSwapConfig(
        bool enabled,
        uint256 threshold,
        uint256 maxAmount,
        uint256 cooldownBlocks
    ) external onlyOwner {
        swapEnabled = enabled;
        swapThreshold = threshold;
        swapMax = maxAmount;
        swapCooldownBlocks = cooldownBlocks;
        emit SwapConfigUpdated(enabled, threshold, maxAmount, cooldownBlocks);
    }

    function manualSwapAndDistribute(uint256 tokenAmount) external onlyOwner {
        require(address(router) != address(0), "router not set");
        _swapTokensForNativeAndDistribute(tokenAmount);
    }

    function rescueERC20(
        address token,
        uint256 amount,
        address to
    ) external onlyOwner {
        require(to != address(0), "to zero");
        require(token != address(this), "no");
        (bool ok, bytes memory data) = token.call(
            abi.encodeWithSignature("transfer(address,uint256)", to, amount)
        );
        require(
            ok && (data.length == 0 || abi.decode(data, (bool))),
            "rescue failed"
        );
    }

    function rescueNative(uint256 amount, address to) external onlyOwner {
        require(to != address(0), "to zero");
        (bool ok, ) = to.call{value: amount}("");
        require(ok, "native rescue failed");
    }

    receive() external payable {}

    // ---------------- Transfer override (tax logic) ----------------
    function _transfer(
        address from,
        address to,
        uint256 amount
    ) internal override {
        require(!isBlacklisted[from] && !isBlacklisted[to], "blacklisted");
        if (amount == 0) {
            super._transfer(from, to, 0);
            return;
        }

        // limits
        if (limitsEnabled && !inSwap) {
            if (!isLimitExempt[from] && !isLimitExempt[to]) {
                require(amount <= maxTxAmount, "maxTx");
            }
            if (!isLimitExempt[to] && !isAMMPair[to]) {
                require(_balances[to] + amount <= maxWalletAmount, "maxWallet");
            }
        }

        bool isBuy = isAMMPair[from];
        bool isSell = isAMMPair[to];

        // auto swap on sells
        if (
            swapEnabled &&
            !inSwap &&
            isSell &&
            address(router) != address(0) &&
            swapThreshold > 0
        ) {
            if (
                swapCooldownBlocks == 0 ||
                block.number > lastSwapBlock + swapCooldownBlocks
            ) {
                uint256 contractTokenBal = _balances[address(this)];
                if (contractTokenBal >= swapThreshold) {
                    uint256 toSwap = contractTokenBal;
                    if (swapMax > 0 && toSwap > swapMax) toSwap = swapMax;
                    _swapTokensForNativeAndDistribute(toSwap);
                    lastSwapBlock = block.number;
                }
            }
        }

        // tax
        bool takeTax = !inSwap && !isTaxExempt[from] && !isTaxExempt[to];
        uint256 taxAmount = 0;
        if (takeTax) {
            if (isBuy && buyTaxBps > 0)
                taxAmount = (amount * buyTaxBps) / 10000;
            else if (isSell && sellTaxBps > 0)
                taxAmount = (amount * sellTaxBps) / 10000;
        }

        if (taxAmount > 0) {
            super._transfer(from, address(this), taxAmount);
            amount -= taxAmount;
        }

        super._transfer(from, to, amount);
    }

    function _swapTokensForNativeAndDistribute(
        uint256 tokenAmount
    ) internal lockTheSwap {
        if (tokenAmount == 0) return;

        _approve(address(this), address(router), tokenAmount);

        address[] memory path = new address[](2);
        path[0] = address(this);
        path[1] = wstu; // router.WETH() == WSTU

        uint256 beforeNative = address(this).balance;

        // swaps token -> WSTU -> unwrap -> sends native tSTU to this contract
        router.swapExactTokensForWSTUSupportingFeeOnTransferTokens(
            tokenAmount,
            0,
            path,
            address(this),
            block.timestamp
        );

        uint256 gained = address(this).balance - beforeNative;
        emit SwapToNative(tokenAmount, gained);

        // distribute to sellReceivers by default
        TaxReceiver[] storage receivers = sellReceivers.length > 0
            ? sellReceivers
            : buyReceivers;
        _distributeNative(gained, receivers);
    }

    function _distributeNative(
        uint256 amount,
        TaxReceiver[] storage receivers
    ) internal {
        if (amount == 0) return;
        uint256 len = receivers.length;
        if (len == 0) return;

        for (uint256 i = 0; i < len; i++) {
            uint256 part = (amount * receivers[i].bps) / 10000;
            (bool ok, ) = receivers[i].wallet.call{value: part}("");
            require(ok, "native send failed");
        }

        emit NativeDistributed(amount, len);
        // dust stays in contract
    }
}
