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

    uint256 public constant UNLOCK_FEE = 5_000; // $0.005 in 6-decimal units (1_000_000 = $1.00)

    mapping(address => uint256) public userAnchorShares;
    mapping(address => uint256) public userTiedDebt;
    mapping(address => bool) public userUnlocked;

    event OpenVault(address user, uint256 anchorShares);
    event UnlockCredit(address user);
    event DrawDebt(address user, uint256 borrowAmount, uint256 slippageBuffer);
    event CloseScalp(address user, uint256 saleProceeds, bool repaid);

    constructor(address _anchorWing, address _scalpWing) {
        anchorWing = IERC20(_anchorWing);
        scalpWing = IERC20(_scalpWing);
    }

    function openVault(uint256 anchorShares) external {
        anchorWing.transferFrom(msg.sender, address(this), anchorShares);
        userAnchorShares[msg.sender] = anchorShares;
        emit OpenVault(msg.sender, anchorShares);
    }

    function unlockCredit() external {
        require(userAnchorShares[msg.sender] >= UNLOCK_FEE, "Insufficient shares for fee");
        require(!userUnlocked[msg.sender], "Already unlocked");
        userUnlocked[msg.sender] = true;
        emit UnlockCredit(msg.sender);
    }

    function drawDebt(uint256 borrowAmount, uint256 slippageBuffer) external {
        require(userUnlocked[msg.sender], "Credit line not unlocked");
        uint256 floor = userAnchorShares[msg.sender];
        require(floor >= borrowAmount + slippageBuffer + UNLOCK_FEE, "Insufficient floor or slippage buffer");
        userTiedDebt[msg.sender] += borrowAmount;
        scalpWing.transfer(msg.sender, borrowAmount);
        emit DrawDebt(msg.sender, borrowAmount, slippageBuffer);
    }

    function closeScalp(uint256 saleProceeds) external {
        require(saleProceeds >= userTiedDebt[msg.sender] + UNLOCK_FEE, "Sale proceeds insufficient");
        userTiedDebt[msg.sender] = 0;
        uint256 shares = userAnchorShares[msg.sender];
        userAnchorShares[msg.sender] = 0;
        anchorWing.transfer(msg.sender, shares);
        emit CloseScalp(msg.sender, saleProceeds, true);
    }
}
