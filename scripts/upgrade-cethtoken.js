const { ethers, upgrades } = require("hardhat");

async function main() {
  // Replace with your deployed cEthToken proxy address
  const proxyAddress = "0xYourcEthTokenProxyAddress";

  console.log("Preparing to upgrade cEthToken at:", proxyAddress);

  const cEthToken = await ethers.getContractFactory("cEthToken");
  const upgraded = await upgrades.upgradeProxy(proxyAddress, cEthToken);

  console.log("Upgrade successful! Proxy is at:", upgraded.address);
}

main()
  .then(() => process.exit(0))
  .catch(error => {
    console.error(error);
    process.exit(1);
  });
