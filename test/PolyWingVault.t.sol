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

contract MockCTFExchange {
    MockUSDC public usdc;
    MockPolymarketCTF public ctf;

    constructor(address _usdc, address _ctf) {
        usdc = MockUSDC(_usdc);
        ctf = MockPolymarketCTF(_ctf);
    }

    function fillOrder(uint256 noTokenId, uint256 noSharesOut, uint256 usdcCost) external {
        require(usdc.transferFrom(msg.sender, address(this), usdcCost), "Pull USDC failed");
        ctf.mintShares(msg.sender, noTokenId, noSharesOut);
    }
}

contract PolyWingVaultTest is Test {
    MockUSDC usdc;
    MockPolymarketCTF ctf;
    MockCTFExchange exchange;
    PolyWingVault vault;

    address keeper = address(0x9999);
    address treasury = address(0x7777);
    address lp = address(0x8888);

    uint256 traderPk = 0xA11CE;
    address trader;

    bytes32 conditionId = keccak256("CUBA_DEC_31_2026");
    uint256 constant YES_ID = 1;
    uint256 constant NO_ID = 2;

    function setUp() public {
        trader = vm.addr(traderPk);
        usdc = new MockUSDC();
        ctf = new MockPolymarketCTF(address(usdc));
        exchange = new MockCTFExchange(address(usdc), address(ctf));
        vault = new PolyWingVault(address(ctf), address(usdc), address(exchange), keeper);

        usdc.mint(lp, 1_000_000_000);
        vm.startPrank(lp);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(1_000_000_000, lp);
        vm.stopPrank();

        ctf.mintShares(trader, YES_ID, 10_000_000);
        usdc.mint(trader, 50_000_000);

        vm.startPrank(trader);
        ctf.setApprovalForAll(address(vault), true);
        usdc.approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    function testAtomicExchangeFillAndERC4626LPYield() public {
        vm.prank(trader);
        vault.depositAndActivate(conditionId, YES_ID, 10_000_000);

        assertEq(vault.convertToAssets(1_000_000_000), 1_000_004_000);
        assertEq(vault.accruedTreasuryFees(), 1_000);

        vm.prank(keeper);
        vault.updateMarkPrice(conditionId, 944_000);

        bytes memory fillCall1 = abi.encodeWithSelector(MockCTFExchange.fillOrder.selector, NO_ID, 5_000_000, 4_720_000);
        vm.prank(keeper);
        vault.atomicSettleExchangeFill(trader, conditionId, NO_ID, 5_000_000, 4_720_000, fillCall1);

        vm.prank(keeper);
        vault.updateMarkPrice(conditionId, 850_000);

        bytes memory fillCall2 = abi.encodeWithSelector(MockCTFExchange.fillOrder.selector, NO_ID, 5_000_000, 3_780_000);
        vm.prank(keeper);
        vault.atomicSettleExchangeFill(trader, conditionId, NO_ID, 5_000_000, 3_780_000, fillCall2);

        vm.startPrank(trader);
        vault.mergePairedWings(conditionId);
        vault.closeAndWithdraw(conditionId, YES_ID, NO_ID);
        vm.stopPrank();

        assertEq(usdc.balanceOf(trader), 59_995_000);

        uint256 lpShares = vault.balanceOf(lp);
        uint256 expectedLpAssets = vault.convertToAssets(lpShares);
        vm.prank(lp);
        vault.withdraw(expectedLpAssets, lp, lp);
        assertEq(usdc.balanceOf(lp), expectedLpAssets);

        vm.prank(keeper);
        vault.withdrawTreasuryFees(treasury);
        assertEq(usdc.balanceOf(treasury), 1_000);
    }
}
