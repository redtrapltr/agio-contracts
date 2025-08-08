// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";

contract cEthToken is Initializable, ERC20Upgradeable, AccessControlUpgradeable {
    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");

    /**
     * @dev Initialize the upgradeable token. Sets the token name and symbol,
     * and grants the deployer the default admin and minter roles.
     */
    function initialize(string memory name, string memory symbol) public initializer {
        __ERC20_init(name, symbol);
        __AccessControl_init();

        _setupRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _setupRole(MINTER_ROLE, msg.sender);
    }

    /**
     * @notice Mint new tokens.
     * Requirements: Caller must have MINTER_ROLE.
     */
    function mint(address account, uint256 amount) public {
        require(hasRole(MINTER_ROLE, msg.sender), "cEthToken: must have minter role to mint");
        _mint(account, amount);
    }

    /**
     * @notice Burn tokens.
     * Requirements: Caller must have MINTER_ROLE.
     */
    function burn(address account, uint256 amount) public {
        require(hasRole(MINTER_ROLE, msg.sender), "cEthToken: must have minter role to burn");
        _burn(account, amount);
    }

    // Storage gap for upgradeability.
    uint256[50] private __gap;
}
