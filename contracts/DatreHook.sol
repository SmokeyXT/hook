// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface IPower {
    function mintPower(address user, uint256 base, uint256 burnAmount) external;
}

contract DatreHook is BaseHook, ReentrancyGuard {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;

    IPower  public power;
    IERC20  public immutable datre;
    IERC20  public immutable usdc;
    uint8   public immutable datreDecimals;

    address public admin;
    address public pendingAdmin;

    mapping(address => bool) public execWhitelist;

    mapping(address => bool) public readonlyWhitelist;

    event PowerMinted(address indexed user, uint256 base);
    event AdminTransferRequested(address indexed currentAdmin, address indexed pendingAdmin);
    event AdminTransferred(address indexed previousAdmin, address indexed newAdmin);
    event ExecWhitelistSet(address indexed who, bool enabled);
    event ReadonlyWhitelistSet(address indexed who, bool enabled);

    constructor(
        IPoolManager _poolManager,
        address _adminLike,
        address _power,
        address _datre,
        address _usdc
    ) BaseHook(_poolManager) {
        require(_adminLike != address(0), "admin=0");
        require(_power     != address(0), "power=0");
        require(_datre     != address(0), "datre=0");
        require(_usdc      != address(0), "usdc=0");

        power         = IPower(_power);
        datre         = IERC20(_datre);
        usdc          = IERC20(_usdc);
        datreDecimals = IERC20Metadata(_datre).decimals();

        admin = _adminLike;
    }

    /* ------------------------------- Hook perms ------------------------------ */
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize:  false,
            beforeAddLiquidity: false,
            afterAddLiquidity:  false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity:  false,
            beforeSwap: false,
            afterSwap:  true,
            beforeDonate: false,
            afterDonate:  false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta:  false,
            afterAddLiquidityReturnDelta:  false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /* --------------------------------- Utils -------------------------------- */
    function isDatreUsdcPool(PoolKey calldata key) internal view returns (bool) {
        Currency d = Currency.wrap(address(datre));
        Currency u = Currency.wrap(address(usdc));
        return (key.currency0 == d && key.currency1 == u) || (key.currency0 == u && key.currency1 == d);
    }

    function _safeMintPower(address user, uint256 usdcAmount, uint256 burnAmount) internal {
        unchecked {
            uint256 normalPowerAmount = usdcAmount;
            
            try power.mintPower(user, normalPowerAmount, burnAmount) {
                emit PowerMinted(user, normalPowerAmount);
            } catch {
                emit PowerMinted(user, 0);
            }
        }
    }

    function _resolveUser(address sender, bytes calldata hookData) internal view returns (address) {
        if (hookData.length == 32) {
            address u = abi.decode(hookData, (address));
            if (u != address(0)) {
                return u;               
            }
        }
        if (execWhitelist[sender]) {
            return tx.origin;           
        }
        return sender;                  
    }

    /* -------------------------------- afterSwap ------------------------------ */
    function _afterSwap(
        address sender,          
        PoolKey calldata key,
        SwapParams calldata,
        BalanceDelta delta,
        bytes calldata hookData
    ) internal override returns (bytes4, int128) {
        if (!isDatreUsdcPool(key)) {
            return (BaseHook.afterSwap.selector, 0);
        }

        if (readonlyWhitelist[sender]) {
            return (BaseHook.afterSwap.selector, 0);
        }

        bool datreIs0 = key.currency0 == Currency.wrap(address(datre));
        int128 a0 = delta.amount0();
        int128 a1 = delta.amount1();

        uint256 datreOut = 0;
        uint256 usdcIn = 0;
        
        if (a0 > 0 && datreIs0) {
            datreOut = uint256(uint128(a0));
        } else if (a1 > 0 && !datreIs0) {
            datreOut = uint256(uint128(a1));
        }
        
        if (a0 < 0 && !datreIs0) {
            usdcIn = uint256(uint128(-a0));
        } else if (a1 < 0 && datreIs0) {
            usdcIn = uint256(uint128(-a1));
        }

        if (datreOut > 0 && usdcIn > 0) {
            address user = _resolveUser(sender, hookData);
            if (user != address(0)) {
                _safeMintPower(user, usdcIn, datreOut);
            }
        }
        return (BaseHook.afterSwap.selector, 0);
    }

    /* --------------------------------- Admin -------------------------------- */
    function setExecWhitelist(address who, bool enabled) external {
        require(msg.sender == admin, "Only admin");
        execWhitelist[who] = enabled;
        emit ExecWhitelistSet(who, enabled);
    }

    function setReadonlyWhitelist(address who, bool enabled) external {
        require(msg.sender == admin, "Only admin");
        readonlyWhitelist[who] = enabled;
        emit ReadonlyWhitelistSet(who, enabled);
    }

    function batchSetExecWhitelist(address[] calldata addrs, bool enabled) external {
        require(msg.sender == admin, "Only admin");
        for (uint256 i = 0; i < addrs.length; i++) {
            execWhitelist[addrs[i]] = enabled;
            emit ExecWhitelistSet(addrs[i], enabled);
        }
    }

    function batchSetReadonlyWhitelist(address[] calldata addrs, bool enabled) external {
        require(msg.sender == admin, "Only admin");
        for (uint256 i = 0; i < addrs.length; i++) {
            readonlyWhitelist[addrs[i]] = enabled;
            emit ReadonlyWhitelistSet(addrs[i], enabled);
        }
    }

    function transferAdmin(address newAdmin) external {
        require(msg.sender == admin, "Only admin");
        require(newAdmin != address(0), "newAdmin=0");
        pendingAdmin = newAdmin;
        emit AdminTransferRequested(admin, newAdmin);
    }

    function acceptAdmin() external {
        require(msg.sender == pendingAdmin, "Only pending admin");
        address prev = admin;
        admin = pendingAdmin;
        pendingAdmin = address(0);
        emit AdminTransferred(prev, admin);
    }
}
