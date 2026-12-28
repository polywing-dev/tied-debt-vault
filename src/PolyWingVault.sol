// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address owner) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
}

interface IConditionalTokens {
    function safeTransferFrom(address from, address to, uint256 id, uint256 value, bytes calldata data) external;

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

    // All-in flat 0.5 cent ($0.005) service fee (0% Polymarket fee on political markets)
    uint128 public constant FLAT_FEE = 5_000;
    uint256 public constant PRICE_PRECISION = 1_000_000;
    uint256 public constant MAX_PRICE_AGE = 5 minutes;

    bytes32 public immutable DOMAIN_SEPARATOR;
    bytes32 public constant DEPOSIT_ACTIVATE_TYPEHASH = keccak256(
        "DepositAndActivate(address user,bytes32 conditionId,uint256 yesTokenId,uint128 amount,uint256 nonce,uint256 deadline)"
    );

    struct MarkData {
        uint128 anchorPrice; // Live YES/anchor price in 1e6
        uint128 updatedAt;
    }

    // Gas-optimized 2-slot struct (saves ~40% SSTORE gas per user action)
    struct Position {
        uint128 anchorShares; // Slot 1: Deposited YES/anchor ERC-1155 shares
        uint128 pairedNoShares; // Slot 1: NO shares accumulated via dynamic limit fills
        uint128 usdcDebt; // Slot 2: Total USDC extended across partial fills
        uint120 escrowedUsdc; // Slot 2: USDC unlocked from merged pairs
        bool feePaid; // Slot 2: One-time flat $0.005 fee paid
    }

    mapping(bytes32 => MarkData) public marketMarks;
    mapping(address => mapping(bytes32 => Position)) public positions;
    mapping(address => uint256) public nonces;
    mapping(address => uint256) public lpBalances;
    uint256 public totalLpLiquidity;
    uint256 public accruedProtocolFees;

    event MarkPriceUpdated(bytes32 indexed conditionId, uint256 anchorPrice, uint256 timestamp);
    event LiquiditySupplied(address indexed lp, uint256 amount);
    event LiquidityWithdrawn(address indexed lp, uint256 amount);
    event AnchorDeposited(address indexed user, bytes32 indexed conditionId, uint256 yesTokenId, uint256 amount);
    event ServiceActivated(address indexed user, bytes32 indexed conditionId, uint256 flatFee);
    event ProtocolFeesWithdrawn(address indexed to, uint256 amount);
    event DynamicFillSettled(
        address indexed user,
        bytes32 indexed conditionId,
        uint256 noSharesFilled,
        uint256 usdcExtended,
        uint256 remainingCreditCeiling
    );
    event MergedAndSettled(
        address indexed user, bytes32 indexed conditionId, uint256 pairsMerged, uint256 usdcUnlocked
    );
    event PositionClosed(
        address indexed user, bytes32 indexed conditionId, uint256 returnedYes, uint256 returnedNo, uint256 surplusUsdc
    );

