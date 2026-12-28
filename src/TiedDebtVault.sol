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

    uint256 public constant UNLOCK_FEE = 5_000;

    mapping(address => uint256) public userAnchorShares;
    mapping(address => uint256) public userTiedDebt;
    mapping(address => bool) public userUnlocked;
    mapping(address => uint256) public userEscrowedUsdc;
    mapping(address => bool) public userOptedIn;
    mapping(address => uint256) public userNoShares;
    mapping(address => uint256) public userToll;
    mapping(address => uint256) public userExecutedCredit;
    mapping(address => bool) public allowedWings;

    event OpenVault(address indexed user, uint256 anchorShares);
    event UnlockCredit(address indexed user);
    event DrawDebt(address indexed user, uint256 borrowAmount, uint256 slippageBuffer);
    event CloseScalp(address indexed user, uint256 saleProceeds, bool repaid);
    event CloseAnchor(address indexed user, uint256 anchorSaleProceeds, uint256 lockedUsdc);
    event OptIn(address indexed user, uint256 yesShares, uint256 noShares);
    event CreditSized(address indexed user, uint256 principal, uint256 creditSize);
    event WingExecuted(address indexed user, address indexed wing, uint256 amount);
    event TollBooked(address indexed user, uint256 amount);

    constructor(address _anchorWing, address _scalpWing, address _usdc) {
        anchorWing = IERC20(_anchorWing);
        scalpWing = IERC20(_scalpWing);
        usdc = IERC20(_usdc);
        allowedWings[_anchorWing] = true;
        allowedWings[_scalpWing] = true;
    }

    function _maintainsSolvency(address user) internal view {
        require(
            userAnchorShares[user] + userEscrowedUsdc[user]
                >= userTiedDebt[user] + userToll[user],
            "Insolvency violation"
        );
    }

    function sizeCredit(uint256 principal, uint256 exitHaircut, uint256 slippageBuffer) public pure returns (uint256) {
        require(principal >= exitHaircut, "Haircut exceeds principal");
        uint256 exitValue = principal - exitHaircut;
        require(exitValue >= slippageBuffer + UNLOCK_FEE, "Insufficient principal");
        return exitValue - slippageBuffer - UNLOCK_FEE;
    }

    function optIn(uint256 yesShares, uint256 noShares) external {
        require(!userOptedIn[msg.sender], "Already opted in");
        if (yesShares > 0) {
            require(anchorWing.transferFrom(msg.sender, address(this), yesShares), "Anchor transfer failed");
            userAnchorShares[msg.sender] += yesShares;
        }
        if (noShares > 0) {
            require(scalpWing.transferFrom(msg.sender, address(this), noShares), "Scalp transfer failed");
            userNoShares[msg.sender] += noShares;
        }
        userOptedIn[msg.sender] = true;
        emit OptIn(msg.sender, yesShares, noShares);
    }

    function openVault(uint256 anchorShares) external {
        require(anchorWing.transferFrom(msg.sender, address(this), anchorShares), "Anchor transfer failed");
        userAnchorShares[msg.sender] += anchorShares;
        emit OpenVault(msg.sender, anchorShares);
        _maintainsSolvency(msg.sender);
    }

    function unlockCredit() external {
        require(userAnchorShares[msg.sender] >= UNLOCK_FEE, "Insufficient shares for fee");
        require(!userUnlocked[msg.sender], "Already unlocked");
        userUnlocked[msg.sender] = true;
        userToll[msg.sender] = UNLOCK_FEE;
        emit UnlockCredit(msg.sender);
        emit TollBooked(msg.sender, UNLOCK_FEE);
        _maintainsSolvency(msg.sender);
    }

    function drawDebt(uint256 borrowAmount, uint256 slippageBuffer) external {
        require(userUnlocked[msg.sender], "Credit line not unlocked");
        uint256 floor = userAnchorShares[msg.sender];
        uint256 newTotalDebt = userTiedDebt[msg.sender] + borrowAmount;
        require(floor >= newTotalDebt + slippageBuffer + userToll[msg.sender], "Insufficient floor or slippage buffer");

        userTiedDebt[msg.sender] = newTotalDebt;
        emit DrawDebt(msg.sender, borrowAmount, slippageBuffer);
        emit CreditSized(msg.sender, borrowAmount, borrowAmount);
        _maintainsSolvency(msg.sender);
    }

    function executeWing(address wing, uint256 amount) external {
        require(userOptedIn[msg.sender], "Not opted in");
        require(allowedWings[wing], "Wing not allowlisted");
        require(
            userExecutedCredit[msg.sender] + amount <= userTiedDebt[msg.sender],
            "Exceeds drawn credit"
        );
        userExecutedCredit[msg.sender] += amount;
        require(IERC20(wing).transfer(msg.sender, amount), "Wing transfer failed");
        emit WingExecuted(msg.sender, wing, amount);
    }

    function closeAnchor(uint256 anchorSaleProceeds) external {
        require(userTiedDebt[msg.sender] > 0, "No debt to close");
        uint256 requiredUSDC = userTiedDebt[msg.sender] + userToll[msg.sender];
        require(anchorSaleProceeds >= requiredUSDC, "Insufficient proceeds for debt and fee");
        require(usdc.transferFrom(msg.sender, address(this), requiredUSDC), "USDC transfer failed");
        userEscrowedUsdc[msg.sender] += requiredUSDC;
        userAnchorShares[msg.sender] = 0;
        emit CloseAnchor(msg.sender, anchorSaleProceeds, requiredUSDC);
        _maintainsSolvency(msg.sender);
    }

    function closeScalp(uint256 saleProceeds) external {
        uint256 totalRequired = userTiedDebt[msg.sender] + userToll[msg.sender];
        require(userEscrowedUsdc[msg.sender] + saleProceeds >= totalRequired, "Sale proceeds insufficient");

        if (userEscrowedUsdc[msg.sender] < totalRequired) {
            uint256 needed = totalRequired - userEscrowedUsdc[msg.sender];
            require(usdc.transferFrom(msg.sender, address(this), needed), "USDC settlement failed");
        }

        userEscrowedUsdc[msg.sender] = 0;
        userTiedDebt[msg.sender] = 0;
        userExecutedCredit[msg.sender] = 0;
        userToll[msg.sender] = 0;
        userUnlocked[msg.sender] = false;

        uint256 shares = userAnchorShares[msg.sender];
        if (shares > 0) {
            userAnchorShares[msg.sender] = 0;
            require(anchorWing.transfer(msg.sender, shares), "Anchor return failed");
        }

        emit CloseScalp(msg.sender, saleProceeds, true);
        _maintainsSolvency(msg.sender);
    }

    function withdraw() external {
        require(userOptedIn[msg.sender], "Not opted in");
        require(userTiedDebt[msg.sender] == 0 && userToll[msg.sender] == 0, "Debt and toll must be cleared");

        uint256 no = userNoShares[msg.sender];
        uint256 anchor = userAnchorShares[msg.sender];
        uint256 usdcBal = userEscrowedUsdc[msg.sender];

        userNoShares[msg.sender] = 0;
        userAnchorShares[msg.sender] = 0;
        userEscrowedUsdc[msg.sender] = 0;
        userExecutedCredit[msg.sender] = 0;
        userOptedIn[msg.sender] = false;
        userUnlocked[msg.sender] = false;

        if (no > 0) require(scalpWing.transfer(msg.sender, no), "No shares transfer failed");
        if (anchor > 0) require(anchorWing.transfer(msg.sender, anchor), "Anchor transfer failed");
        if (usdcBal > 0) require(usdc.transfer(msg.sender, usdcBal), "USDC transfer failed");
    }
}
