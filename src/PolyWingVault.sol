// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20 {
    function totalSupply() external view returns (uint256);
    function balanceOf(address owner) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
}

interface IConditionalTokens {
    function balanceOf(address owner, uint256 id) external view returns (uint256);

    function safeTransferFrom(address from, address to, uint256 id, uint256 value, bytes calldata data) external;

    function mergePositions(
        address collateralToken,
        bytes32 parentCollectionId,
        bytes32 conditionId,
        uint256[] calldata partition,
        uint256 amount
    ) external;
}

/// @title PolyWingVault (ERC-4626 LP Vault + Atomic Polymarket CTFExchange Settlement)
contract PolyWingVault {
    // --- IMMUTABLE PROTOCOL ADDRESSES ---
    IConditionalTokens public immutable ctf;
    IERC20 public immutable asset;
    address public immutable ctfExchange;
    address public immutable oracleKeeper;

    // --- ERC-4626 SHARE TOKEN METADATA ---
    string public constant name = "PolyWing Yield USDC";
    string public constant symbol = "pwUSDC";
    uint8 public constant decimals = 6;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    // --- FEE & RISK CONSTANTS ---
    uint128 public constant FLAT_FEE = 5_000;
    uint256 public constant LP_FEE_BPS = 8_000;
    uint256 public constant BPS_DENOM = 10_000;
    uint256 public constant PRICE_PRECISION = 1_000_000;
    uint256 public constant MAX_PRICE_AGE = 5 minutes;

    // --- EIP-712 GASLESS SIGNATURES ---
    bytes32 public immutable DOMAIN_SEPARATOR;
    bytes32 public constant DEPOSIT_ACTIVATE_TYPEHASH = keccak256(
        "DepositAndActivate(address user,bytes32 conditionId,uint256 yesTokenId,uint128 amount,uint256 nonce,uint256 deadline)"
    );

    struct MarkData {
        uint128 anchorPrice;
        uint128 updatedAt;
    }

    struct Position {
        uint128 anchorShares;
        uint128 pairedNoShares;
        uint128 usdcDebt;
        uint120 escrowedUsdc;
        bool feePaid;
    }

    struct BalanceSnapshot {
        uint256 usdc;
        uint256 shares;
    }

    mapping(bytes32 => MarkData) public marketMarks;
    mapping(address => mapping(bytes32 => Position)) public positions;
    mapping(address => uint256) public nonces;

    uint256 public totalActiveDebt;
    uint256 public accruedTreasuryFees;

    // --- EVENTS ---
    event Transfer(address indexed from, address indexed to, uint256 amount);
    event Approval(address indexed owner, address indexed spender, uint256 amount);
    event Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares);
    event Withdraw(
        address indexed sender, address indexed receiver, address indexed owner, uint256 assets, uint256 shares
    );
    event MarkPriceUpdated(bytes32 indexed conditionId, uint256 anchorPrice, uint256 timestamp);
    event AnchorDeposited(address indexed user, bytes32 indexed conditionId, uint256 yesTokenId, uint256 amount);
    event ServiceActivated(address indexed user, bytes32 indexed conditionId, uint256 flatFee, uint256 lpYieldAdded);
    event TreasuryFeesWithdrawn(address indexed to, uint256 amount);
    event AtomicFillSettled(
        address indexed user,
        bytes32 indexed conditionId,
        uint256 noSharesAcquired,
        uint256 usdcExtended,
        uint256 remainingCreditCeiling
    );
    event MergedAndSettled(
        address indexed user, bytes32 indexed conditionId, uint256 pairsMerged, uint256 usdcUnlocked
    );
    event PositionClosed(
        address indexed user, bytes32 indexed conditionId, uint256 returnedYes, uint256 returnedNo, uint256 surplusUsdc
    );

    modifier onlyOracle() {
        require(msg.sender == oracleKeeper, "Only oracle keeper");
        _;
    }

    constructor(address _ctf, address _usdc, address _ctfExchange, address _oracleKeeper) {
        require(
            _ctf != address(0) && _usdc != address(0) && _ctfExchange != address(0) && _oracleKeeper != address(0),
            "Zero address"
        );
        ctf = IConditionalTokens(_ctf);
        asset = IERC20(_usdc);
        ctfExchange = _ctfExchange;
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

    // =========================================================================
    // 1. ERC-4626 LIQUIDITY PROVIDER VAULT
    // =========================================================================

    function totalAssets() public view returns (uint256) {
        uint256 idleCash = asset.balanceOf(address(this));
        uint256 grossAssets = idleCash + totalActiveDebt;
        return grossAssets > accruedTreasuryFees ? grossAssets - accruedTreasuryFees : 0;
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        uint256 supply = totalSupply;
        uint256 assetsTotal = totalAssets();
        return (supply == 0 || assetsTotal == 0) ? assets : (assets * supply) / assetsTotal;
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        uint256 supply = totalSupply;
        return supply == 0 ? shares : (shares * totalAssets()) / supply;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        require(assets > 0, "Zero assets");
        shares = convertToShares(assets);
        require(shares > 0, "Zero shares");

        require(asset.transferFrom(msg.sender, address(this), assets), "USDC transfer failed");
        totalSupply += shares;
        balanceOf[receiver] += shares;

        emit Transfer(address(0), receiver, shares);
        emit Deposit(msg.sender, receiver, assets, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
        require(assets > 0, "Zero assets");
        shares = convertToShares(assets);
        require(shares > 0, "Zero shares");
        if (msg.sender != owner) {
            uint256 allowed = allowance[owner][msg.sender];
            require(allowed >= shares, "Insufficient share allowance");
            allowance[owner][msg.sender] = allowed - shares;
        }
        require(balanceOf[owner] >= shares, "Insufficient pwUSDC shares");

        uint256 bal = asset.balanceOf(address(this));
        uint256 availableIdle = bal > accruedTreasuryFees ? bal - accruedTreasuryFees : 0;
        require(availableIdle >= assets, "Insufficient idle liquidity");

        balanceOf[owner] -= shares;
        totalSupply -= shares;

        require(asset.transfer(receiver, assets), "USDC transfer failed");
        emit Transfer(owner, address(0), shares);
        emit Withdraw(msg.sender, receiver, owner, assets, shares);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "Insufficient balance");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    // =========================================================================
    // 2. MARK-TO-MARKET ORACLE & TREASURY
    // =========================================================================

    function updateMarkPrice(bytes32 conditionId, uint256 anchorPrice) external onlyOracle {
        require(anchorPrice > 0 && anchorPrice <= PRICE_PRECISION, "Invalid price");
        marketMarks[conditionId] = MarkData({anchorPrice: uint128(anchorPrice), updatedAt: uint128(block.timestamp)});
        emit MarkPriceUpdated(conditionId, anchorPrice, block.timestamp);
    }

    function withdrawTreasuryFees(address to) external onlyOracle {
        require(to != address(0), "Zero address");
        uint256 amount = accruedTreasuryFees;
        require(amount > 0, "No fees");
        accruedTreasuryFees = 0;
        require(asset.transfer(to, amount), "Fee transfer failed");
        emit TreasuryFeesWithdrawn(to, amount);
    }

    function getMarkNotional(address user, bytes32 conditionId) public view returns (uint256) {
        MarkData memory m = marketMarks[conditionId];
        require(m.updatedAt > 0 && block.timestamp - m.updatedAt <= MAX_PRICE_AGE, "Stale mark price");
        return (uint256(positions[user][conditionId].anchorShares) * uint256(m.anchorPrice)) / PRICE_PRECISION;
    }

    function availableCredit(address user, bytes32 conditionId) public view returns (uint256) {
        Position memory p = positions[user][conditionId];
        uint256 liveNotional = getMarkNotional(user, conditionId);
        return liveNotional > p.usdcDebt ? liveNotional - p.usdcDebt : 0;
    }

    // =========================================================================
    // 3. GASLESS ENTRY & TRUSTLESS ATOMIC CTFEXCHANGE SETTLEMENT
    // =========================================================================

    function _executeDepositAndActivate(address user, bytes32 conditionId, uint256 yesTokenId, uint128 amount)
        internal
    {
        require(amount > 0, "Zero amount");
        Position storage p = positions[user][conditionId];
        ctf.safeTransferFrom(user, address(this), yesTokenId, amount, "");
        p.anchorShares += amount;
        emit AnchorDeposited(user, conditionId, yesTokenId, amount);

        if (!p.feePaid) {
            require(asset.transferFrom(user, address(this), FLAT_FEE), "Flat 0.5c fee failed");
            p.feePaid = true;
            uint256 lpYield = (uint256(FLAT_FEE) * LP_FEE_BPS) / BPS_DENOM;
            accruedTreasuryFees += (uint256(FLAT_FEE) - lpYield);
            emit ServiceActivated(user, conditionId, FLAT_FEE, lpYield);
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

    function atomicSettleExchangeFill(
        address user,
        bytes32 conditionId,
        uint256 noTokenId,
        uint128 minNoSharesOut,
        uint128 maxUsdcSpend,
        bytes calldata exchangeCalldata
    ) external onlyOracle {
        Position storage p = positions[user][conditionId];
        require(p.feePaid, "Service not activated");
        require(minNoSharesOut > 0 && maxUsdcSpend > 0, "Zero fill");
        require(maxUsdcSpend <= availableCredit(user, conditionId), "Exceeds live mark notional");

        BalanceSnapshot memory beforeSnap =
            BalanceSnapshot({usdc: asset.balanceOf(address(this)), shares: ctf.balanceOf(address(this), noTokenId)});
        require(
            beforeSnap.usdc > accruedTreasuryFees && beforeSnap.usdc - accruedTreasuryFees >= maxUsdcSpend,
            "Insufficient pool USDC"
        );

        require(asset.approve(ctfExchange, maxUsdcSpend), "Exchange approve failed");
        (bool ok,) = ctfExchange.call(exchangeCalldata);
        require(ok, "CTFExchange atomic fill failed");
        require(asset.approve(ctfExchange, 0), "Approve reset failed");

        _finalizeAtomicFill(user, conditionId, noTokenId, minNoSharesOut, maxUsdcSpend, beforeSnap);
    }

    function _finalizeAtomicFill(
        address user,
        bytes32 conditionId,
        uint256 noTokenId,
        uint128 minNoSharesOut,
        uint128 maxUsdcSpend,
        BalanceSnapshot memory beforeSnap
    ) internal {
        BalanceSnapshot memory afterSnap = BalanceSnapshot({
            usdc: asset.balanceOf(address(this)), shares: ctf.balanceOf(address(this), noTokenId)
        });
        require(beforeSnap.usdc >= afterSnap.usdc && afterSnap.shares >= beforeSnap.shares, "Invalid deltas");

        uint256 actualUsdcSpent = beforeSnap.usdc - afterSnap.usdc;
        uint256 actualNoReceived = afterSnap.shares - beforeSnap.shares;
        require(actualUsdcSpent > 0 && actualUsdcSpent <= maxUsdcSpend, "Overspent USDC");
        require(actualNoReceived >= minNoSharesOut, "Insufficient NO shares received");

        Position storage p = positions[user][conditionId];
        p.pairedNoShares += uint128(actualNoReceived);
        p.usdcDebt += uint128(actualUsdcSpent);
        totalActiveDebt += actualUsdcSpent;

        emit AtomicFillSettled(user, conditionId, actualNoReceived, actualUsdcSpent, availableCredit(user, conditionId));
    }

    function mergePairedWings(bytes32 conditionId) external {
        Position storage p = positions[msg.sender][conditionId];
        uint128 pairs = p.anchorShares < p.pairedNoShares ? p.anchorShares : p.pairedNoShares;
        require(pairs > 0, "No paired wings");

        uint256[] memory partition = new uint256[](2);
        partition[0] = 1;
        partition[1] = 2;

        uint256 usdcBefore = asset.balanceOf(address(this));
        ctf.mergePositions(address(asset), bytes32(0), conditionId, partition, pairs);
        uint256 mergedUsdc = asset.balanceOf(address(this)) - usdcBefore;

        p.anchorShares -= pairs;
        p.pairedNoShares -= pairs;
        p.escrowedUsdc += uint120(mergedUsdc);

        uint256 debtRepaid = mergedUsdc < p.usdcDebt ? mergedUsdc : p.usdcDebt;
        if (debtRepaid > 0) {
            p.usdcDebt -= uint128(debtRepaid);
            uint256 activeReduction = debtRepaid <= totalActiveDebt ? debtRepaid : totalActiveDebt;
            totalActiveDebt -= activeReduction;
        }

        emit MergedAndSettled(msg.sender, conditionId, pairs, mergedUsdc);
    }

    function closeAndWithdraw(bytes32 conditionId, uint256 yesTokenId, uint256 noTokenId) external {
        Position storage p = positions[msg.sender][conditionId];
        uint256 remainingDebt = p.usdcDebt;
        uint256 escrowed = p.escrowedUsdc;

        if (escrowed < remainingDebt) {
            uint256 shortfall = remainingDebt - escrowed;
            require(asset.transferFrom(msg.sender, address(this), shortfall), "Debt repayment failed");
            escrowed += shortfall;
        }

        uint256 surplusUsdc = escrowed - remainingDebt;
        uint256 remainingYes = p.anchorShares;
        uint256 remainingNo = p.pairedNoShares;

        if (remainingDebt > 0) {
            uint256 activeReduction = remainingDebt <= totalActiveDebt ? remainingDebt : totalActiveDebt;
            totalActiveDebt -= activeReduction;
        }
        delete positions[msg.sender][conditionId];

        if (remainingYes > 0) {
            ctf.safeTransferFrom(address(this), msg.sender, yesTokenId, remainingYes, "");
        }
        if (remainingNo > 0) {
            ctf.safeTransferFrom(address(this), msg.sender, noTokenId, remainingNo, "");
        }
        if (surplusUsdc > 0) {
            require(asset.transfer(msg.sender, surplusUsdc), "Surplus transfer failed");
        }

        emit PositionClosed(msg.sender, conditionId, remainingYes, remainingNo, surplusUsdc);
    }
}
