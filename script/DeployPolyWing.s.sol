// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import "../src/PolyWingVault.sol";

contract DeployPolyWing is Script {
    // Polygon Mainnet Polymarket ConditionalTokens, Circle USDC.e, & CTFExchange
    address constant POLYGON_CTF = 0x4D97DCd97eC945f40cF65F87097ACe5EA0476045;
    address constant POLYGON_USDC_E = 0x2791Bca1f2de4661ED88A30C99A7a9449Aa84174;
    address constant POLYGON_CTF_EXCHANGE = 0x4bFb41d5B3570DeFd03C39a9A4D8dE6Bd8B8982E;

    function run() external returns (PolyWingVault vault) {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address keeper = vm.envOr("ORACLE_KEEPER", vm.addr(deployerKey));

        vm.startBroadcast(deployerKey);
        vault = new PolyWingVault(POLYGON_CTF, POLYGON_USDC_E, POLYGON_CTF_EXCHANGE, keeper);
        vm.stopBroadcast();

        console.log("PolyWingVault deployed at:", address(vault));
        console.log("Oracle Keeper set to:     ", keeper);
    }
}
