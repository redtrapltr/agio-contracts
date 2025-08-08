const { upgrades } = require("hardhat");

async function main() {
  const proxyAddress = "0x72B39367f7F81B8125C1C884707f6c332dd3B068";
  const implAddress = await upgrades.erc1967.getImplementationAddress(proxyAddress);
  console.log("Implementation Address:", implAddress);
}

main()
  .then(() => process.exit(0))
  .catch(error => {
    console.error(error);
    process.exit(1);
  });
