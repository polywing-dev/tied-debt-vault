 // SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TiedDebtVault} from "../src/TiedDebtVault.sol";

contract MockERC20 {
    string public name = "MockERC20";
    string public symbol = "MOCK";
    uint8 public constant decimals = 6;
    uint256 public totalSupply;
    mapping(address => uint256) public balance;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    constructor(uint256 _initialSupply) {
        totalSupply = _initialSupply;
        balance[address(this)] = _initialSupply;
        emit Transfer(address(0), address(this), _initialSupply);
    }

    function transfer(address to, uint256 value) external returns (bool) {
        require(balance[msg.sender] >= value, "Insufficient balance");
        balance[msg.sender] -= value;
        balance[to] += value;
        emit Transfer(msg.sender, to, value);
        return true;
    }

    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        require(balance[from] >= value, "Insufficient balance");
        require(allowance[from][msg.sender] >= value, "Insufficient allowance");
        balance[from] -= value;
        balance[to] += value;
        emit Transfer(from, to, value);
        allowance[from][msg.sender] -= value;
        return true;
    }

    function approve(address spender, uint256 value) external returns (bool) {
        allowance[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balance[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function balanceOf(address account) external view returns (uint256) {
        return balance[account];
    }
}

contract TiedDebtVaultTest is Test {
    MockERC20 public anchorWing;
    MockERC20 public scalpWing;
    MockERC20 public usdc; // USDC mock
    TiedDebtVault public vault;
    address public user;

    function setUp() external {
        anchorWing = new MockERC20(1_000_000_000_000);
        scalpWing = new MockERC20(1_000_000_000_000);
        usdc = new MockERC20(10_000_000); // initial supply
        usdc.mint(address(vault), 10_000_000); // fund vault with USDC

        vault = new TiedDebtVault(address(anchorWing), address(scalpWing), address(usdc));
        user = address(1);

        // Fund user with 11,110,000 Anchor shares (11.11 * 1_000_000) and 10,000_000 Scalp tokens.
        anchorWing.mint(user, 11_110_000);
        scalpWing.mint(user, 10_000_000);

        // Mint USDC to user and approve vault for closeAnchor/closeScalp
        usdc.mint(user, 10_000_000);
        vm.prank(user);
        usdc.approve(address(vault), type(uint256).max);
        vm.stopPrank();

        // Reproduce the $10.00 / $0.005 / $9.85 example:
        // openVault(11_110_000), unlockCredit(), drawDebt(9_850_000, 1_255_000).
        vm.startPrank(user);
        anchorWing.approve(address(vault), type(uint256).max);
        vault.openVault(11_110_000);
        vault.unlockCredit();
        // Fund the vault with the Scalp tokens needed for the drawDebt transfer.
        scalpWing.mint(address(vault), 9_850_000);
        vault.drawDebt(9_850_000, 1_255_000);
        vm.stopPrank();
    }

    function test_exampleNumbers() external view {
        assertEq(vault.userAnchorShares(user), 11_110_000);
        assertEq(vault.userTiedDebt(user), 9_850_000);
    }

    function test_maxBorrowableIs9850000() external {
        vm.startPrank(user);
        vm.expectRevert();
        vault.drawDebt(9_850_001, 1_255_000);
        vm.stopPrank();
    }

    function test_successfulCloseScalp() external {
        vm.startPrank(user);
        vault.closeScalp(9_855_000);
        vm.stopPrank();
        assertEq(vault.userTiedDebt(user), 0);
        assertEq(anchorWing.balanceOf(user), 11_110_000);
    }

    function test_panicSellBelowDebtReverts() external {
        vm.startPrank(user);
        vm.expectRevert("Sale proceeds insufficient");
        vault.closeScalp(9_854_999);
        vm.stopPrank();
    }

    // New test for closeAnchor success
    function test_closeAnchor_success() external {
        vm.startPrank(user);
        vault.closeAnchor(9_855_000);
        vm.stopPrank();
        assertEq(vault.userAnchorShares(user), 0);
        assertEq(vault.userTiedDebt(user), 9_850_000);
        assertEq(vault.userEscrowedUsdc(user), 9_855_000);
        assertEq(usdc.balanceOf(user), 9_855_000);
    }

    function test_closeAnchor_revert_insufficientProceeds() external {
        vm.startPrank(user);
        vm.expectRevert("Insufficient proceeds for debt and fee");
        vault.closeAnchor(9_854_999);
        vm.stopPrank();
    }
}
