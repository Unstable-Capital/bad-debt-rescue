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

    // Real positions
    address BORROWER;
    address SUPPLIER;

    BadDebtRescue rescue;
    IMorphoStaticTyping morpho;
    MarketParams mp;
    Id marketId;

    function setUp() public {
        // Fixture accounts must own the corresponding positions on this local fork.
        BORROWER = vm.envAddress("RESCUE_FORK_BORROWER");
        SUPPLIER = vm.envAddress("RESCUE_FORK_SUPPLIER_VAULT");

        vm.createSelectFork(vm.envString("HYPEREVM_RPC_URL"));
        rescue = new BadDebtRescue(MORPHO_ADDR);
        morpho = IMorphoStaticTyping(MORPHO_ADDR);
        mp = MarketParams(USDT0, AVLT, MORPHO_ORACLE, IRM, LLTV);
        marketId = Id.wrap(keccak256(abi.encode(mp)));
    }

    function _authBoth(uint256 borrowAuth, uint256 supplyAuth) internal {
        vm.prank(BORROWER);
        IMorpho(MORPHO_ADDR).setAuthorization(address(rescue), true);
        vm.prank(BORROWER);
        rescue.authorizeBorrower(marketId, borrowAuth);

        vm.prank(SUPPLIER);
        IERC20(VAULT).approve(address(rescue), supplyAuth);
    }

    /// Case A: supplier larger → unwind full borrower
    function test_caseA_supplierLarger() public {
        (, uint128 bs, uint128 coll) = morpho.position(marketId, BORROWER);
        uint256 supplierVaultBal = IERC20(VAULT).balanceOf(SUPPLIER);

        _authBoth(type(uint256).max, supplierVaultBal);

        uint256 avltB = IERC20(AVLT).balanceOf(BORROWER);
        uint256 avltS = IERC20(AVLT).balanceOf(SUPPLIER);

        rescue.rescue(mp, BORROWER, SUPPLIER, VAULT, 0);

        uint256 gotB = IERC20(AVLT).balanceOf(BORROWER) - avltB;
        uint256 gotS = IERC20(AVLT).balanceOf(SUPPLIER) - avltS;

        console.log("=== Case A: supplier larger (full unwind) ===");
        console.log("Borrower got:", gotB / 1e6, "AVLT");
        console.log("Supplier got:", gotS / 1e6, "AVLT");

        (, uint128 bsAfter, uint128 cAfter) = morpho.position(marketId, BORROWER);
        assertEq(uint256(bsAfter), 0, "debt should be 0");
        assertEq(uint256(cAfter), 0, "collateral should be 0");
        assertTrue(gotB > 0, "borrower got nothing");
        assertTrue(gotS > 0, "supplier got nothing");

        console.log("Supplier remaining vault shares:", IERC20(VAULT).balanceOf(SUPPLIER) / 1e18);
    }

    /// Case B: borrower larger → unwind full supplier authorization
    function test_caseB_borrowerLarger() public {
        (, uint128 bs,) = morpho.position(marketId, BORROWER);
        (,, uint128 tba, uint128 tbs,,) = morpho.market(marketId);

        // Supplier authorizes only ~$10K of vault shares
        uint256 supplierVaultBal = IERC20(VAULT).balanceOf(SUPPLIER);
        uint256 partialShares = supplierVaultBal / 100; // ~$10K

        _authBoth(type(uint256).max, partialShares);

        uint256 avltB = IERC20(AVLT).balanceOf(BORROWER);
        uint256 avltS = IERC20(AVLT).balanceOf(SUPPLIER);

        rescue.rescue(mp, BORROWER, SUPPLIER, VAULT, partialShares);

        uint256 gotB = IERC20(AVLT).balanceOf(BORROWER) - avltB;
        uint256 gotS = IERC20(AVLT).balanceOf(SUPPLIER) - avltS;

        console.log("=== Case B: borrower larger ($10K supplier) ===");
        console.log("Borrower got:", gotB / 1e6, "AVLT (partial equity)");
        console.log("Supplier got:", gotS / 1e6, "AVLT");

        (, uint128 bsRemain, uint128 cRemain) = morpho.position(marketId, BORROWER);
        assertTrue(bsRemain > 0, "debt should remain");
        assertTrue(cRemain > 0, "collateral should remain");
        uint256 remainDebt = uint256(bsRemain) * uint256(tba) / uint256(tbs);
        console.log("Remaining: %s AVLT / $%s debt", uint256(cRemain)/1e6, remainDebt/1e6);
    }

    /// Case C: borrower underwater → revert
    function test_caseC_underwater_reverts() public {
        uint256 supplierVaultBal = IERC20(VAULT).balanceOf(SUPPLIER);
        _authBoth(type(uint256).max, supplierVaultBal);

        // Mock oracle to make borrower underwater
        vm.mockCall(
            MORPHO_ORACLE,
            abi.encodeWithSignature("price()"),
            abi.encode(uint256(500000000000000000000000000000000000)) // 0.5e36
        );

        vm.expectRevert(BadDebtRescue.BorrowerUnderwater.selector);
        rescue.rescue(mp, BORROWER, SUPPLIER, VAULT, 0);
    }
}
