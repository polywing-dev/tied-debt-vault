// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address owner) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
}

interface IConditionalTokens {
    function safeTransferFrom(
        address from,
        address to,
        uint256 id,
        uint256 value,
        bytes calldata data
    ) external;

    function mergePositions(
        address collateralToken,
        bytes32 parentCollectionId,
        bytes32 conditionId,
        uint256[] calldata partition,
        uint256 amount
    ) external;
}

contract PolyWingVault {
    IConditionalTokens public immutable ctf;
    IERC20 public immutable usdc;

    // Polygon Mainnet Polymarket ConditionalTokens & USDC.e defaults
    uint256 public constant UNLOCK_FEE = 5_000; // 0.005 USDC (6 decimals)

    struct Position {
        uint256 anchorShares;     // Deposited YES (or anchor) ERC-1155 shares
        uint256 scalpDebt;        // Credit drawn against anchor shares
        uint256 executedCredit;   // Scalp shares actually withdrawn/deployed
        uint256 escrowedUsdc;     // Locked USDC backing debt
        uint256 toll;             // Accrued protocol unlock toll
        bool unlocked;
    }

    // user => conditionId => Position
    mapping(address => mapping(bytes32 => Position)) public positions;

    event AnchorDeposited(address indexed user, bytes32 indexed conditionId, uint256 yesTokenId, uint256 amount);
    event CreditUnlocked(address indexed user, bytes32 indexed conditionId);
    event DebtDrawn(address indexed user, bytes32 indexed conditionId, uint256 borrowAmount, uint256 slippageBuffer);
    event ScalpWingDrawn(address indexed user, bytes32 indexed conditionId, uint256 noTokenId, uint256 amount);
    event MergedAndSettled(address indexed user, bytes32 indexed conditionId, uint256 pairsMerged, uint256 remainingDebt);
    event PositionClosed(address indexed user, bytes32 indexed conditionId, uint256 returnedAnchorShares, uint256 surplusUsdc);

    constructor(address _ctf, address _usdc) {
        ctf = IConditionalTokens(_ctf);
        usdc = IERC20(_usdc);
    }

    // Required ERC-1155 receiver hooks so Polymarket CTF can transfer shares into this vault
    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC1155Received.selector;
    }

    function onERC1155BatchReceived(address, address, uint256[] calldata, uint256[] calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        return this.onERC1155BatchReceived.selector;
    }

    function _maintainsSolvency(address user, bytes32 conditionId) internal view {
        Position storage p = positions[user][conditionId];
        require(
            p.anchorShares + p.escrowedUsdc >= p.scalpDebt + p.toll,
            "Solvency invariant violated"
        );
    }

    /// @notice Deposit Polymarket ERC-1155 anchor shares (e.g., YES) as collateral
    function depositAnchor(bytes32 conditionId, uint256 yesTokenId, uint256 amount) external {
        require(amount > 0, "Zero amount");
        ctf.safeTransferFrom(msg.sender, address(this), yesTokenId, amount, "");
        positions[msg.sender][conditionId].anchorShares += amount;
        emit AnchorDeposited(msg.sender, conditionId, yesTokenId, amount);
        _maintainsSolvency(msg.sender, conditionId);
    }

    /// @notice Activate tied credit line and book one-time unlock fee
    function unlockCredit(bytes32 conditionId) external {
        Position storage p = positions[msg.sender][conditionId];
        require(p.anchorShares >= UNLOCK_FEE, "Insufficient anchor shares for fee");
        require(!p.unlocked, "Already unlocked");
        p.unlocked = true;
        p.toll = UNLOCK_FEE;
        emit CreditUnlocked(msg.sender, conditionId);
        _maintainsSolvency(msg.sender, conditionId);
    }

    /// @notice Underwrite debt against locked anchor shares with a slippage buffer
    function drawDebt(bytes32 conditionId, uint256 borrowAmount, uint256 slippageBuffer) external {
        Position storage p = positions[msg.sender][conditionId];
        require(p.unlocked, "Credit not unlocked");
        uint256 newDebt = p.scalpDebt + borrowAmount;
        require(
            p.anchorShares >= newDebt + slippageBuffer + p.toll,
            "Insufficient floor or slippage buffer"
        );
        p.scalpDebt = newDebt;
        emit DebtDrawn(msg.sender, conditionId, borrowAmount, slippageBuffer);
        _maintainsSolvency(msg.sender, conditionId);
    }

    /// @notice Draw opposing wing shares (NO) from vault liquidity up to drawn debt
    function withdrawScalpWing(bytes32 conditionId, uint256 noTokenId, uint256 amount) external {
        Position storage p = positions[msg.sender][conditionId];
        require(p.executedCredit + amount <= p.scalpDebt, "Exceeds drawn credit");
        p.executedCredit += amount;
        ctf.safeTransferFrom(address(this), msg.sender, noTokenId, amount, "");
        emit ScalpWingDrawn(msg.sender, conditionId, noTokenId, amount);
    }

    /// @notice Deposit matching NO shares and atomically merge YES+NO pairs into $1.00 USDC via Polymarket CTF
    function mergeAndSettle(bytes32 conditionId, uint256 noTokenId, uint256 pairAmount) external {
        Position storage p = positions[msg.sender][conditionId];
        require(p.anchorShares >= pairAmount, "Not enough anchor shares to pair");
        require(pairAmount > 0, "Zero pairs");

        // Pull user's NO shares into vault
        ctf.safeTransferFrom(msg.sender, address(this), noTokenId, pairAmount, "");

        // Burn equal YES + NO shares on Polymarket CTF to unlock 1:1 USDC
        uint256[] memory partition = new uint256[](2);
        partition[0] = 1; // YES index set
        partition[1] = 2; // NO index set
        ctf.mergePositions(address(usdc), bytes32(0), conditionId, partition, pairAmount);

        p.anchorShares -= pairAmount;
        p.escrowedUsdc += pairAmount;

        emit MergedAndSettled(msg.sender, conditionId, pairAmount, p.scalpDebt);
        _maintainsSolvency(msg.sender, conditionId);
    }

    /// @notice Settle remaining debt/toll in USDC and reclaim remaining anchor shares & surplus USDC
    function closeAndWithdraw(bytes32 conditionId, uint256 yesTokenId) external {
        Position storage p = positions[msg.sender][conditionId];
        uint256 totalOwed = p.scalpDebt + p.toll;

        if (p.escrowedUsdc < totalOwed) {
            uint256 shortfall = totalOwed - p.escrowedUsdc;
            require(usdc.transferFrom(msg.sender, address(this), shortfall), "USDC settlement failed");
            p.escrowedUsdc += shortfall;
        }

        uint256 surplusUsdc = p.escrowedUsdc - totalOwed;
        uint256 remainingAnchor = p.anchorShares;

        delete positions[msg.sender][conditionId];

        if (remainingAnchor > 0) {
            ctf.safeTransferFrom(address(this), msg.sender, yesTokenId, remainingAnchor, "");
        }
        if (surplusUsdc > 0) {
            require(usdc.transfer(msg.sender, surplusUsdc), "Surplus USDC transfer failed");
        }

        emit PositionClosed(msg.sender, conditionId, remainingAnchor, surplusUsdc);
    }
}
