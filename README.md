<p align="center">
  <img src="https://raw.githubusercontent.com/satuchain/config/refs/heads/main/images/satu-logo.png" alt="SatuChain" width="160" />
</p>

# SatuChain DEX Contracts

Smart contracts powering the SatuChain DEX ecosystem.

## Overview

| Module | Path | Description |
| --- | --- | --- |
| Core DEX | [contracts/SatuDexFactory.sol](contracts/SatuDexFactory.sol), [contracts/SatuDexPair.sol](contracts/SatuDexPair.sol), [contracts/SatuDexRouter.sol](contracts/SatuDexRouter.sol) | Uniswap-V2-style AMM (factory, pair, router). |
| Aggregator | [contracts/aggregator/](contracts/aggregator/) | Multi-hop / multi-DEX swap aggregator. |
| Farms | [contracts/Farms/](contracts/Farms/) | MasterChef-style yield farms with native rewards, vesting, leaderboards. |
| Staking | [contracts/Staking/](contracts/Staking/) | Multi-pool staking with reward vault and event rewards. |
| Locker | [contracts/Locker/](contracts/Locker/) | LP/token time locks and a token factory. |
| Marketplace | [contracts/Marketplace/](contracts/Marketplace/) | NFT marketplace and collection factory. |
| Tokens | [contracts/AlphaToken.sol](contracts/AlphaToken.sol), [contracts/USDT.sol](contracts/USDT.sol) | Reference token implementations. |
| Utilities | [contracts/Multicall3.sol](contracts/Multicall3.sol), [contracts/SatuGaslessFaucet.sol](contracts/SatuGaslessFaucet.sol) | Multicall and a gasless faucet. |
| Interfaces | [contracts/interfaces/](contracts/interfaces/) | Shared Solidity interfaces. |

## Requirements

- Node.js >= 18
- npm or yarn
- A funded EOA on the target chain for deployments

## Setup

```bash
npm install
cp .env.example .env
# fill in PRIVATE_KEY, FACTORY_ADDRESS, WETH_ADDRESS, PK_API_KEY
```

The supported networks are defined in [hardhat.config.js](hardhat.config.js): `satutestnet`, `satumainnet`, `bsc`.

## Compile

```bash
npm run compile
```

The project pins multiple Solidity versions (0.5.16 / 0.6.6 / 0.8.4 / 0.8.20 / 0.8.24 / 0.8.28) — Hardhat selects the right compiler per file based on each source's pragma.

## Deploy — Router only

A single deploy script is provided, scoped to `SatuDexRouter`. The Factory and WETH contracts must already be deployed on the target chain; pass their addresses via env.

```bash
# .env
FACTORY_ADDRESS=0x...
WETH_ADDRESS=0x...

# Pick a network from hardhat.config.js
npm run deploy:router -- --network satutestnet
# or: --network satumainnet
# or: --network bsc
```

The script prints the deployed Router address on success.

## Deployments — SatuChain

Live core contracts on SatuChain:

| Contract | Address |
| --- | --- |
| Multicall3 | `0xd2ac513f50bcf8fb57ea1355f65db5e8fc0bf28d` |
| SatuDexFactory | `0x8428b92d3e3d35e690183cb76f4e51c713539b0c` |
| SatuDexRouter | `0x48d94e9b1ff10288b2ddf537b473ac181d670b8a` |

**INIT_CODE_PAIR_HASH** (used by off-chain pair-address derivation):

```text
0x6615a84922f0f24027e7725e946edabbe634f417fd012d5803eb2c962ae026ff
```

## License

MIT — see [LICENSE](LICENSE).
