// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;
import "forge-std/Test.sol";
import {IMorpho, MarketParams} from "@morpho-blue/interfaces/IMorpho.sol";

interface IERC20x {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

interface IVault {
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
    function maxRedeem(address) external view returns (uint256);
}

contract VaultRedeemTest is Test {
    address constant MORPHO = 0x68e37dE8d93d3496ae143F2E900490f6280C57cD;
    address constant VAULT = 0x242572d6f1AF7111bcA807ECDd0f74108cEAeD5d;
    address constant USDT0 = 0xB8CE59FC3717ada4C02eaDF9682A9e934F625ebb;
    address constant AVLT = 0xd0Ee0CF300DFB598270cd7F4D0c6E0D8F6e13f29;
    address constant ORACLE = 0xf3fAf23D8485bC0B37e15E3CF28E178330F05b0a;
    address constant IRM_ADDR = 0xD4a426F010986dCad727e8dd6eed44cA4A9b7483;
    uint256 constant LLTV = 915000000000000000;

    address SUPPLIER;

    function setUp() public {
        // Fixture accounts must own the corresponding positions on this local fork.
        SUPPLIER = vm.envAddress("RESCUE_FORK_SUPPLIER_VAULT");

        vm.createSelectFork(vm.envString("HYPEREVM_RPC_URL"));
    }

    function test_redeemAfterSupplyingLiquidity() public {
        MarketParams memory mp = MarketParams(USDT0, AVLT, ORACLE, IRM_ADDR, LLTV);

        // 1. Check maxRedeem before
        uint256 maxBefore = IVault(VAULT).maxRedeem(SUPPLIER);
        console.log("maxRedeem before:", maxBefore);

        // 2. Supply $100K USDT to Morpho (creates liquidity)
        address funder = makeAddr("funder");
        deal(USDT0, funder, 100_000 * 1e6);
        vm.startPrank(funder);
        IERC20x(USDT0).approve(MORPHO, type(uint256).max);
        IMorpho(MORPHO).supply(mp, 100_000 * 1e6, 0, funder, "");
        vm.stopPrank();

        // 3. Check maxRedeem after
        uint256 maxAfter = IVault(VAULT).maxRedeem(SUPPLIER);
        console.log("maxRedeem after supply:", maxAfter);
        console.log("maxRedeem value:", IVault(VAULT).convertToAssets(maxAfter) / 1e6, "USDT");

        // 4. Try redeem a small amount
        uint256 testShares = IERC20x(VAULT).balanceOf(SUPPLIER) / 100; // 1%
        uint256 testValue = IVault(VAULT).convertToAssets(testShares);
        console.log("Attempting redeem: shares=", testShares / 1e18, "value=", testValue / 1e6);

        vm.prank(SUPPLIER);
        try IVault(VAULT).redeem(testShares, SUPPLIER, SUPPLIER) returns (uint256 assets) {
            console.log("REDEEM SUCCESS:", assets / 1e6, "USDT received");
        } catch (bytes memory err) {
            console.log("REDEEM FAILED");
            console.logBytes(err);
        }
    }
}
