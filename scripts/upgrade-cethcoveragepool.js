const { ethers, upgrades } = require("hardhat");

async function main() {
  // Use your actual deployed proxy address
  const proxyAddress = "0x71f508C3d0503B7Cc150e5A9611a13EF8952D9bd";
  
  console.log("Preparing to upgrade CEthCoveragePool at:", proxyAddress);

  const CEthCoveragePool = await ethers.getContractFactory("CEthCoveragePool");
  const upgraded = await upgrades.upgradeProxy(proxyAddress, CEthCoveragePool);

  console.log("Upgrade successful! Proxy is at:", upgraded.address);
}

main()
  .then(() => process.exit(0))
  .catch(error => {
    console.error(error);
    process.exit(1);
  });
