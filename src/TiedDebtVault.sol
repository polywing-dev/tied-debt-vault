 // SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address owner) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    event Transfer(address indexed from, address indexed to, uint256 amount);
}

contract TiedDebtVault {
    IERC20 public immutable anchorWing;
    IERC20 public immutable scalpWing;
    IERC20 public immutable usdc;

    uint256 public constant UNLOCK_FEE = 5_000; // $0.005 in 6-decimal units (1_000_000 = $1.00)

    mapping(address => uint256) public userAnchorShares;
    mapping(address => uint256) public userTiedDebt;
    mapping(address => bool) public userUnlocked;
    mapping(address => uint256) public userEscrowedUsdc;

    event OpenVault(address user, uint256 anchorShares);
    event UnlockCredit(address user);
    event DrawDebt(address user, uint256 borrowAmount, uint256 slippageBuffer);
    event CloseScalp(address user, uint256 saleProceeds, bool repaid);
    event CloseAnchor(address user, uint256 anchorSaleProceeds, uint256 lockedUsdc);

    constructor(address _anchorWing, address _scalpWing, address _usdc) {
        anchorWing = IERC20(_anchorWing);
        scalpWing = IERC20(_scalpWing);
        usdc = IERC20(_usdc);
    }

    function _maintainsSolvency(address user) internal view {
        require(userAnchorShares[user] + userEscrowedUsdc[user] >= userTiedDebt[user] + (userUnlocked[user] ? UNLOCK_FEE : 0), "Insolvency violation");
    }

    function openVault(uint256 anchorShares) external {
        anchorWing.transferFrom(msg.sender, address(this), anchorShares);
        userAnchorShares[msg.sender] = anchorShares;
        emit OpenVault(msg.sender, anchorShares);
        _maintainsSolvency(msg.sender);
    }

    function unlockCredit() external {
        require(userAnchorShares[msg.sender] >= UNLOCK_FEE, "Insufficient shares for fee");
        require(!userUnlocked[msg.sender], "Already unlocked");
        userUnlocked[msg.sender] = true;
        emit UnlockCredit(msg.sender);
        _maintainsSolvency(msg.sender);
    }

    function drawDebt(uint256 borrowAmount, uint256 slippageBuffer) external {
        require(userUnlocked[msg.sender], "Credit line not unlocked");
        uint256 floor = userAnchorShares[msg.sender];
        require(floor >= borrowAmount + slippageBuffer + UNLOCK_FEE, "Insufficient floor or slippage buffer");
        userTiedDebt[msg.sender] += borrowAmount;
        scalpWing.transfer(msg.sender, borrowAmount);
        emit DrawDebt(msg.sender, borrowAmount, slippageBuffer);
        _maintainsSolvency(msg.sender);
    }

    function closeScalp(uint256 saleProceeds) external {
        uint256 totalRequired = userTiedDebt[msg.sender] + (userUnlocked[msg.sender] ? 0 : UNLOCK_FEE);
        require(userEscrowedUsdc[msg.sender] + saleProceeds >= totalRequired, "Insufficient USDC for solvency");
        require(usdc.balanceOf(address(this)) >= totalRequired, "Insufficient USDC balance in vault");

        // ensure escrow covers totalRequired
        if (userEscrowedUsdc[msg.sender] < totalRequired) {
            uint256 needed = totalRequired - userEscrowedUsdc[msg.sender];
            require(usdc.balanceOf(msg.sender) >= needed, "Insufficient USDC from user");
            usdc.transferFrom(msg.sender, address(this), needed);
            userEscrowedUsdc[msg.sender] += needed; // now equals totalRequired
        }
        require(userEscrowedUsdc[msg.sender] >= totalRequired, "Escrow insufficient");

        // lock required USDC into escrow then zero out
        userEscrowedUsdc[msg.sender] = totalRequired; // ensure exact amount
        userEscrowedUsdc[msg.sender] = 0; // zero out escrow

        // transfer required USDC from vault to user
        usdc.transfer(msg.sender, totalRequired);

        // release Anchor Wing shares
        userAnchorShares[msg.sender] = 0;

        emit CloseScalp(msg.sender, saleProceeds, true);
        _maintainsSolvency(msg.sender);
    }

    function closeAnchor(uint256 anchorSaleProceeds) external {
        require(userTiedDebt[msg.sender] > 0, "No debt to close");
        uint256 requiredUSDC = userTiedDebt[msg.sender] + UNLOCK_FEE;
        require(anchorSaleProceeds >= requiredUSDC, "Insufficient proceeds for debt and fee");
        require(usdc.balanceOf(msg.sender) >= requiredUSDC, "Insufficient USDC from user");
        require(usdc.balanceOf(address(this)) >= requiredUSDC, "Insufficient USDC balance in vault");

        // pull required USDC from user into vault
        usdc.transferFrom(msg.sender, address(this), requiredUSDC);
        userEscrowedUsdc[msg.sender] = requiredUSDC; // lock into escrow

        // close Anchor Wing
        userAnchorShares[msg.sender] = 0;

        emit CloseAnchor(msg.sender, anchorSaleProceeds, requiredUSDC);
        _maintainsSolvency(msg.sender);
    }
}
