const { ethers, upgrades, run } = require('hardhat');

const { AUTHORITY, REDEMPTION } = process.env;
// group ids follow the role order of scripts/config-<chainId>.json
const WHITELISTED_GROUP = 6;
const INSTANT_REDEEMER_GROUP = 12;

async function main() {
  if (!ethers.isAddress(AUTHORITY) || !ethers.isAddress(REDEMPTION))
    throw new Error('AUTHORITY and REDEMPTION must be addresses');

  const redemptionAuthority = await new ethers.Contract(
    REDEMPTION,
    ['function authority() view returns (address)'],
    ethers.provider
  ).authority();
  if (ethers.getAddress(redemptionAuthority) !== ethers.getAddress(AUTHORITY))
    throw new Error(`Redemption authority is ${redemptionAuthority}, expected ${AUTHORITY}`);

  const constructorArgs = [AUTHORITY, REDEMPTION];
  const factory = await ethers.getContractFactory('InstantRedemption');
  const proxy = await upgrades.deployProxy(factory, [], { kind: 'uups', constructorArgs, initializer: false });
  await proxy.waitForDeployment();

  const implementation = await upgrades.erc1967.getImplementationAddress(proxy.target);
  console.log(`proxy: ${proxy.target}\ntx: ${proxy.deploymentTransaction().hash}\nimplementation: ${implementation}`);

  const manager = await ethers.getContractAt('PermissionManager', AUTHORITY);
  const [deployer] = await ethers.getSigners();
  const isAdmin = await manager.canCall(deployer, manager, manager.interface.getFunction('setRequirements').selector);
  // on mainnet the admin is the Safe: the setup is done there instead
  if (isAdmin) await setup(manager, proxy);
  else console.log('deployer is not admin: skipping setup, do it from the Safe');

  await run('verify:verify', { address: proxy.target, constructorArguments: constructorArgs }).catch(console.error);
}

async function setup(manager, proxy) {
  const setupTx = await manager.multicall([
    manager.interface.encodeFunctionData('addGroup', [proxy.target, WHITELISTED_GROUP]),
    manager.interface.encodeFunctionData('setRequirements', [
      proxy.target,
      [proxy.interface.getFunction('redeem').selector],
      [INSTANT_REDEEMER_GROUP],
    ]),
  ]);
  await setupTx.wait();
  console.log(`setup tx: ${setupTx.hash}`);
}

main().then(
  () => process.exit(0),
  (error) => {
    console.error(error);
    process.exit(1);
  }
);
