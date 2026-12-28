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

    function mergePositions(
        address,
        bytes32,
        bytes32,
        uint256[] calldata,
        uint256 amount
    ) external {
        // Simulates Polymarket burning paired YES + NO tokens (ID 1 & 2) and releasing 1:1 USDC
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

    address trader = address(0x1234);
    bytes32 conditionId = keccak256("CUBA_DEC_31_2026");
    uint256 constant YES_ID = 1;
    uint256 constant NO_ID = 2;

    function setUp() public {
        usdc = new MockUSDC();
        ctf = new MockPolymarketCTF(address(usdc));
        vault = new PolyWingVault(address(ctf), address(usdc));

        // Seed vault with NO share liquidity for scalp wing draws
        ctf.mintShares(address(vault), NO_ID, 1_000_000_000);

        // Give trader 100 YES shares (100 * 1e6) and 100 USDC
        ctf.mintShares(trader, YES_ID, 100_000_000);
        usdc.mint(trader, 100_000_000);

        vm.startPrank(trader);
        ctf.setApprovalForAll(address(vault), true);
        usdc.approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    function testFullPairedLifecycleAndMergeSettlement() public {
        vm.startPrank(trader);

        // 1. Deposit 10.00 YES shares ($10 notional ceiling)
        vault.depositAnchor(conditionId, YES_ID, 10_000_000);

        // 2. Unlock credit line (books 0.005 USDC toll)
        vault.unlockCredit(conditionId);

        // 3. Draw 9.98 USDC-worth of credit (leaving 0.015 slippage buffer + 0.005 toll = 10.00)
        vault.drawDebt(conditionId, 9_980_000, 15_000);

        // 4. Withdraw 9.98 NO shares from vault
        vault.withdrawScalpWing(conditionId, NO_ID, 9_980_000);
        assertEq(ctf.balanceOf(trader, NO_ID), 9_980_000);

        // 5. Pair 9.98 YES + 9.98 NO via Polymarket CTF mergePositions() -> unlocks 9.98 USDC inside vault
        vault.mergeAndSettle(conditionId, NO_ID, 9_980_000);

        // 6. Settle remaining 0.005 USDC toll and reclaim leftover 0.02 YES anchor shares
        vault.closeAndWithdraw(conditionId, YES_ID);

        // Trader started with 100 YES, deposited 10 YES, merged 9.98 YES -> ends with 90.02 YES
        assertEq(ctf.balanceOf(trader, YES_ID), 90_020_000);
        // Trader started with 100 USDC, paid only the 0.005 USDC unlock fee -> ends with 99.995 USDC
        assertEq(usdc.balanceOf(trader), 99_995_000);

        vm.stopPrank();
    }

    function testCannotDoubleDrawBeyondDebt() public {
        vm.startPrank(trader);
        vault.depositAnchor(conditionId, YES_ID, 10_000_000);
        vault.unlockCredit(conditionId);
        vault.drawDebt(conditionId, 5_000_000, 1_000_000);

        vault.withdrawScalpWing(conditionId, NO_ID, 5_000_000);

        // Attempting to draw even 1 more unit must revert
        vm.expectRevert("Exceeds drawn credit");
        vault.withdrawScalpWing(conditionId, NO_ID, 1);
        vm.stopPrank();
    }
}
