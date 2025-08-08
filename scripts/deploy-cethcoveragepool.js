const { ethers, upgrades } = require("hardhat");

async function main() {
  const [deployer] = await ethers.getSigners();
  console.log("Deploying CEthCoveragePool with account:", await deployer.getAddress());

  // Replace these addresses with your actual deployed token and oracle addresses.
  const ausdTokenAddress = "0x28d5116b52eF0668Aa75cAF51f79840999DcCDdd";
  const agioTokenAddress = "0xa992b7Dde2eD1632D0B66C56744e914eD673A37f";
  const ethPriceOracleAddress = "0x2e5e13798F0D240022e6845Eb1140B83e09dEb6D";

  const CEthCoveragePool = await ethers.getContractFactory("CEthCoveragePool");
  console.log("Deploying CEthCoveragePool as upgradeable proxy...");
  const pool = await upgrades.deployProxy(CEthCoveragePool, [ausdTokenAddress, agioTokenAddress, ethPriceOracleAddress], { initializer: "initialize" });
  
  console.log("CEthCoveragePool deployed to:", pool.address);
}

main()
  .then(() => process.exit(0))
  .catch(error => {
    console.error(error);
    process.exit(1);
  });
