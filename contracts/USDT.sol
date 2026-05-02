// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

/**
 * USDT peg SATUCHAIN
 * Standard: STU-20 (ERC-20 compatible)
 */

interface IERC20Lite {
    function transfer(address to, uint256 amount) external returns (bool);
}

contract USDT {
    /* =============================================================
                            METADATA
    ============================================================= */
    string public constant name = "USD Satu";
    string public constant symbol = "USDT";
    uint8 public constant decimals = 18;

    /* =============================================================
                            STORAGE
    ============================================================= */
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    /* =============================================================
                              OWNERSHIP
    ============================================================= */
    address public owner;
    mapping(address => bool) public bridges;

    event OwnershipTransferred(
        address indexed previousOwner,
        address indexed newOwner
    );
    event BridgeUpdated(address indexed bridge, bool status);

    modifier onlyOwner() {
        require(msg.sender == owner, "STU20: not owner");
        _;
    }

    modifier onlyBridge() {
        require(bridges[msg.sender], "STU20: not bridge");
        _;
    }

    /* =============================================================
                           REENTRANCY GUARD
    ============================================================= */
    uint256 private _lock = 1;

    modifier nonReentrant() {
        require(_lock == 1, "STU20: reentrancy");
        _lock = 2;
        _;
        _lock = 1;
    }

    /* =============================================================
                                EVENTS
    ============================================================= */
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(
        address indexed owner,
        address indexed spender,
        uint256 value
    );

    event Deposited(address indexed from, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);
    event TokenWithdrawn(
        address indexed token,
        address indexed to,
        uint256 amount
    );

    /* =============================================================
                              CONSTRUCTOR
    ============================================================= */
    constructor() {
        owner = msg.sender;
        emit OwnershipTransferred(address(0), msg.sender);
        _issue(msg.sender, 200 * 10 ** uint256(decimals));
    }

    /* =============================================================
                           CORE (ERC-20 COMPAT)
    ============================================================= */
    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(
        address from,
        address to,
        uint256 amount
    ) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        require(allowed >= amount, "STU20: allowance");

        if (allowed != type(uint256).max) {
            allowance[from][msg.sender] = allowed - amount;
            emit Approval(from, msg.sender, allowance[from][msg.sender]);
        }

        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) internal {
        require(from != address(0), "STU20: from zero");
        require(to != address(0), "STU20: to zero");

        uint256 bal = balanceOf[from];
        require(bal >= amount, "STU20: balance");

        unchecked {
            balanceOf[from] = bal - amount;
            balanceOf[to] += amount;
        }

        emit Transfer(from, to, amount);
    }

    function _issue(address to, uint256 amount) internal {
        require(to != address(0), "STU20: to zero");
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    /* =============================================================
                           ADMIN
    ============================================================= */
    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "STU20: new owner zero");
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    function issue(address to, uint256 amount) external onlyOwner {
        _issue(to, amount);
    }

    function setBridge(address bridge, bool status) external onlyOwner {
        require(bridge != address(0), "STU20: bridge zero");
        bridges[bridge] = status;
        emit BridgeUpdated(bridge, status);
    }

    /* =============================================================
                         BRIDGE (ISSUANCE / REDEEM)
    ============================================================= */
    function mint(address to, uint256 amount) external onlyBridge {
        _issue(to, amount);
    }

    function burn(address from, uint256 amount) external onlyBridge {
        require(from != address(0), "STU20: from zero");
        uint256 bal = balanceOf[from];
        require(bal >= amount, "STU20: redeem exceeds balance");
        unchecked {
            balanceOf[from] = bal - amount;
            totalSupply -= amount;
        }
        emit Transfer(from, address(0), amount);
    }

    /* =============================================================
                         TREASURY (NATIVE)
    ============================================================= */
    function deposit() external payable {
        require(msg.value > 0, "STU20: zero deposit");
        emit Deposited(msg.sender, msg.value);
    }

    function depositNative() external payable {
        require(msg.value > 0, "STU20: zero deposit");
        emit Deposited(msg.sender, msg.value);
    }

    receive() external payable {
        if (msg.value > 0) emit Deposited(msg.sender, msg.value);
    }

    function withdraw(
        address payable to,
        uint256 amount
    ) external onlyOwner nonReentrant {
        require(to != address(0), "STU20: to zero");
        require(address(this).balance >= amount, "STU20: insufficient native");

        (bool ok, ) = to.call{value: amount}("");
        require(ok, "STU20: withdraw failed");

        emit Withdrawn(to, amount);
    }

    function withdrawAll(address payable to) external onlyOwner nonReentrant {
        require(to != address(0), "STU20: to zero");
        uint256 bal = address(this).balance;
        require(bal > 0, "STU20: no native");

        (bool ok, ) = to.call{value: bal}("");
        require(ok, "STU20: withdraw failed");

        emit Withdrawn(to, bal);
    }

    function withdrawToken(
        address token,
        address to,
        uint256 amount
    ) external onlyOwner nonReentrant {
        require(token != address(0), "STU20: token zero");
        require(to != address(0), "STU20: to zero");

        bool ok = IERC20Lite(token).transfer(to, amount);
        require(ok, "STU20: token withdraw failed");

        emit TokenWithdrawn(token, to, amount);
    }
}
