const { ethers } = require("hardhat");

async function main() {
  // 1. Deploy implementations
  const GenericCoveragePool = await ethers.getContractFactory("GenericCoveragePool");
  const genericCoveragePool = await GenericCoveragePool.deploy();
  await genericCoveragePool.waitForDeployment();
  console.log("GenericCoveragePool Impl:", await genericCoveragePool.getAddress());

  const GenericSwap = await ethers.getContractFactory("GenericSwap");
  const genericSwap = await GenericSwap.deploy();
  await genericSwap.waitForDeployment();
  console.log("GenericSwap Impl:", await genericSwap.getAddress());

  const GenericCToken = await ethers.getContractFactory("GenericCToken");
  const genericCToken = await GenericCToken.deploy();
  await genericCToken.waitForDeployment();
  console.log("GenericCToken Impl:", await genericCToken.getAddress());

  // 2. Deploy GenericFeeManager
  const GenericFeeManager = await ethers.getContractFactory("GenericFeeManager");
  // e.g. 25% annual max fee: 0.25 * 1e18
  const genericFeeManager = await GenericFeeManager.deploy("250000000000000000");
  await genericFeeManager.waitForDeployment();
  console.log("GenericFeeManager:", await genericFeeManager.getAddress());

  // 3. Deploy CoveragePoolFactory
  const CoveragePoolFactory = await ethers.getContractFactory("CoveragePoolFactory");
  const poolFactory = await CoveragePoolFactory.deploy(
    await genericCoveragePool.getAddress(),
    await genericSwap.getAddress(),
    await genericCToken.getAddress()
  );
  await poolFactory.waitForDeployment();
  console.log("CoveragePoolFactory:", await poolFactory.getAddress());

  // Done! Save these addresses for future use.
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
