const { ethers, upgrades } = require("hardhat");

async function main() {
  const [deployer] = await ethers.getSigners();
  console.log("Deploying contracts with the account:", await deployer.getAddress());

  // Replace these with your actual token addresses.
  const agioTokenAddress = "0xa992b7Dde2eD1632D0B66C56744e914eD673A37f"; 
  const cAgioTokenAddress = "0x730A91511A3dA9e9Cf955bce5E8dbFAf34f109ed"; 

  const MultiRewardStakingUpgradeable = await ethers.getContractFactory("MultiRewardStakingUpgradeable");
  console.log("Deploying MultiRewardStakingUpgradeable as upgradeable proxy...");
  const staking = await upgrades.deployProxy(MultiRewardStakingUpgradeable, [agioTokenAddress, cAgioTokenAddress], { initializer: "initialize" });
  
  console.log("MultiRewardStakingUpgradeable deployed to:", await staking.getAddress());
}

main()
  .then(() => process.exit(0))
  .catch(error => {
    console.error(error);
    process.exit(1);
  });
