const { ethers, upgrades } = require("hardhat");

async function main() {
  const [deployer] = await ethers.getSigners();
  console.log("Deploying FeeManager with the account:", await deployer.getAddress());

  const FeeManager = await ethers.getContractFactory("FeeManager");
  console.log("Deploying FeeManager as an upgradeable proxy...");
  const feeManager = await upgrades.deployProxy(FeeManager, [], { initializer: "initialize" });
  
  // Use the contract instance's address property directly.
  const proxyAddress = feeManager.address;
  console.log("FeeManager proxy deployed to:", proxyAddress);

  // Retrieve the implementation address using the proxy address.
  const implAddress = await upgrades.erc1967.getImplementationAddress(proxyAddress);
  console.log("FeeManager implementation deployed to:", implAddress);
}

main()
  .then(() => process.exit(0))
  .catch(error => {
    console.error(error);
    process.exit(1);
  });
