const { ethers, upgrades } = require("hardhat");

async function main() {
  const [deployer] = await ethers.getSigners();
  console.log("Deploying cEthToken with account:", await deployer.getAddress());

  const cEthToken = await ethers.getContractFactory("cEthToken");
  // Initialize with token name and symbol
  const token = await upgrades.deployProxy(cEthToken, ["cEthToken", "cETH"], { initializer: "initialize" });

  console.log("cEthToken deployed to:", token.address);
}

main()
  .then(() => process.exit(0))
  .catch(error => {
    console.error(error);
    process.exit(1);
  });
