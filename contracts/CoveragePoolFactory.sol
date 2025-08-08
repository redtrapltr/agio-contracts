// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/proxy/Clones.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

interface IGenericCoveragePool {
    function initialize(address _asset, address _cToken, address _oracle) external;
}
interface IGenericSwap {
    function initialize(address _asset, address _coveragePool, address _cToken, address _oracle) external;
}
interface IGenericCToken {
    function initialize(string memory name, string memory symbol) external;
}

contract CoveragePoolFactory is Ownable {
    struct PoolInfo {
        address asset;
        address oracle;
        address pool;
        address swap;
        address cToken;
    }

    mapping(address => PoolInfo) public pools; // asset => PoolInfo
    address[] public allAssets;

    address public poolImplementation;
    address public swapImplementation;
    address public cTokenImplementation;

    event PoolCreated(address indexed asset, address pool, address swap, address cToken, address oracle);

    constructor(address _poolImpl, address _swapImpl, address _cTokenImpl) {
        poolImplementation = _poolImpl;
        swapImplementation = _swapImpl;
        cTokenImplementation = _cTokenImpl;
    }

    function createCoveragePool(
        address asset,
        address oracle,
        string memory cTokenName,
        string memory cTokenSymbol
    ) external onlyOwner {
        require(pools[asset].pool == address(0), "Pool already exists");

        address cToken = Clones.clone(cTokenImplementation);
        IGenericCToken(cToken).initialize(cTokenName, cTokenSymbol);

        address pool = Clones.clone(poolImplementation);
        IGenericCoveragePool(pool).initialize(asset, cToken, oracle);

        address swap = Clones.clone(swapImplementation);
        IGenericSwap(swap).initialize(asset, pool, cToken, oracle);

        pools[asset] = PoolInfo({
            asset: asset,
            oracle: oracle,
            pool: pool,
            swap: swap,
            cToken: cToken
        });
        allAssets.push(asset);

        emit PoolCreated(asset, pool, swap, cToken, oracle);
    }

    function getAllAssets() external view returns (address[] memory) {
        return allAssets;
    }
}
