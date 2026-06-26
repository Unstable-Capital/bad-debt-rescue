// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;
import "forge-std/Test.sol";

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

contract VaultRedeemTest2 is Test {
    address constant VAULT = 0x242572d6f1AF7111bcA807ECDd0f74108cEAeD5d;
    address constant USDT0 = 0xB8CE59FC3717ada4C02eaDF9682A9e934F625ebb;
    address SUPPLIER;

    function setUp() public {
        // Fixture accounts must own the corresponding positions on this local fork.
        SUPPLIER = vm.envAddress("RESCUE_FORK_SUPPLIER_VAULT");

        vm.createSelectFork(vm.envString("HYPEREVM_RPC_URL"));
    }

    /// Transfer USDT directly to the vault (as idle balance), then redeem
    function test_redeemWithIdleBalance() public {
        uint256 testShares = IERC20x(VAULT).balanceOf(SUPPLIER) / 100;
        uint256 testValue = IVault(VAULT).convertToAssets(testShares);
        console.log("Test redeem value:", testValue / 1e6, "USDT");

        // 1. Send USDT directly to the vault contract (creates idle balance)
        deal(USDT0, address(this), testValue + 1e6);
        IERC20x(USDT0).transfer(VAULT, testValue + 1e6);

        // 2. Check vault's USDT balance
        uint256 vaultBal = IERC20x(USDT0).balanceOf(VAULT);
        console.log("Vault USDT balance:", vaultBal / 1e6);

        // 3. Check maxRedeem
        uint256 maxR = IVault(VAULT).maxRedeem(SUPPLIER);
        console.log("maxRedeem:", maxR / 1e18);

        // 4. Try redeem
        vm.prank(SUPPLIER);
        try IVault(VAULT).redeem(testShares, SUPPLIER, SUPPLIER) returns (uint256 assets) {
            console.log("SUCCESS:", assets / 1e6, "USDT received");
        } catch (bytes memory err) {
            console.log("FAILED");
            if (err.length >= 4) {
                console.logBytes4(bytes4(err));
            }
        }
    }
}
