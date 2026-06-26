// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IMorpho, IMorphoStaticTyping, MarketParams, Id} from "@morpho-blue/interfaces/IMorpho.sol";
import {IMorphoFlashLoanCallback} from "@morpho-blue/interfaces/IMorphoCallbacks.sol";

interface IERC20 {
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function decimals() external view returns (uint8);
}

interface IERC4626 {
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256);
    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
}

/// @title BadDebtRescue
/// @notice Atomically unwinds stuck Morpho positions by matching borrowers
///   with suppliers. Uses Morpho flash loan.
///
/// Flow (inside flash loan callback):
///   1. Repay borrower debt (pulls D from us, adds D liquidity to Morpho)
///   2. Withdraw borrower collateral (AVLT)
///   3. Supplier withdraws D from Morpho (the repay added liquidity)
///   4. Flash loan pulls D from us (we have D from step 3)
///   Net: 2D in (flash + supplier withdraw), 2D out (repay + flash return)
///
/// Supports two supplier types:
///   - Direct Morpho supplier: morpho.withdraw on their behalf
///   - Vault shareholder: vault.redeem (vault internally withdraws from Morpho)
contract BadDebtRescue is IMorphoFlashLoanCallback {
    IMorpho public immutable MORPHO;
    IMorphoStaticTyping public immutable MORPHO_STATIC;

    mapping(address => mapping(bytes32 => uint256)) public borrowerMaxShares;

    event BorrowerAuthorized(address indexed borrower, Id indexed marketId, uint256 maxBorrowShares);
    event Rescued(
        address indexed borrower,
        address indexed supplier,
        uint256 debtRepaid,
        uint256 collateralFreed,
        uint256 collateralToBorrower,
        uint256 collateralToSupplier
    );

    error BorrowerUnderwater();
    error Unauthorized();
    error FlashLoanCallerNotMorpho();

    constructor(address morpho) {
        MORPHO = IMorpho(morpho);
        MORPHO_STATIC = IMorphoStaticTyping(morpho);
    }

    function authorizeBorrower(Id marketId, uint256 maxShares) external {
        borrowerMaxShares[msg.sender][Id.unwrap(marketId)] = maxShares;
        emit BorrowerAuthorized(msg.sender, marketId, maxShares);
    }

    /// @notice Rescue with a direct Morpho supplier.
    ///   Supplier must call morpho.setAuthorization(this, true).
    function rescueDirect(
        MarketParams calldata mp,
        address borrower,
        address supplier
    ) external {
        _rescue(mp, borrower, supplier, address(0), 0);
    }

    /// @notice Rescue with a vault shareholder.
    ///   Supplier must call vault.approve(this, shares).
    function rescueVault(
        MarketParams calldata mp,
        address borrower,
        address supplier,
        address vault,
        uint256 maxVaultShares
    ) external {
        _rescue(mp, borrower, supplier, vault, maxVaultShares);
    }

    function _rescue(
        MarketParams calldata mp,
        address borrower,
        address supplier,
        address vault,
        uint256 maxVaultShares
    ) internal {
        Id id = _id(mp);
        MORPHO.accrueInterest(mp);

        (, uint128 borrowShares, uint128 collateral) = MORPHO_STATIC.position(id, borrower);
        (,, uint128 totalBorrowAssets, uint128 totalBorrowShares,,) = MORPHO_STATIC.market(id);

        // Borrower auth
        uint256 authShares = borrowerMaxShares[borrower][Id.unwrap(id)];
        if (authShares == 0) revert Unauthorized();
        if (authShares > uint256(borrowShares)) authShares = uint256(borrowShares);

        // Supplier auth + max amount
        uint256 maxSupplyAssets;
        uint256 vaultSharesToRedeem;
        if (vault == address(0)) {
            // Direct supplier: check their Morpho supply position
            (uint256 supplyShares,,) = MORPHO_STATIC.position(id, supplier);
            (uint128 totalSupplyAssets, uint128 totalSupplyShares,,,,) = MORPHO_STATIC.market(id);
            maxSupplyAssets = supplyShares * uint256(totalSupplyAssets) / uint256(totalSupplyShares);
        } else {
            // Vault supplier: check vault share allowance
            uint256 vaultAllowance = IERC20(vault).allowance(supplier, address(this));
            if (maxVaultShares == 0) maxVaultShares = vaultAllowance;
            if (maxVaultShares > vaultAllowance) revert Unauthorized();
            maxSupplyAssets = IERC4626(vault).convertToAssets(maxVaultShares);
            vaultSharesToRedeem = maxVaultShares;
        }

        uint256 maxDebtAssets = _toAssetsUp(authShares, totalBorrowAssets, totalBorrowShares);

        uint256 debtToRepay;
        uint256 sharesToRepay;

        if (maxDebtAssets <= maxSupplyAssets) {
            debtToRepay = maxDebtAssets;
            sharesToRepay = authShares;
            if (vault != address(0)) {
                vaultSharesToRedeem = maxVaultShares * debtToRepay / maxSupplyAssets;
                if (vaultSharesToRedeem == 0) vaultSharesToRedeem = 1;
            }
        } else {
            debtToRepay = maxSupplyAssets;
            sharesToRepay = _toSharesDown(debtToRepay, totalBorrowAssets, totalBorrowShares);
        }

        // Collateral math
        uint256 oraclePrice = _getOraclePrice(mp.oracle);
        uint256 scale = 10 ** (36 + uint256(IERC20(mp.loanToken).decimals())
                                  - uint256(IERC20(mp.collateralToken).decimals()));

        uint256 collateralToFree;
        if (sharesToRepay >= uint256(borrowShares)) {
            collateralToFree = uint256(collateral);
        } else {
            uint256 remainDebt = _toAssetsUp(
                uint256(borrowShares) - sharesToRepay, totalBorrowAssets, totalBorrowShares);
            // Small buffer (1 unit) for rounding during interest accrual in callback
            uint256 minColl = (remainDebt * scale * 1e18 + oraclePrice * mp.lltv - 1)
                            / (oraclePrice * mp.lltv);
            minColl += 1;
            collateralToFree = minColl >= uint256(collateral) ? 0 : uint256(collateral) - minColl;
        }

        uint256 supplierCollateral = debtToRepay * scale / oraclePrice;
        if (supplierCollateral > collateralToFree) revert BorrowerUnderwater();
        uint256 borrowerCollateral = collateralToFree - supplierCollateral;

        borrowerMaxShares[borrower][Id.unwrap(id)] -= sharesToRepay;

        // Approve Morpho to pull USDT for repay (inside callback)
        IERC20(mp.loanToken).approve(address(MORPHO), type(uint256).max);

        // Flash loan D: we receive D, repay takes D, supplier withdraw gives D, flash return takes D
        MORPHO.flashLoan(
            mp.loanToken,
            debtToRepay + 2e6, // small buffer for rounding
            abi.encode(mp, borrower, supplier, vault,
                       sharesToRepay, vaultSharesToRedeem, collateralToFree, debtToRepay)
        );

        // Distribute collateral
        if (borrowerCollateral > 0) {
            IERC20(mp.collateralToken).transfer(borrower, borrowerCollateral);
        }
        if (supplierCollateral > 0) {
            IERC20(mp.collateralToken).transfer(supplier, supplierCollateral);
        }

        emit Rescued(borrower, supplier, debtToRepay, collateralToFree,
                     borrowerCollateral, supplierCollateral);
    }

    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external override {
        if (msg.sender != address(MORPHO)) revert FlashLoanCallerNotMorpho();

        (MarketParams memory mp, address borrower, address supplier, address vault,
         uint256 sharesToRepay, uint256 vaultSharesToRedeem,
         uint256 collateralToFree, uint256 debtToRepay) =
            abi.decode(data, (MarketParams, address, address, address,
                              uint256, uint256, uint256, uint256));

        // Step 1: Repay borrower debt → pulls D from us, adds D liquidity to Morpho
        MORPHO.repay(mp, 0, sharesToRepay, borrower, "");

        // Step 2: Withdraw borrower collateral
        MORPHO.withdrawCollateral(mp, collateralToFree, borrower, address(this));

        // Step 3: Supplier withdraws D from Morpho (repay in step 1 added liquidity)
        if (vault == address(0)) {
            // Direct supplier: morpho.withdraw on their behalf
            MORPHO.withdraw(mp, debtToRepay, 0, supplier, address(this));
        } else {
            // Vault supplier path:
            // 1. Pull vault shares from supplier
            IERC20(vault).transferFrom(supplier, address(this), vaultSharesToRedeem);
            // 2. forceDeallocate: pulls USDT from Morpho via adapter into vault
            bytes memory marketData = abi.encode(
                mp.loanToken, mp.collateralToken, mp.oracle, mp.irm, mp.lltv
            );
            address adapter = _getAdapter(vault);
            (bool ok,) = vault.call(abi.encodeWithSelector(
                bytes4(0xe4d38cd8), // forceDeallocate(address,bytes,uint256,address)
                adapter, marketData, debtToRepay, address(this)
            ));
            require(ok, "forceDeallocate failed");
            // 3. withdraw: burns our vault shares, sends USDT to us
            IERC4626(vault).withdraw(debtToRepay, address(this), address(this));
        }

        // Step 4: Flash loan pulls D from us via safeTransferFrom (we have D from step 3)
        // Any excess USDT goes back to Morpho
        uint256 excess = IERC20(mp.loanToken).balanceOf(address(this)) - assets;
        if (excess > 0) {
            IERC20(mp.loanToken).transfer(address(MORPHO), excess);
        }
    }

    function _getAdapter(address vault) internal view returns (address) {
        (bool ok, bytes memory ret) = vault.staticcall(
            abi.encodeWithSignature("adapters(uint256)", uint256(0))
        );
        require(ok && ret.length >= 32, "no adapter");
        return abi.decode(ret, (address));
    }

    function _id(MarketParams memory mp) internal pure returns (Id) {
        return Id.wrap(keccak256(abi.encode(mp)));
    }

    function _getOraclePrice(address oracle) internal view returns (uint256) {
        (bool ok, bytes memory ret) = oracle.staticcall(abi.encodeWithSignature("price()"));
        require(ok, "oracle failed");
        return abi.decode(ret, (uint256));
    }

    function _toAssetsUp(uint256 s, uint256 ta, uint256 ts) internal pure returns (uint256) {
        return (s * ta + ts - 1) / ts;
    }

    function _toSharesDown(uint256 a, uint256 ta, uint256 ts) internal pure returns (uint256) {
        return a * ts / ta;
    }
}
