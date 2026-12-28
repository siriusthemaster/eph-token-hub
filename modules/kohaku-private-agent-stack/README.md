# eph-network

Separate economic settlement layer for the private agent stack. See [docs/EPH_PRIVACY_ECONOMICS.md](docs/EPH_PRIVACY_ECONOMICS.md).

```sh
forge build
forge test -vv
sh scripts/fuzz-commit-seeded.sh
slither . --fail-high --exclude-dependencies
```

Local only. Not deployed.
