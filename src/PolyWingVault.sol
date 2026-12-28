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
    address public immutable oracleKeeper;

    // Flat 0.5 cent ($0.005) service fee charged once per position regardless of fill %
    uint256 public constant FLAT_FEE = 5_000;
    uint256 public constant PRICE_PRECISION = 1_000_000;
    uint256 public constant MAX_PRICE_AGE = 5 minutes;

    struct MarkData {
        uint256 anchorPrice; // Live YES/anchor price in 1e6 (e.g., 944_000 = $0.944)
        uint256 updatedAt;
    }

    struct Position {
        uint256 anchorShares;     // Deposited YES/anchor ERC-1155 shares
        uint256 pairedNoShares;   // NO shares accumulated via dynamic limit fills
        uint256 usdcDebt;         // Total USDC extended across all partial fills
        uint256 escrowedUsdc;     // USDC unlocked from merged pairs
        bool feePaid;             // One-time flat $0.005 fee paid
    }

    mapping(bytes32 => MarkData) public marketMarks;
    mapping(address => mapping(bytes32 => Position)) public positions;
    mapping(address => uint256) public lpBalances;
    uint256 public totalLpLiquidity;
    uint256 public accruedProtocolFees;

    event MarkPriceUpdated(bytes32 indexed conditionId, uint256 anchorPrice, uint256 timestamp);
    event LiquiditySupplied(address indexed lp, uint256 amount);
    event LiquidityWithdrawn(address indexed lp, uint256 amount);
    event AnchorDeposited(address indexed user, bytes32 indexed conditionId, uint256 yesTokenId, uint256 amount);
    event ServiceActivated(address indexed user, bytes32 indexed conditionId, uint256 flatFee);
    event DynamicFillSettled(
        address indexed user,
        bytes32 indexed conditionId,
        uint256 noSharesFilled,
        uint256 usdcExtended,
        uint256 remainingCreditCeiling
    );
    event MergedAndSettled(address indexed user, bytes32 indexed conditionId, uint256 pairsMerged, uint256 usdcUnlocked);
    event PositionClosed(address indexed user, bytes32 indexed conditionId, uint256 returnedYes, uint256 returnedNo, uint256 surplusUsdc);

    constructor(address _ctf, address _usdc, address _oracleKeeper) {
        ctf = IConditionalTokens(_ctf);
        usdc = IERC20(_usdc);
        oracleKeeper = _oracleKeeper;
    }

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

    // --- 1. REAL-TIME MARK VALUATION ---

    function updateMarkPrice(bytes32 conditionId, uint256 anchorPrice) external {
        require(msg.sender == oracleKeeper, "Only oracle keeper");
        require(anchorPrice > 0 && anchorPrice <= PRICE_PRECISION, "Invalid price");
        marketMarks[conditionId] = MarkData({anchorPrice: anchorPrice, updatedAt: block.timestamp});
        emit MarkPriceUpdated(conditionId, anchorPrice, block.timestamp);
    }

    /// @notice Live notional value of deposited anchor shares (e.g., $10.00 -> $9.44 -> $8.50)
    function getMarkNotional(address user, bytes32 conditionId) public view returns (uint256) {
        MarkData memory m = marketMarks[conditionId];
        require(m.updatedAt > 0 && block.timestamp - m.updatedAt <= MAX_PRICE_AGE, "Stale mark price");
        return (positions[user][conditionId].anchorShares * m.anchorPrice) / PRICE_PRECISION;
    }

    /// @notice Remaining USDC credit extendable right now based on live mark notional
    function availableCredit(address user, bytes32 conditionId) public view returns (uint256) {
        Position memory p = positions[user][conditionId];
        uint256 liveNotional = getMarkNotional(user, conditionId);
        if (liveNotional <= p.usdcDebt) {
            return 0;
        }
        return liveNotional - p.usdcDebt;
    }

    // --- 2. USDC LIQUIDITY POOL ---

    function supplyUsdcLiquidity(uint256 amount) external {
        require(amount > 0, "Zero amount");
        require(usdc.transferFrom(msg.sender, address(this), amount), "USDC transfer failed");
        lpBalances[msg.sender] += amount;
        totalLpLiquidity += amount;
        emit LiquiditySupplied(msg.sender, amount);
    }

    function withdrawUsdcLiquidity(uint256 amount) external {
        require(lpBalances[msg.sender] >= amount, "Exceeds LP balance");
        require(usdc.balanceOf(address(this)) >= amount, "Liquidity currently utilized");
        lpBalances[msg.sender] -= amount;
        totalLpLiquidity -= amount;
        require(usdc.transfer(msg.sender, amount), "USDC transfer failed");
        emit LiquidityWithdrawn(msg.sender, amount);
    }

    // --- 3. DYNAMIC RESTING-LIMIT DEBT EXTENSION ---

    function depositAnchor(bytes32 conditionId, uint256 yesTokenId, uint256 amount) external {
        require(amount > 0, "Zero amount");
        ctf.safeTransferFrom(msg.sender, address(this), yesTokenId, amount, "");
        positions[msg.sender][conditionId].anchorShares += amount;
        emit AnchorDeposited(msg.sender, conditionId, yesTokenId, amount);
    }

    /// @notice Customer pays flat $0.005 once; protocol keeps it regardless of final fill %
    function activateService(bytes32 conditionId) external {
        Position storage p = positions[msg.sender][conditionId];
        require(p.anchorShares > 0, "No anchor collateral");
        require(!p.feePaid, "Flat 0.5c fee already paid");
        require(usdc.transferFrom(msg.sender, address(this), FLAT_FEE), "Flat 0.5c fee transfer failed");
        p.feePaid = true;
        accruedProtocolFees += FLAT_FEE;
        emit ServiceActivated(msg.sender, conditionId, FLAT_FEE);
    }

    /// @notice Settles each partial or full resting NO limit fill dynamically against live notional
    function settleLimitFill(
        bytes32 conditionId,
        uint256 noTokenId,
        uint256 noSharesFilled,
        uint256 usdcCostToPay
    ) external {
        Position storage p = positions[msg.sender][conditionId];
        require(p.feePaid, "Pay flat 0.5c fee first");
        require(noSharesFilled > 0 && usdcCostToPay > 0, "Zero fill");

        // Enforce live collateral ceiling at the exact moment this fill arrives
        uint256 maxExtendable = availableCredit(msg.sender, conditionId);
        require(usdcCostToPay <= maxExtendable, "Fill exceeds live mark notional");
        require(usdc.balanceOf(address(this)) >= usdcCostToPay, "Insufficient pool USDC");

        // Lock the filled NO shares inside the vault alongside the YES anchor shares
        ctf.safeTransferFrom(msg.sender, address(this), noTokenId, noSharesFilled, "");

        p.pairedNoShares += noSharesFilled;
        p.usdcDebt += usdcCostToPay;

        // Release the USDC payment to settle the limit order fill
        require(usdc.transfer(msg.sender, usdcCostToPay), "USDC fill settlement failed");

        emit DynamicFillSettled(
            msg.sender,
            conditionId,
            noSharesFilled,
            usdcCostToPay,
            availableCredit(msg.sender, conditionId)
        );
    }

    /// @notice Automatically pair locked YES + NO shares and merge into $1.00 USDC on Polymarket CTF
    function mergePairedWings(bytes32 conditionId) external {
        Position storage p = positions[msg.sender][conditionId];
        uint256 pairs = p.anchorShares < p.pairedNoShares ? p.anchorShares : p.pairedNoShares;
        require(pairs > 0, "No paired wings to merge");

        uint256[] memory partition = new uint256[](2);
        partition[0] = 1;
        partition[1] = 2;
        ctf.mergePositions(address(usdc), bytes32(0), conditionId, partition, pairs);

        p.anchorShares -= pairs;
        p.pairedNoShares -= pairs;
        p.escrowedUsdc += pairs;

        emit MergedAndSettled(msg.sender, conditionId, pairs, pairs);
    }

    /// @notice Settle any remaining debt and withdraw leftover YES/NO shares + surplus USDC
    function closeAndWithdraw(bytes32 conditionId, uint256 yesTokenId, uint256 noTokenId) external {
        Position storage p = positions[msg.sender][conditionId];
        uint256 debtOwed = p.usdcDebt;

        if (p.escrowedUsdc < debtOwed) {
            uint256 shortfall = debtOwed - p.escrowedUsdc;
            require(usdc.transferFrom(msg.sender, address(this), shortfall), "Debt repayment failed");
            p.escrowedUsdc += shortfall;
        }

        uint256 surplusUsdc = p.escrowedUsdc - debtOwed;
        uint256 remainingYes = p.anchorShares;
        uint256 remainingNo = p.pairedNoShares;

        delete positions[msg.sender][conditionId];

        if (remainingYes > 0) {
            ctf.safeTransferFrom(address(this), msg.sender, yesTokenId, remainingYes, "");
        }
        if (remainingNo > 0) {
            ctf.safeTransferFrom(address(this), msg.sender, noTokenId, remainingNo, "");
        }
        if (surplusUsdc > 0) {
require(usdc.transfer(msg.sender, surplusUsdc), "Surplus transfer failed");
}
emit PositionClosed(msg.sender, conditionId, remainingYes, remainingNo, surplusUsdc);
}
}
