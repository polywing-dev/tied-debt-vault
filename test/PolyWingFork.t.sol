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

    function balanceOf(address owner, uint256 id) external view returns (uint256);
    function setApprovalForAll(address operator, bool approved) external;
}

contract PolyWingForkTest is Test {
    // Live Polygon Mainnet Polymarket & Circle USDC.e addresses
    address constant REAL_CTF = 0x4D97DCd97eC945f40cF65F87097ACe5EA0476045;
    address constant REAL_USDC_E = 0x2791Bca1f2de4661ED88A30C99A7a9449Aa84174;

    IRealPolymarketCTF ctf = IRealPolymarketCTF(REAL_CTF);
    IERC20 usdc = IERC20(REAL_USDC_E);
    PolyWingVault vault;

    address keeper = address(0x9999);
    address lp = address(0x8888);
    address trader = address(0x1234);

    // Real Polymarket conditionId (or any prepared condition on Polygon CTF)
    bytes32 conditionId;
    uint256 yesTokenId;
    uint256 noTokenId;

    function _binaryPartition() internal pure returns (uint256[] memory p) {
        p = new uint256[](2);
        p[0] = 1;
        p[1] = 2;
    }

    function setUp() public {
        // Connect to Polygon Mainnet RPC via Foundry fork
        string memory rpc = vm.envOr("POLYGON_RPC_URL", string("https://polygon-bor-rpc.publicnode.com"));
        vm.createSelectFork(rpc);

        vault = new PolyWingVault(REAL_CTF, REAL_USDC_E, keeper);

        // Prepare a fresh binary condition directly on Polymarket's live CTF contract
        bytes32 questionId = keccak256("POLYWING_FORK_TEST_2026");
        (bool ok,) =
            REAL_CTF.call(abi.encodeWithSignature("prepareCondition(address,bytes32,uint256)", keeper, questionId, 2));
        require(ok, "prepareCondition failed");

        conditionId = keccak256(abi.encodePacked(keeper, questionId, uint256(2)));
        bytes32 yesCol = ctf.getCollectionId(bytes32(0), conditionId, 1);
        bytes32 noCol = ctf.getCollectionId(bytes32(0), conditionId, 2);
        yesTokenId = ctf.getPositionId(REAL_USDC_E, yesCol);
        noTokenId = ctf.getPositionId(REAL_USDC_E, noCol);

        // Fund LP with 1,000 real USDC.e using Foundry deal()
        deal(REAL_USDC_E, lp, 1_000_000_000);
        vm.startPrank(lp);
        usdc.approve(address(vault), type(uint256).max);
        vault.supplyUsdcLiquidity(1_000_000_000);
        vm.stopPrank();

        // Fund trader with 50 real USDC.e and split $10 into 10 real YES + 10 real NO shares on Polymarket CTF
        deal(REAL_USDC_E, trader, 50_000_000);
        vm.startPrank(trader);
        usdc.approve(REAL_CTF, type(uint256).max);
        usdc.approve(address(vault), type(uint256).max);
        ctf.splitPosition(REAL_USDC_E, bytes32(0), conditionId, _binaryPartition(), 10_000_000);
        ctf.setApprovalForAll(address(vault), true);
        vm.stopPrank();
    }

    function testForkLivePolymarketMergeAndDynamicCredit() public {
        // Verify trader holds 10 real YES and 10 real NO shares on Polygon Mainnet CTF
        assertEq(ctf.balanceOf(trader, yesTokenId), 10_000_000);
        assertEq(ctf.balanceOf(trader, noTokenId), 10_000_000);

        // 1. Trader deposits 10 real YES shares into PolyWingVault and pays flat $0.005 USDC.e fee
        vm.startPrank(trader);
        vault.depositAnchor(conditionId, yesTokenId, 10_000_000);
        vault.activateService(conditionId);
        vm.stopPrank();

        // 2. Keeper updates mark price to $0.944 -> first 5 NO fill settles for $4.72 USDC.e
        vm.prank(keeper);
        vault.updateMarkPrice(conditionId, 944_000);

        vm.prank(trader);
        vault.settleLimitFill(conditionId, noTokenId, 5_000_000, 4_720_000);

        // 3. YES drops to $0.850 -> remaining credit shrinks to $3.78 -> second 5 NO fill settles for $3.78
        vm.prank(keeper);
        vault.updateMarkPrice(conditionId, 850_000);

        vm.startPrank(trader);
        vault.settleLimitFill(conditionId, noTokenId, 5_000_000, 3_780_000);
        assertEq(vault.availableCredit(trader, conditionId), 0);

        // 4. Merge real YES + NO shares on Polymarket's live CTF -> unlocks 10.00 real USDC.e!
        vault.mergePairedWings(conditionId);
        vault.closeAndWithdraw(conditionId, yesTokenId, noTokenId);
        vm.stopPrank();

        // Trader started with 50.00 USDC.e, spent $10 splitting + $0.005 fee, received $4.72 + $3.78 + $1.50 = 49.995 USDC.e
        assertEq(usdc.balanceOf(trader), 49_995_000);
        assertEq(vault.accruedProtocolFees(), 5_000);
    }
}
