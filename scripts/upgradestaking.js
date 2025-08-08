const { ethers, upgrades } = require("hardhat");

async function main() {
  const proxyAddress = "0x0e5e47c22fd2F56ff87210BC3a313056733B5e1c"; // 🔁 Replace this with your current deployed proxy address

  console.log("Preparing to upgrade the staking contract at:", proxyAddress);

  const MultiRewardStakingUpgradeable = await ethers.getContractFactory("MultiRewardStakingUpgradeable");

  const upgraded = await upgrades.upgradeProxy(proxyAddress, MultiRewardStakingUpgradeable);

  console.log("Upgrade successful! Proxy is still at:", upgraded.target || upgraded.address);
}

main().catch((error) => {
  console.error(error);
  process.exit(1);
});
