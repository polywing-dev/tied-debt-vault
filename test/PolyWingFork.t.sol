// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/PolyWingVault.sol";

interface IRealPolymarketCTF is IConditionalTokens {
    function splitPosition(
        address collateralToken,
        bytes32 parentCollectionId,
        bytes32 conditionId,
        uint256[] calldata partition,
        uint256 amount
    ) external;

    function getCollectionId(bytes32 parentCollectionId, bytes32 conditionId, uint256 indexSet)
        external
        view
        returns (bytes32);

    function getPositionId(address collateralToken, bytes32 collectionId) external pure returns (uint256);

    function setApprovalForAll(address operator, bool approved) external;
}

contract PolyWingForkTest is Test {
    address constant REAL_CTF = 0x4D97DCd97eC945f40cF65F87097ACe5EA0476045;
    address constant REAL_USDC_E = 0x2791Bca1f2de4661ED88A30C99A7a9449Aa84174;
    address constant REAL_CTF_EXCHANGE = 0x4bFb41d5B3570DeFd03C39a9A4D8dE6Bd8B8982E;

    IRealPolymarketCTF ctf = IRealPolymarketCTF(REAL_CTF);
    IERC20 usdc = IERC20(REAL_USDC_E);

    address keeper = address(0x9999);
    address lp = address(0x8888);
    uint256 traderPk = 0x123456789ABCDEF;
    address trader;

    function _binaryPartition() internal pure returns (uint256[] memory p) {
        p = new uint256[](2);
        p[0] = 1;
        p[1] = 2;
    }

    function testForkLivePolymarketFullLifecycleAndInvariant() public {
        if (!vm.envOr("RUN_FORK_TESTS", false)) {
            return;
        }

        string memory defaultRpc = string.concat("https://polygon-bor-rpc.", "publicnode.com");
        vm.createSelectFork(vm.envOr("POLYGON_RPC_URL", defaultRpc));

        trader = vm.addr(traderPk);
        PolyWingVault vault = new PolyWingVault(REAL_CTF, REAL_USDC_E, REAL_CTF_EXCHANGE, keeper);

        // 1. Prepare a binary condition directly on Polygon Mainnet's live Polymarket CTF
        bytes32 questionId = keccak256("POLYWING_MAINNET_FORK_FULL_E2E_V2");
        (bool ok,) =
            REAL_CTF.call(abi.encodeWithSignature("prepareCondition(address,bytes32,uint256)", keeper, questionId, 2));
        require(ok, "prepareCondition failed");

        bytes32 conditionId = keccak256(abi.encodePacked(keeper, questionId, uint256(2)));
        uint256 yesTokenId = ctf.getPositionId(REAL_USDC_E, ctf.getCollectionId(bytes32(0), conditionId, 1));
        uint256 noTokenId = ctf.getPositionId(REAL_USDC_E, ctf.getCollectionId(bytes32(0), conditionId, 2));

        // 2. Transfer real USDC.e from Polymarket's live CTFExchange contract on the fork
        vm.startPrank(REAL_CTF_EXCHANGE);
        usdc.transfer(lp, 1_000_000_000);
        usdc.transfer(trader, 50_000_000);
        vm.stopPrank();

        // 3. LP deposits 1,000 real USDC.e into ERC-4626 pwUSDC vault
        vm.startPrank(lp);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(1_000_000_000, lp);
        vm.stopPrank();

        // 4. Trader splits $10.00 USDC.e into 10 live YES + 10 live NO shares on Polymarket CTF
        vm.startPrank(trader);
        usdc.approve(REAL_CTF, type(uint256).max);
        usdc.approve(address(vault), type(uint256).max);
        ctf.splitPosition(REAL_USDC_E, bytes32(0), conditionId, _binaryPartition(), 10_000_000);
        ctf.setApprovalForAll(address(vault), true);
        vm.stopPrank();

        // 5. Trader signs gasless EIP-712 DepositAndActivate message (0 POL gas needed)
        uint128 amount = 10_000_000;
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 structHash = keccak256(
            abi.encode(vault.DEPOSIT_ACTIVATE_TYPEHASH(), trader, conditionId, yesTokenId, amount, 0, deadline)
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", vault.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(traderPk, digest);

        vm.prank(keeper);
        vault.depositAndActivateWithSig(trader, conditionId, yesTokenId, amount, deadline, v, r, s);

        uint256 assetsBeforeMerge = vault.totalAssets();
        assertEq(assetsBeforeMerge, 1_000_004_000); // $1,000.000 + $0.004 LP fee yield
        assertEq(vault.accruedTreasuryFees(), 1_000); // $0.001 treasury cut

        // 6. Pair 10 NO shares & merge on live Polymarket CTF -> unlocks 10.00 real USDC.e
        vm.startPrank(trader);
        ctf.safeTransferFrom(trader, address(vault), noTokenId, 10_000_000, "");
        vault.mergePairedWings(conditionId);
        vm.stopPrank();

        // Verify totalAssets remains strictly invariant across mergePairedWings BEFORE closeAndWithdraw
        assertEq(vault.totalAssets(), assetsBeforeMerge);
    }
}
