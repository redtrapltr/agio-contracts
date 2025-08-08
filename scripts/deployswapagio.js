// scripts/deploy.js
async function main() {
  const [deployer] = await ethers.getSigners();
  console.log("Deploying contracts with the account:", deployer.address);
  
  // Use the new contract name from the file "AgioSwapV2.sol"
  const AgioSwapV2 = await ethers.getContractFactory("AgioSwapV2");
  
  const proxy = await upgrades.deployProxy(AgioSwapV2, [
    "0xa992b7Dde2eD1632D0B66C56744e914eD673A37f",
    "0xf66D8dcCb479a54346AdeC5741E40bFbd8207357",
    "0x8756aEeCD80587384f7ff530311B5A30a8d21801",
    "0x4F8E7d31a0f554D3AD094056fa3a3d69351D0189", // This is your MultiRewardStakingUpgradeable address.
    "0x730A91511A3dA9e9Cf955bce5E8dbFAf34f109ed",
    "0x9bb855115D1Af733d2d2b6691B0AAe921Da6Aab7"
  ], { initializer: "initialize" });
  
  await proxy.deployed();
  console.log("AgioSwapV2 deployed to:", proxy.address);
}

main()
  .then(() => process.exit(0))
  .catch((error) => {
    console.error(error);
    process.exit(1);
  });
