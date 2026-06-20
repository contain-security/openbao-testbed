# Test-bed

Live test environment for the `openbao-plugin-secrets-gpg` plugin. Provides scripts to start an OpenBao instance in either dev or production-like mode, and a cross-check test suite that validates GnuPG interop.

> **Note on the PGP keys in `test-pgp-keys/`:** these are **disposable, passphraseless, test-only**
> RSA-2048 keypairs (`Alice Test <alice@test.local>`, `Bob Signer <bob@test.local>`) generated
> solely for this test-bed's cross-check suite. They protect nothing and must **never** be reused
> anywhere. They are committed intentionally so the suite runs hermetically (including in CI).

## Prerequisites

*   OpenBao `bao` binary built from the main repo. The scripts auto-discover it at  
    `../openbao/bin/bao` (the `openbao` repo, a sibling of this test-bed under the  
    project base). Build it with `(cd ../openbao && make dev)`, or set `BAO_BIN` to  
    point elsewhere.
*   Go toolchain (1.25.0+) for plugin compilation
*   GnuPG (`gpg`) and `jq` installed

## Scripts

| Script | Purpose |
| --- | --- |
| `common.env` | Shared paths and helpers (build, register, wait, stop) — sourced by other scripts |
| `start-dev.sh` | Build plugin, start dev server (in-memory, token=`root`), register and mount |
| `start-prod.sh` | Build plugin, start with file storage, init/unseal, register and mount |
| `stop.sh` | Stop the running instance (either mode) |
| `run-cross-checks.sh` | 11 GnuPG interop tests — auto-detects token from `init.json` or falls back to `root` |

## Usage

### Dev mode

```
bash test-bed/start-dev.sh
bash test-bed/run-cross-checks.sh
bash test-bed/stop.sh
```

### Non-dev (production-like) mode

```
bash test-bed/start-prod.sh --fresh
bash test-bed/run-cross-checks.sh
bash test-bed/stop.sh
```

## Options

### `start-dev.sh`

| Flag | Effect |
| --- | --- |
| `--no-build` | Skip plugin recompilation, use existing binary |

### `start-prod.sh`

| Flag | Effect |
| --- | --- |
| `--no-build` | Skip plugin recompilation, use existing binary |
| `--fresh` | Wipe file storage and init state before starting (clean slate) |

### Environment variables

| Variable | Default | Description |
| --- | --- | --- |
| `BAO_BIN` | `../openbao/bin/bao` | Path to the `bao` binary (auto-discovered from the main repo if unset) |
| `BAO_ADDR` | `http://127.0.0.1:8200` | OpenBao server address |
| `BAO_TOKEN` | auto-detected | Root token; reads from `init.json` in prod mode, defaults to `root` in dev mode |

## Cross-check tests

The `run-cross-checks.sh` suite validates 11 scenarios:

1.  Key CRUD (create, read, list, delete)
2.  Sign via plugin, verify with gpg
3.  Sign with gpg, verify via plugin
4.  Encrypt via plugin, decrypt with gpg
5.  Encrypt with gpg, decrypt via plugin
6.  Encrypt+sign round-trip with signer verification
7.  Wrong signer rejection
8.  Key import from gpg into plugin
9.  Key export from plugin, sign in gpg, verify via plugin

## Directory layout

```
test-bed/
├── common.env              # Shared environment and helper functions
├── start-dev.sh            # Start in dev mode
├── start-prod.sh           # Start in non-dev mode
├── stop.sh                 # Stop server
├── run-cross-checks.sh     # Test suite
├── readme.md               # This file
├── openbao-instance/
│   ├── config.hcl          # Server config (used by non-dev mode)
│   ├── plugins/            # Plugin binary (gitignored)
│   ├── data/               # File storage (gitignored)
│   ├── logs/               # Server logs (gitignored)
│   ├── server.pid          # PID file (gitignored)
│   └── init.json           # Init credentials (gitignored)
└── test-pgp-keys/
    ├── alice-private.asc   # Alice RSA-2048 test key
    ├── alice-public.asc
    ├── bob-private.asc     # Bob RSA-2048 test key
    └── bob-public.asc
```