// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

contract GenericPriceOracle {
    address public owner;
    uint256 public latestPrice;
    address public asset;  // The address of the asset this oracle is for

    event PriceUpdated(uint256 newPrice);
    event AssetSet(address indexed asset);

    constructor(address _asset) {
        owner = msg.sender;
        asset = _asset;
        emit AssetSet(_asset);
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the owner can update the price");
        _;
    }

    function updatePrice(uint256 _newPrice) external onlyOwner {
        latestPrice = _newPrice;
        emit PriceUpdated(_newPrice);
    }

    function getPrice() external view returns (uint256) {
        return latestPrice;
    }

    function getAsset() external view returns (address) {
        return asset;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "Zero address");
        owner = newOwner;
    }
}
