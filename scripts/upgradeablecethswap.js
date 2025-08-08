const { ethers, upgrades } = require("hardhat");

async function main() {
  const proxyAddress = "0xDc6702aabeFbAE343E811DBEC904e8eCd6979fa1"; // your cEthSwap proxy address
  const CEthSwapV2 = await ethers.getContractFactory("CEthSwap"); // new implementation with setStakingContract

  console.log("Upgrading cEthSwap proxy at:", proxyAddress);
  const upgraded = await upgrades.upgradeProxy(proxyAddress, CEthSwapV2);
  console.log("Upgrade successful! New implementation deployed at:", upgraded.address);

  // Now update the staking address to the new address:
  const newStakingAddress = "0x40f1880cd2930Fa7b69Abea3E08bF11a78f052B8";
  const tx = await upgraded.setStakingContract(newStakingAddress);
  await tx.wait();
  console.log("Staking contract address updated to:", newStakingAddress);
}

main().catch((error) => {
  console.error(error);
  process.exit(1);
});