    constructor(address _ctf, address _usdc, address _oracleKeeper) {
        ctf = IConditionalTokens(_ctf);
        usdc = IERC20(_usdc);
        oracleKeeper = _oracleKeeper;
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes("PolyWingVault")),
                keccak256(bytes("1")),
                block.chainid,
                address(this)
            )
        );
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
        marketMarks[conditionId] = MarkData({anchorPrice: uint128(anchorPrice), updatedAt: uint128(block.timestamp)});
        emit MarkPriceUpdated(conditionId, anchorPrice, block.timestamp);
    }

    function withdrawProtocolFees(address to) external {
        require(msg.sender == oracleKeeper, "Only oracle keeper");
        require(to != address(0), "Zero address");
        uint256 amount = accruedProtocolFees;
        require(amount > 0, "No fees to withdraw");
        accruedProtocolFees = 0;
        require(usdc.transfer(to, amount), "Fee transfer failed");
        emit ProtocolFeesWithdrawn(to, amount);
    }

    function getMarkNotional(address user, bytes32 conditionId) public view returns (uint256) {
        MarkData memory m = marketMarks[conditionId];
        require(m.updatedAt > 0 && block.timestamp - m.updatedAt <= MAX_PRICE_AGE, "Stale mark price");
        return (uint256(positions[user][conditionId].anchorShares) * uint256(m.anchorPrice)) / PRICE_PRECISION;
    }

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

    // --- 3. SINGLE-CALL DEPOSIT + ACTIVATION & DYNAMIC FILL SETTLEMENT ---

    function _executeDepositAndActivate(address user, bytes32 conditionId, uint256 yesTokenId, uint128 amount)
        internal
    {
        require(amount > 0, "Zero amount");
        Position storage p = positions[user][conditionId];

        ctf.safeTransferFrom(user, address(this), yesTokenId, amount, "");
        p.anchorShares += amount;
        emit AnchorDeposited(user, conditionId, yesTokenId, amount);

        if (!p.feePaid) {
            require(usdc.transferFrom(user, address(this), FLAT_FEE), "Flat 0.5c fee transfer failed");
            p.feePaid = true;
            accruedProtocolFees += FLAT_FEE;
            emit ServiceActivated(user, conditionId, FLAT_FEE);
        }
    }

    function depositAndActivateWithSig(
        address user,
        bytes32 conditionId,
        uint256 yesTokenId,
        uint128 amount,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        require(block.timestamp <= deadline, "Signature expired");
        uint256 currentNonce = nonces[user]++;
        bytes32 structHash = keccak256(
            abi.encode(DEPOSIT_ACTIVATE_TYPEHASH, user, conditionId, yesTokenId, amount, currentNonce, deadline)
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, structHash));
        address recovered = ecrecover(digest, v, r, s);
        require(recovered != address(0) && recovered == user, "Invalid EIP-712 signature");
        _executeDepositAndActivate(user, conditionId, yesTokenId, amount);
    }

    function depositAndActivate(bytes32 conditionId, uint256 yesTokenId, uint128 amount) external {
        _executeDepositAndActivate(msg.sender, conditionId, yesTokenId, amount);
    }

    function depositAnchor(bytes32 conditionId, uint256 yesTokenId, uint128 amount) external {
        require(amount > 0, "Zero amount");
        ctf.safeTransferFrom(msg.sender, address(this), yesTokenId, amount, "");
        positions[msg.sender][conditionId].anchorShares += amount;
        emit AnchorDeposited(msg.sender, conditionId, yesTokenId, amount);
    }

    function activateService(bytes32 conditionId) external {
        Position storage p = positions[msg.sender][conditionId];
        require(p.anchorShares > 0, "No anchor collateral");
        require(!p.feePaid, "Flat 0.5c fee already paid");
        require(usdc.transferFrom(msg.sender, address(this), FLAT_FEE), "Flat 0.5c fee transfer failed");
        p.feePaid = true;
        accruedProtocolFees += FLAT_FEE;
        emit ServiceActivated(msg.sender, conditionId, FLAT_FEE);
    }

    function settleLimitFill(bytes32 conditionId, uint256 noTokenId, uint128 noSharesFilled, uint128 usdcCostToPay)
        external
    {
        Position storage p = positions[msg.sender][conditionId];
        require(p.feePaid, "Pay flat 0.5c fee first");
        require(noSharesFilled > 0 && usdcCostToPay > 0, "Zero fill");

        uint256 maxExtendable = availableCredit(msg.sender, conditionId);
        require(usdcCostToPay <= maxExtendable, "Fill exceeds live mark notional");
        require(usdc.balanceOf(address(this)) >= usdcCostToPay, "Insufficient pool USDC");

        ctf.safeTransferFrom(msg.sender, address(this), noTokenId, noSharesFilled, "");

        p.pairedNoShares += noSharesFilled;
        p.usdcDebt += usdcCostToPay;

        require(usdc.transfer(msg.sender, usdcCostToPay), "USDC fill settlement failed");

        emit DynamicFillSettled(
            msg.sender, conditionId, noSharesFilled, usdcCostToPay, availableCredit(msg.sender, conditionId)
        );
    }

    function mergePairedWings(bytes32 conditionId) external {
        Position storage p = positions[msg.sender][conditionId];
        uint128 pairs = p.anchorShares < p.pairedNoShares ? p.anchorShares : p.pairedNoShares;
        require(pairs > 0, "No paired wings to merge");

        uint256[] memory partition = new uint256[](2);
        partition[0] = 1;
        partition[1] = 2;
        ctf.mergePositions(address(usdc), bytes32(0), conditionId, partition, pairs);

        p.anchorShares -= pairs;
        p.pairedNoShares -= pairs;
        p.escrowedUsdc += uint120(pairs);

        emit MergedAndSettled(msg.sender, conditionId, pairs, pairs);
    }

    function closeAndWithdraw(bytes32 conditionId, uint256 yesTokenId, uint256 noTokenId) external {
        Position storage p = positions[msg.sender][conditionId];
        uint256 debtOwed = p.usdcDebt;
        uint256 escrowed = p.escrowedUsdc;

        if (escrowed < debtOwed) {
            uint256 shortfall = debtOwed - escrowed;
            require(usdc.transferFrom(msg.sender, address(this), shortfall), "Debt repayment failed");
            escrowed += shortfall;
        }

        uint256 surplusUsdc = escrowed - debtOwed;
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
