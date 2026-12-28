// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/PolyWingVault.sol";

contract MockUSDC {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "Insufficient USDC");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(balanceOf[from] >= amount, "Insufficient USDC");
        require(allowance[from][msg.sender] >= amount, "No allowance");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract MockPolymarketCTF {
    MockUSDC public usdc;
    mapping(address => mapping(uint256 => uint256)) public balanceOf;
    mapping(address => mapping(address => bool)) public isApprovedForAll;

    constructor(address _usdc) {
        usdc = MockUSDC(_usdc);
    }

    function mintShares(address to, uint256 tokenId, uint256 amount) external {
        balanceOf[to][tokenId] += amount;
    }

    function setApprovalForAll(address operator, bool approved) external {
        isApprovedForAll[msg.sender][operator] = approved;
    }

    function safeTransferFrom(address from, address to, uint256 id, uint256 value, bytes calldata data) external {
        require(from == msg.sender || isApprovedForAll[from][msg.sender], "Not approved");
        require(balanceOf[from][id] >= value, "Insufficient shares");
        balanceOf[from][id] -= value;
        balanceOf[to][id] += value;

        if (to.code.length > 0) {
            bytes4 retval = PolyWingVault(to).onERC1155Received(msg.sender, from, id, value, data);
            require(retval == PolyWingVault.onERC1155Received.selector, "Rejected ERC1155");
        }
    }

    function mergePositions(address, bytes32, bytes32, uint256[] calldata, uint256 amount) external {
        require(balanceOf[msg.sender][1] >= amount && balanceOf[msg.sender][2] >= amount, "Missing pair");
        balanceOf[msg.sender][1] -= amount;
        balanceOf[msg.sender][2] -= amount;
        usdc.mint(msg.sender, amount);
    }
}

contract PolyWingVaultTest is Test {
    MockUSDC usdc;
    MockPolymarketCTF ctf;
    PolyWingVault vault;

    address keeper = address(0x9999);
    address treasury = address(0x7777);
    uint256 traderPk = 0xA11CE;
    address lp = address(0x8888);
    address trader;
    bytes32 conditionId = keccak256("CUBA_DEC_31_2026");
    uint256 constant YES_ID = 1;
    uint256 constant NO_ID = 2;

    function setUp() public {
        trader = vm.addr(traderPk);
        usdc = new MockUSDC();
        ctf = new MockPolymarketCTF(address(usdc));
        vault = new PolyWingVault(address(ctf), address(usdc), keeper);

        usdc.mint(lp, 1_000_000_000);
        vm.startPrank(lp);
        usdc.approve(address(vault), type(uint256).max);
        vault.supplyUsdcLiquidity(1_000_000_000);
        vm.stopPrank();

        ctf.mintShares(trader, YES_ID, 10_000_000);
        usdc.mint(trader, 50_000_000);

        vm.startPrank(trader);
        ctf.setApprovalForAll(address(vault), true);
        usdc.approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    function testGaslessEIP712DepositAndFeeSweep() public {
        uint128 amount = 10_000_000;
        uint256 nonce = vault.nonces(trader);
        uint256 deadline = block.timestamp + 1 hours;

        bytes32 structHash = keccak256(
            abi.encode(vault.DEPOSIT_ACTIVATE_TYPEHASH(), trader, conditionId, YES_ID, amount, nonce, deadline)
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", vault.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(traderPk, digest);

        vm.prank(keeper);
        vault.depositAndActivateWithSig(trader, conditionId, YES_ID, amount, deadline, v, r, s);

        assertEq(vault.nonces(trader), 1);
        assertEq(vault.accruedProtocolFees(), 5_000);

        vm.prank(keeper);
        vm.expectRevert("Invalid EIP-712 signature");
        vault.depositAndActivateWithSig(trader, conditionId, YES_ID, amount, deadline, v, r, s);

        vm.prank(keeper);
        vault.withdrawProtocolFees(treasury);
        assertEq(usdc.balanceOf(treasury), 5_000);
        assertEq(vault.accruedProtocolFees(), 0);
    }

    function testDynamicPartialFillsUpTo85PercentNotional() public {
        // 1. Trader deposits 10 YES ($10.00 initial) and pays flat $0.005 service fee once
        vm.startPrank(trader);
        vault.depositAnchor(conditionId, YES_ID, 10_000_000);
        vault.activateService(conditionId);
        vm.stopPrank();

        assertEq(vault.accruedProtocolFees(), 5_000);

        // 2. YES drops to $0.944 ($9.44 notional). First resting NO limit fill scoops 5 NO shares for $4.72
        vm.prank(keeper);
        vault.updateMarkPrice(conditionId, 944_000);
        ctf.mintShares(trader, NO_ID, 5_000_000);

        vm.prank(trader);
        vault.settleLimitFill(conditionId, NO_ID, 5_000_000, 4_720_000);
        assertEq(vault.availableCredit(trader, conditionId), 4_720_000); // $9.44 - $4.72 = $4.72 left

        // 3. Before next fill arrives, YES drops further to $0.85 ($8.50 notional = 85% of original $10)
        vm.prank(keeper);
        vault.updateMarkPrice(conditionId, 850_000);

        // Dynamic remaining credit automatically adjusts to $8.50 - $4.72 = $3.78
        assertEq(vault.availableCredit(trader, conditionId), 3_780_000);

        // Trying to fill $4.00 reverts; filling the exact dynamic $3.78 (for 5 NO shares) succeeds
        ctf.mintShares(trader, NO_ID, 5_000_000);
        vm.startPrank(trader);
        vm.expectRevert("Fill exceeds live mark notional");
        vault.settleLimitFill(conditionId, NO_ID, 5_000_000, 4_000_000);

        vault.settleLimitFill(conditionId, NO_ID, 5_000_000, 3_780_000);
        assertEq(vault.availableCredit(trader, conditionId), 0); // 100% of live 85% notional utilized

        // 4. Merge all 10 paired YES+NO shares -> unlocks $10.00 USDC, repays $8.50 debt, returns $1.50 surplus
        vault.mergePairedWings(conditionId);
        vault.closeAndWithdraw(conditionId, YES_ID, NO_ID);
        vm.stopPrank();

        // Protocol kept full $0.005 flat fee; trader received $4.72 + $3.78 + $1.50 = $10.00 minus $0.005 fee
        assertEq(vault.accruedProtocolFees(), 5_000);
        assertEq(usdc.balanceOf(trader), 59_995_000);
    }
}
