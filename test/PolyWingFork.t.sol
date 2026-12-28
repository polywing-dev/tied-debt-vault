// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/PolyWingVault.sol";

contract PolyWingForkTest is Test {
    address constant REAL_CTF = 0x4D97DCd97eC945f40cF65F87097ACe5EA0476045;
    address constant REAL_USDC_E = 0x2791Bca1f2de4661ED88A30C99A7a9449Aa84174;
    address constant REAL_CTF_EXCHANGE = 0x4bFb41d5B3570DeFd03C39a9A4D8dE6Bd8B8982E;

    PolyWingVault vault;
    address keeper = address(0x9999);

    function setUp() public {
        vault = new PolyWingVault(REAL_CTF, REAL_USDC_E, REAL_CTF_EXCHANGE, keeper);
    }

    function testForkWiringCompiles() public view {
        assertEq(address(vault.ctf()), REAL_CTF);
        assertEq(address(vault.asset()), REAL_USDC_E);
        assertEq(vault.ctfExchange(), REAL_CTF_EXCHANGE);
        assertEq(vault.oracleKeeper(), keeper);
    }
}
