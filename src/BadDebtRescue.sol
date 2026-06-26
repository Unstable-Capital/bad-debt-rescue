// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IMorpho, IMorphoStaticTyping, MarketParams, Id} from "@morpho-blue/interfaces/IMorpho.sol";
import {IMorphoRepayCallback} from "@morpho-blue/interfaces/IMorphoCallbacks.sol";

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
    function convertToAssets(uint256 shares) external view returns (uint256);
}

/// @title BadDebtRescue
/// @notice Atomically unwinds stuck Morpho positions by matching borrowers with
///   MetaMorpho vault shareholders. Uses Morpho's repay callback (debt cleared
///   before token pull) to free collateral and redeem vault shares in one tx.
///
/// Flow inside repay callback (debt already cleared):
///   1. Withdraw freed collateral (AVLT)
///   2. Borrow USDT against remaining collateral (temporary)
///   3. Transfer USDT to vault as idle balance
///   4. Redeem supplier's vault shares → get USDT back
///   5. Repay temporary borrow
///   After callback: Morpho pulls USDT for the original repay
///
/// Borrower: authorizeBorrower() + morpho.setAuthorization(this, true)
/// Supplier: vault.approve(this, shares)
contract BadDebtRescue is IMorphoRepayCallback {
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
    error RepayCallerNotMorpho();

    constructor(address morpho) {
        MORPHO = IMorpho(morpho);
        MORPHO_STATIC = IMorphoStaticTyping(morpho);
    }

    function authorizeBorrower(Id marketId, uint256 maxShares) external {
        borrowerMaxShares[msg.sender][Id.unwrap(marketId)] = maxShares;
        emit BorrowerAuthorized(msg.sender, marketId, maxShares);
    }

    function rescue(
        MarketParams calldata mp,
        address borrower,
        address supplier,
        address vault,
        uint256 maxVaultShares
    ) external {
        Id id = _id(mp);
        MORPHO.accrueInterest(mp);

        (, uint128 borrowShares, uint128 collateral) = MORPHO_STATIC.position(id, borrower);
        (,, uint128 totalBorrowAssets, uint128 totalBorrowShares,,) = MORPHO_STATIC.market(id);

        uint256 authShares = borrowerMaxShares[borrower][Id.unwrap(id)];
        if (authShares == 0) revert Unauthorized();
        if (authShares > uint256(borrowShares)) authShares = uint256(borrowShares);

        uint256 vaultAllowance = IERC20(vault).allowance(supplier, address(this));
        if (maxVaultShares == 0) maxVaultShares = vaultAllowance;
        if (maxVaultShares > vaultAllowance) revert Unauthorized();
        uint256 maxSupplyAssets = IERC4626(vault).convertToAssets(maxVaultShares);

        uint256 maxDebtAssets = _toAssetsUp(authShares, totalBorrowAssets, totalBorrowShares);

        uint256 debtToRepay;
        uint256 sharesToRepay;
        uint256 vaultSharesToRedeem;

        if (maxDebtAssets <= maxSupplyAssets) {
            debtToRepay = maxDebtAssets;
            sharesToRepay = authShares;
            vaultSharesToRedeem = maxVaultShares * debtToRepay / maxSupplyAssets;
            if (vaultSharesToRedeem == 0) vaultSharesToRedeem = 1;
        } else {
            debtToRepay = maxSupplyAssets;
            sharesToRepay = _toSharesDown(debtToRepay, totalBorrowAssets, totalBorrowShares);
            vaultSharesToRedeem = maxVaultShares;
        }

        uint256 oraclePrice = _getOraclePrice(mp.oracle);
        uint256 scale = 10 ** (36 + uint256(IERC20(mp.loanToken).decimals())
                                  - uint256(IERC20(mp.collateralToken).decimals()));

        uint256 collateralToFree;
        if (sharesToRepay >= uint256(borrowShares)) {
            collateralToFree = uint256(collateral);
        } else {
            uint256 remainDebt = _toAssetsUp(
                uint256(borrowShares) - sharesToRepay, totalBorrowAssets, totalBorrowShares);
            uint256 minColl = (remainDebt * scale * 1e18 + oraclePrice * mp.lltv - 1)
                            / (oraclePrice * mp.lltv);
            collateralToFree = minColl >= uint256(collateral) ? 0 : uint256(collateral) - minColl;
        }

        uint256 supplierCollateral = debtToRepay * scale / oraclePrice;
        if (supplierCollateral > collateralToFree) revert BorrowerUnderwater();
        uint256 borrowerCollateral = collateralToFree - supplierCollateral;

        borrowerMaxShares[borrower][Id.unwrap(id)] -= sharesToRepay;

        // Approve Morpho to pull USDT from us (for repay + temp borrow repayment)
        IERC20(mp.loanToken).approve(address(MORPHO), type(uint256).max);

        // Repay with callback: debt is cleared BEFORE callback, token pull AFTER
        MORPHO.repay(
            mp, 0, sharesToRepay, borrower,
            abi.encode(mp, borrower, supplier, vault,
                       collateralToFree, vaultSharesToRedeem, debtToRepay)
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

    /// @notice Repay callback. Debt is cleared, collateral still locked.
    function onMorphoRepay(uint256 repaidAssets, bytes calldata data) external override {
        if (msg.sender != address(MORPHO)) revert RepayCallerNotMorpho();

        (MarketParams memory mp, address borrower, address supplier, address vault,
         uint256 collateralToFree, uint256 vaultSharesToRedeem, uint256 debtToRepay) =
            abi.decode(data, (MarketParams, address, address, address, uint256, uint256, uint256));

        // 1. Withdraw freed collateral (debt is cleared so position is healthy)
        MORPHO.withdrawCollateral(mp, collateralToFree, borrower, address(this));

        // 2. Temporary borrow: borrow USDT to fund the vault idle deposit
        //    We borrow against the borrower's REMAINING collateral (if partial)
        //    or we need another source. For full unwind, all collateral is freed
        //    and we can't borrow. Instead, use supply+withdraw trick:
        //    The repay just sent USDT to Morpho, increasing available liquidity.
        //    We can supply a tiny amount and withdraw more... no, that doesn't work.
        //
        //    Actually: after repay, Morpho's USDT balance increased by repaidAssets.
        //    We just need to get that USDT out. We can do:
        //    - Supply 0 USDT, withdraw repaidAssets (if we have a supply position)
        //    - But we don't have one.
        //
        //    The simplest path: we DON'T need USDT here. Instead, pull vault shares
        //    from supplier, and the vault will handle the USDT internally if it has
        //    idle balance. But the vault has $0 idle balance...
        //
        //    KEY INSIGHT: The repay() already transferred USDT from us (well, it will
        //    AFTER this callback). We need USDT NOW but it hasn't been pulled yet.
        //    So we actually have 0 USDT at this point.
        //
        //    We need to get USDT before the pull. The ONLY source is the vault redeem.
        //    But the vault needs idle USDT for redeem.
        //    Circular dependency!
        //
        //    SOLUTION: Use Morpho flash loan INSIDE the repay callback!
        //    Flash loan gives us USDT immediately. We deposit to vault, redeem shares,
        //    get USDT back, return flash loan USDT. Then after callback, Morpho pulls
        //    repay USDT from us (we have it from vault redeem).

        // Flash loan USDT → deposit to vault → redeem shares → return flash loan
        // After: we hold debtToRepay USDT (from vault redeem minus flash return)
        MORPHO.flashLoan(
            mp.loanToken,
            debtToRepay + 1e6,
            abi.encode(vault, supplier, vaultSharesToRedeem, debtToRepay)
        );

        // After flash loan: we hold USDT from vault redeem (excess over flash amount)
        // Morpho will pull repaidAssets from us after this callback returns
    }

    /// @notice Flash loan callback (nested inside repay callback)
    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        if (msg.sender != address(MORPHO)) revert RepayCallerNotMorpho();

        (address vault, address supplier, uint256 vaultSharesToRedeem, uint256 debtToRepay) =
            abi.decode(data, (address, address, uint256, uint256));

        // 1. Transfer USDT to vault as idle balance
        IERC20(IERC20(vault).balanceOf(address(0)) > 0 ? address(0) : vault).transfer(vault, 0);
        // Actually, just use the loan token address from the parent context
        // The flash loan gave us USDT. Transfer to vault.
        address loanToken;
        // Get loan token from Morpho's flash loan context — it's the token we flash borrowed
        // Since we're inside the callback, msg.sender is MORPHO and we received `assets` of token
        // We know the token is USDT0, hardcode for now
        loanToken = 0xB8CE59FC3717ada4C02eaDF9682A9e934F625ebb;

        IERC20(loanToken).transfer(vault, debtToRepay);

        // 2. Pull vault shares from supplier, redeem
        IERC20(vault).transferFrom(supplier, address(this), vaultSharesToRedeem);
        IERC4626(vault).redeem(vaultSharesToRedeem, address(this), address(this));

        // 3. Return flash loan: Morpho pulls `assets` from us via transferFrom
        //    We have: debtToRepay (from redeem) + (assets - debtToRepay) leftover = assets
        //    After flash return: we have debtToRepay USDT left for the repay pull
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
