const hre = require("hardhat");

async function main() {
  const { FACTORY_ADDRESS, WETH_ADDRESS } = process.env;

  if (!FACTORY_ADDRESS || !hre.ethers.isAddress(FACTORY_ADDRESS)) {
    throw new Error("FACTORY_ADDRESS is missing or invalid in .env");
  }
  if (!WETH_ADDRESS || !hre.ethers.isAddress(WETH_ADDRESS)) {
    throw new Error("WETH_ADDRESS is missing or invalid in .env");
  }

  const [deployer] = await hre.ethers.getSigners();
  const network = await hre.ethers.provider.getNetwork();
  const balance = await hre.ethers.provider.getBalance(deployer.address);

  console.log("Network    :", network.name, `(chainId=${network.chainId})`);
  console.log("Deployer   :", deployer.address);
  console.log("Balance    :", hre.ethers.formatEther(balance));
  console.log("Factory    :", FACTORY_ADDRESS);
  console.log("WETH       :", WETH_ADDRESS);
  console.log("Deploying SatuDexRouter...");

  const Router = await hre.ethers.getContractFactory("SatuDexRouter");
  const router = await Router.deploy(FACTORY_ADDRESS, WETH_ADDRESS);
  await router.waitForDeployment();

  const address = await router.getAddress();
  const tx = router.deploymentTransaction();
  console.log("SatuDexRouter deployed at:", address);
  if (tx) console.log("Deployment tx hash       :", tx.hash);
}

main().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
