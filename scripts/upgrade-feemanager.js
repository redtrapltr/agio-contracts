const { ethers, upgrades } = require("hardhat");

async function main() {
  // Replace with your deployed FeeManager proxy address
  const proxyAddress = "0xYourFeeManagerProxyAddress";

  console.log("Preparing to upgrade the FeeManager contract at:", proxyAddress);

  const FeeManager = await ethers.getContractFactory("FeeManager");
  const upgraded = await upgrades.upgradeProxy(proxyAddress, FeeManager);

  console.log("Upgrade successful! The proxy remains at:", upgraded.address);
}

main()
  .then(() => process.exit(0))
  .catch(error => {
    console.error(error);
    process.exit(1);
  });
