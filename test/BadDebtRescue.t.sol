// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "forge-std/Test.sol";
import "../src/BadDebtRescue.sol";
import {IMorpho, IMorphoStaticTyping, MarketParams, Id} from "@morpho-blue/interfaces/IMorpho.sol";

contract BadDebtRescueTest is Test {
    address constant MORPHO_ADDR = 0x68e37dE8d93d3496ae143F2E900490f6280C57cD;
    address constant AVLT = 0xd0Ee0CF300DFB598270cd7F4D0c6E0D8F6e13f29;
    address constant USDT0 = 0xB8CE59FC3717ada4C02eaDF9682A9e934F625ebb;
    address constant MORPHO_ORACLE = 0xf3fAf23D8485bC0B37e15E3CF28E178330F05b0a;
    address constant IRM = 0xD4a426F010986dCad727e8dd6eed44cA4A9b7483;
    uint256 constant LLTV = 915000000000000000;
    address constant VAULT = 0x242572d6f1AF7111bcA807ECDd0f74108cEAeD5d;

    address BORROWER;
    address SUPPLIER_EOA;
    address SUPPLIER_VAULT;

    BadDebtRescue rescue;
    IMorphoStaticTyping morpho;
    MarketParams mp;
    Id marketId;

    function setUp() public {
        // Fixture accounts must own the corresponding positions on this local fork.
        BORROWER = vm.envAddress("RESCUE_FORK_BORROWER");
        SUPPLIER_EOA = vm.envAddress("RESCUE_FORK_SUPPLIER_EOA");
        SUPPLIER_VAULT = vm.envAddress("RESCUE_FORK_SUPPLIER_VAULT");

        vm.createSelectFork(vm.envString("HYPEREVM_RPC_URL"));
        rescue = new BadDebtRescue(MORPHO_ADDR);
        morpho = IMorphoStaticTyping(MORPHO_ADDR);
        mp = MarketParams(USDT0, AVLT, MORPHO_ORACLE, IRM, LLTV);
        marketId = Id.wrap(keccak256(abi.encode(mp)));
    }

    /// Prove the flow works with a direct Morpho supplier (mock — deal USDT + supply)
    function test_directSupplier_mock() public {
        (, uint128 bs, uint128 coll) = morpho.position(marketId, BORROWER);
        (,, uint128 tba, uint128 tbs,,) = morpho.market(marketId);
        uint256 debt = uint256(bs) * uint256(tba) / uint256(tbs);

        // Create a mock direct supplier with enough supply
        address supplier = makeAddr("directSupplier");
        deal(USDT0, supplier, debt * 2);
        vm.startPrank(supplier);
        IERC20(USDT0).approve(MORPHO_ADDR, type(uint256).max);
        IMorpho(MORPHO_ADDR).supply(mp, debt * 2, 0, supplier, "");
        IMorpho(MORPHO_ADDR).setAuthorization(address(rescue), true);
        vm.stopPrank();

        // Borrower authorizes
        vm.prank(BORROWER);
        IMorpho(MORPHO_ADDR).setAuthorization(address(rescue), true);
        vm.prank(BORROWER);
        rescue.authorizeBorrower(marketId, type(uint256).max);

        uint256 avltB = IERC20(AVLT).balanceOf(BORROWER);
        uint256 avltS = IERC20(AVLT).balanceOf(supplier);

        rescue.rescueDirect(mp, BORROWER, supplier);

        uint256 gotB = IERC20(AVLT).balanceOf(BORROWER) - avltB;
        uint256 gotS = IERC20(AVLT).balanceOf(supplier) - avltS;

        console.log("=== Direct supplier (mock) ===");
        console.log("Borrower got:", gotB / 1e6, "AVLT");
        console.log("Supplier got:", gotS / 1e6, "AVLT");

        (, uint128 bsAfter, uint128 cAfter) = morpho.position(marketId, BORROWER);
        assertEq(uint256(bsAfter), 0, "debt should be 0");
        assertEq(uint256(cAfter), 0, "collateral should be 0");
        assertTrue(gotB > 0, "borrower got nothing");
        assertTrue(gotS > 0, "supplier got nothing");
    }

    /// Test with the real direct EOA supplier ($5.6K)
    function test_directSupplier_real() public {
        (uint256 supplierShares,,) = morpho.position(marketId, SUPPLIER_EOA);
        (uint128 tsa, uint128 tss,,,,) = morpho.market(marketId);
        uint256 supplierValue = supplierShares * uint256(tsa) / uint256(tss);
        console.log("Real supplier value: $", supplierValue / 1e6);

        vm.prank(BORROWER);
        IMorpho(MORPHO_ADDR).setAuthorization(address(rescue), true);
        vm.prank(BORROWER);
        rescue.authorizeBorrower(marketId, type(uint256).max);

        vm.prank(SUPPLIER_EOA);
        IMorpho(MORPHO_ADDR).setAuthorization(address(rescue), true);

        uint256 avltB = IERC20(AVLT).balanceOf(BORROWER);
        uint256 avltS = IERC20(AVLT).balanceOf(SUPPLIER_EOA);

        rescue.rescueDirect(mp, BORROWER, SUPPLIER_EOA);

        uint256 gotB = IERC20(AVLT).balanceOf(BORROWER) - avltB;
        uint256 gotS = IERC20(AVLT).balanceOf(SUPPLIER_EOA) - avltS;

        console.log("=== Direct supplier (real EOA) ===");
        console.log("Borrower got:", gotB / 1e6, "AVLT (partial equity)");
        console.log("Supplier got:", gotS / 1e6, "AVLT");

        // Borrower should have remaining position (supplier only covers ~$5.6K of $164K debt)
        (, uint128 bsRemain, uint128 cRemain) = morpho.position(marketId, BORROWER);
        (,, uint128 tba2, uint128 tbs2,,) = morpho.market(marketId);
        uint256 remainDebt = uint256(bsRemain) * uint256(tba2) / uint256(tbs2);
        console.log("Remaining: %s AVLT / $%s debt", uint256(cRemain)/1e6, remainDebt/1e6);
    }

    /// Vault supplier: full unwind via forceDeallocate
    function test_vaultSupplier() public {
        (, uint128 bs, uint128 coll) = morpho.position(marketId, BORROWER);

        // Borrower authorizes
        vm.prank(BORROWER);
        IMorpho(MORPHO_ADDR).setAuthorization(address(rescue), true);
        vm.prank(BORROWER);
        rescue.authorizeBorrower(marketId, type(uint256).max);

        // Supplier approves vault shares
        uint256 supplierVaultBal = IERC20(VAULT).balanceOf(SUPPLIER_VAULT);
        vm.prank(SUPPLIER_VAULT);
        IERC20(VAULT).approve(address(rescue), supplierVaultBal);

        uint256 avltB = IERC20(AVLT).balanceOf(BORROWER);
        uint256 avltS = IERC20(AVLT).balanceOf(SUPPLIER_VAULT);

        rescue.rescueVault(mp, BORROWER, SUPPLIER_VAULT, VAULT, 0);

        uint256 gotB = IERC20(AVLT).balanceOf(BORROWER) - avltB;
        uint256 gotS = IERC20(AVLT).balanceOf(SUPPLIER_VAULT) - avltS;

        console.log("=== Vault supplier ===");
        console.log("Borrower got:", gotB / 1e6, "AVLT");
        console.log("Supplier got:", gotS / 1e6, "AVLT");
        console.log("Total:", (gotB + gotS) / 1e6, "AVLT");

        (, uint128 bsAfter, uint128 cAfter) = morpho.position(marketId, BORROWER);
        assertEq(uint256(bsAfter), 0, "debt should be 0");
        assertEq(uint256(cAfter), 0, "collateral should be 0");
        assertTrue(gotB > 0, "borrower got nothing");
        assertTrue(gotS > 0, "supplier got nothing");
    }

    /// Vault supplier: Case B — borrower larger, partial unwind
    function test_vaultSupplier_borrowerLarger() public {
        (,, uint128 tba, uint128 tbs,,) = morpho.market(marketId);

        // Borrower authorizes full
        vm.prank(BORROWER);
        IMorpho(MORPHO_ADDR).setAuthorization(address(rescue), true);
        vm.prank(BORROWER);
        rescue.authorizeBorrower(marketId, type(uint256).max);

        // Supplier approves only ~$10K of vault shares (borrower has ~$164K debt)
        uint256 supplierVaultBal = IERC20(VAULT).balanceOf(SUPPLIER_VAULT);
        uint256 partialShares = supplierVaultBal / 100; // ~$10K
        vm.prank(SUPPLIER_VAULT);
        IERC20(VAULT).approve(address(rescue), partialShares);

        uint256 avltB = IERC20(AVLT).balanceOf(BORROWER);
        uint256 avltS = IERC20(AVLT).balanceOf(SUPPLIER_VAULT);

        rescue.rescueVault(mp, BORROWER, SUPPLIER_VAULT, VAULT, partialShares);

        uint256 gotB = IERC20(AVLT).balanceOf(BORROWER) - avltB;
        uint256 gotS = IERC20(AVLT).balanceOf(SUPPLIER_VAULT) - avltS;

        console.log("=== Vault: borrower larger (partial) ===");
        console.log("Borrower got:", gotB / 1e6, "AVLT (partial equity)");
        console.log("Supplier got:", gotS / 1e6, "AVLT");

        // Borrower should have remaining position
        (, uint128 bsRemain, uint128 cRemain) = morpho.position(marketId, BORROWER);
        assertTrue(bsRemain > 0, "debt should remain");
        assertTrue(cRemain > 0, "collateral should remain");
        uint256 remainDebt = uint256(bsRemain) * uint256(tba) / uint256(tbs);
        console.log("Remaining:", uint256(cRemain) / 1e6, "AVLT, debt:", remainDebt / 1e6);
    }

    /// Vault supplier: Case C — underwater revert
    function test_vaultSupplier_underwater_reverts() public {
        vm.prank(BORROWER);
        IMorpho(MORPHO_ADDR).setAuthorization(address(rescue), true);
        vm.prank(BORROWER);
        rescue.authorizeBorrower(marketId, type(uint256).max);

        uint256 supplierVaultBal = IERC20(VAULT).balanceOf(SUPPLIER_VAULT);
        vm.prank(SUPPLIER_VAULT);
        IERC20(VAULT).approve(address(rescue), supplierVaultBal);

        // Mock oracle to make borrower underwater
        vm.mockCall(MORPHO_ORACLE, abi.encodeWithSignature("price()"),
            abi.encode(uint256(500000000000000000000000000000000000)));

        vm.expectRevert(BadDebtRescue.BorrowerUnderwater.selector);
        rescue.rescueVault(mp, BORROWER, SUPPLIER_VAULT, VAULT, 0);
    }

    /// Direct supplier: Case C — underwater revert
    function test_directSupplier_underwater_reverts() public {
        address supplier = makeAddr("supplier");
        deal(USDT0, supplier, 200_000e6);
        vm.startPrank(supplier);
        IERC20(USDT0).approve(MORPHO_ADDR, type(uint256).max);
        IMorpho(MORPHO_ADDR).supply(mp, 200_000e6, 0, supplier, "");
        IMorpho(MORPHO_ADDR).setAuthorization(address(rescue), true);
        vm.stopPrank();

        vm.prank(BORROWER);
        IMorpho(MORPHO_ADDR).setAuthorization(address(rescue), true);
        vm.prank(BORROWER);
        rescue.authorizeBorrower(marketId, type(uint256).max);

        vm.mockCall(MORPHO_ORACLE, abi.encodeWithSignature("price()"),
            abi.encode(uint256(500000000000000000000000000000000000)));

        vm.expectRevert(BadDebtRescue.BorrowerUnderwater.selector);
        rescue.rescueDirect(mp, BORROWER, supplier);
    }
}
