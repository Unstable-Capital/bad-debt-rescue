// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "forge-std/Test.sol";
import {IMorpho, IMorphoStaticTyping, MarketParams, Id} from "@morpho-blue/interfaces/IMorpho.sol";
import {IMorphoFlashLoanCallback} from "@morpho-blue/interfaces/IMorphoCallbacks.sol";

interface IERC20 {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

interface IVault {
    function redeem(uint256, address, address) external returns (uint256);
    function convertToAssets(uint256) external view returns (uint256);
    function maxRedeem(address) external view returns (uint256);
}

/// @dev Helper contract that does: flash loan → repay → try vault.redeem
contract RedeemTester is IMorphoFlashLoanCallback {
    IMorpho public morpho;
    address public vault;
    MarketParams public mp;
    address public borrower;
    address public supplier;
    uint256 public vaultShares;

    function execute(
        address _morpho, address _vault, MarketParams memory _mp,
        address _borrower, uint128 _borrowShares,
        address _supplier, uint256 _vaultShares
    ) external {
        morpho = IMorpho(_morpho);
        vault = _vault;
        mp = _mp;
        borrower = _borrower;
        supplier = _supplier;
        vaultShares = _vaultShares;

        // Compute debt
        Id id = Id.wrap(keccak256(abi.encode(_mp)));
        (,, uint128 tba, uint128 tbs,,) = IMorphoStaticTyping(_morpho).market(id);
        // Flash loan enough to cover debt + interest accrual during tx
        uint256 debt = uint256(_borrowShares) * uint256(tba) / uint256(tbs) + 1e6;

        IERC20(_mp.loanToken).approve(_morpho, type(uint256).max);
        morpho.flashLoan(_mp.loanToken, debt, abi.encode(_borrowShares));
    }

    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        uint128 sharesToRepay = abi.decode(data, (uint128));

        // 1. Repay
        morpho.repay(mp, 0, sharesToRepay, borrower, "");

        // 2. Pull vault shares from supplier, then redeem as owner
        IERC20(vault).transferFrom(supplier, address(this), vaultShares);
        IERC20(vault).approve(vault, vaultShares);
        IVault(vault).redeem(vaultShares, address(this), address(this));
    }
}

contract FindSetterTest is Test {
    address constant MORPHO_ADDR = 0x68e37dE8d93d3496ae143F2E900490f6280C57cD;
    address constant VAULT = 0x242572d6f1AF7111bcA807ECDd0f74108cEAeD5d;
    address constant ADAPTER = 0x4651f49F4AFB050e9B1cdB212d2655fF647C6f80;
    address OWNER;
    address constant USDT0 = 0xB8CE59FC3717ada4C02eaDF9682A9e934F625ebb;
    address constant AVLT = 0xd0Ee0CF300DFB598270cd7F4D0c6E0D8F6e13f29;
    address constant ORACLE = 0xf3fAf23D8485bC0B37e15E3CF28E178330F05b0a;
    address constant IRM = 0xD4a426F010986dCad727e8dd6eed44cA4A9b7483;
    uint256 constant LLTV = 915000000000000000;

    // Real borrower
    address BORROWER;
    // Real vault shareholder
    address SUPPLIER;

    MarketParams mp;

    function setUp() public {
        // Fixture accounts must own the corresponding positions on this local fork.
        OWNER = vm.envAddress("RESCUE_FORK_OWNER");
        BORROWER = vm.envAddress("RESCUE_FORK_BORROWER");
        SUPPLIER = vm.envAddress("RESCUE_FORK_SUPPLIER_VAULT");

        vm.createSelectFork(vm.envString("HYPEREVM_RPC_URL"));
        mp = MarketParams(USDT0, AVLT, ORACLE, IRM, LLTV);
    }

    function test_setWithdrawDataThenRedeem() public {
        bytes memory marketData = abi.encode(USDT0, AVLT, ORACLE, IRM, LLTV);

        // Try each setter candidate, then do flash loan + repay + redeem
        bytes4[3] memory candidates = [
            bytes4(0x54cde13e),
            bytes4(0x6d9a3010),
            bytes4(0x7e729ac4)
        ];

        for (uint i = 0; i < candidates.length; i++) {
            uint256 snap = vm.snapshotState();

            // 1. Owner sets withdraw data
            vm.prank(OWNER);
            (bool setOk,) = VAULT.call(
                abi.encodeWithSelector(candidates[i], ADAPTER, marketData)
            );
            if (!setOk) { vm.revertToState(snap); continue; }

            // 2. Deploy tester
            RedeemTester tester = new RedeemTester();

            // 3. Borrower authorizes tester on Morpho
            vm.prank(BORROWER);
            IMorpho(MORPHO_ADDR).setAuthorization(address(tester), true);

            // 4. Supplier approves tester on vault shares
            uint256 supplierBal = IERC20(VAULT).balanceOf(SUPPLIER);
            uint256 testShares = supplierBal / 100; // 1% of supplier position
            vm.prank(SUPPLIER);
            IERC20(VAULT).approve(address(tester), testShares);

            // 5. Get borrower's borrow shares
            Id id = Id.wrap(keccak256(abi.encode(mp)));
            (, uint128 bs,) = IMorphoStaticTyping(MORPHO_ADDR).position(id, BORROWER);

            // Repay FULL borrower debt — the vault redeem needs all that liquidity
            uint128 partialBorrowShares = bs;

            // 6. Execute
            try tester.execute(
                MORPHO_ADDR, VAULT, mp, BORROWER, partialBorrowShares,
                SUPPLIER, testShares
            ) {
                console.log("SUCCESS with setter:", vm.toString(candidates[i]));
                uint256 usdtBal = IERC20(USDT0).balanceOf(address(tester));
                console.log("  Tester USDT balance after:", usdtBal / 1e6);
                vm.revertToState(snap);
                return; // Found it!
            } catch (bytes memory err) {
                // Extract error selector
                bytes4 errSel;
                if (err.length >= 4) {
                    errSel = bytes4(err[0]) | (bytes4(err[1]) >> 8)
                           | (bytes4(err[2]) >> 16) | (bytes4(err[3]) >> 24);
                }
                console.log("FAILED with setter:", vm.toString(candidates[i]));
                console.logBytes(err);
            }

            vm.revertToState(snap);
        }
    }
}
