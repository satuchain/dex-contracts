require("@nomicfoundation/hardhat-toolbox");
require("dotenv").config();

const { PRIVATE_KEY, PK_API_KEY } = process.env;

const ACCOUNTS = PRIVATE_KEY
  ? [PRIVATE_KEY.startsWith("0x") ? PRIVATE_KEY : `0x${PRIVATE_KEY}`]
  : [];

module.exports = {
  solidity: {
    compilers: [
      { version: "0.5.16", settings: { optimizer: { enabled: true, runs: 200 } } },
      { version: "0.6.6",  settings: { optimizer: { enabled: true, runs: 200 } } },
      { version: "0.8.4",  settings: { optimizer: { enabled: true, runs: 200 } } },
      { version: "0.8.20", settings: { optimizer: { enabled: true, runs: 200 } } },
      { version: "0.8.24", settings: { optimizer: { enabled: true, runs: 200 } } },
      { version: "0.8.28", settings: { optimizer: { enabled: true, runs: 200 }, evmVersion: "cancun" } }
    ]
  },
  networks: {
    hardhat: {},

    /* ------------------------- SATU TESTNET ---------------------------- */
    satutestnet: {
      url: "https://rpc-testnet.satuchain.com",
      chainId: 17081945,
      accounts: ACCOUNTS,
      gas: "auto",
      gasPrice: 1_000_000_000, // 1 gwei
      allowUnlimitedContractSize: true,
    },

    /* ------------------------- SATU MAINNET ------------------------------ */
    satumainnet: {
      url: "https://rpc-mainnet.satuchain.com",
      chainId: 10111945,
      accounts: ACCOUNTS,
      gas: "auto",
      gasPrice: 1_000_000_000, // 1 gwei
    },

    /* --------------------------- BSC MAINNET ----------------------------- */
    bsc: {
      url: "https://bsc-dataseed4.ninicoin.io",
      chainId: 56,
      accounts: ACCOUNTS,
      gas: "auto",
      gasPrice: 2_000_000_000, // 2 gwei
    },
  },
  etherscan: {
    apiKey: {
      satutestnet: PK_API_KEY || "",
      satumainnet: PK_API_KEY || "",
      bsc: PK_API_KEY || "",
    },
    customChains: [
      /* ------------------------- SATU TESTNET --------------------------- */
      {
        network: "satutestnet",
        chainId: 17081945,
        urls: {
          apiURL: "https://testnet.satuchain.com/api",
          browserURL: "https://testnet.satuchain.com",
        },
      },

      /* ------------------------- SATU MAINNET --------------------------- */
      {
        network: "satumainnet",
        chainId: 10111945,
        urls: {
          apiURL: "https://stuscan.com/api",
          browserURL: "https://stuscan.com",
        },
      },
    ],
  },
  paths: {
    sources: "./contracts",
    tests: "./test",
    cache: "./cache",
    artifacts: "./artifacts"
  }
};
