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
}

contract TiedDebtVaultTest is Test {
    MockERC20 public anchorWing;
    MockERC20 public scalpWing;
    TiedDebtVault public vault;
    address public user;

    function setUp() external {
        anchorWing = new MockERC20(1_000_000_000_000);
        scalpWing = new MockERC20(1_000_000_000_000);
        vault = new TiedDebtVault(address(anchorWing), address(scalpWing));
        user = address(1);

        anchorWing.approve(address(vault), type(uint256).max);
        vault.openVault(11_110_000);
        vault.unlockCredit();
        vault.drawDebt(9_850_000, 1_255_000);
        scalpWing.transfer(address(vault), 10_000_000_000);
    }

    function test_successfulCloseScalp() external {
        vm.prank(user);
        vault.closeScalp(9_855_000);
        assert_eq(vault.userTiedDebt(user), 0);
        assert_eq(anchorWing.balanceOf(user), 11_110_000);
    }

    function test_panicSellBelowDebtReverts() external {
        vm.prank(user);
        vm.expectRevert("Sale proceeds insufficient");
        vault.closeScalp(9_854_999);
    }
}
