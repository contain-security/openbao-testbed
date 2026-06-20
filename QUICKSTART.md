# Test-bed quickstart

Quick guide to build OpenBao, then start this test-bed and run the GPG-plugin
interop tests. Commands below assume you are in this `test-bed/` directory; the
scripts also work from any directory.

## Layout

This test-bed sits alongside the two repos it drives:

```
..
├── openbao/                      # main OpenBao source → builds bin/bao (the binary under test)
├── openbao-plugin-secrets-gpg/   # the GPG secrets-engine plugin source
└── test-bed/                     # scripts + config + test keys (you are here)
```

The scripts auto-discover the binary at `../openbao/bin/bao` and build the plugin
from `../openbao-plugin-secrets-gpg/`, so the two repos just need to sit as
siblings of this directory.

## Prerequisites

- **Go 1.25+** — `make dev` uses `GOTOOLCHAIN=auto`, so the right toolchain is
  fetched automatically if your `go` is older.
- **gpg**, **jq**, **curl**, **base64** — used by the interop test suite.

```bash
go version            # any 1.25.x, or older with network access
gpg --version; jq --version
```

## 1. Build the `bao` binary

Build it once from the main repo. Re-run only when `openbao/` changes.

```bash
cd ../openbao
make dev              # outputs ./bin/bao  (~3-5 min on a cold build)
cd ../test-bed
```

## 2. Start the test-bed (dev mode)

Builds the plugin, starts an in-memory dev server, then registers + mounts the
plugin at `gpg/`.

```bash
bash start-dev.sh
```

Ready output:

```
=== Dev instance ready ===
  BAO_ADDR=http://127.0.0.1:8200
  BAO_TOKEN=root
```

Re-run faster without recompiling the plugin: `bash start-dev.sh --no-build`

## 3. Run the tests

The suite spins up an isolated GnuPG keyring and checks plugin↔gpg interop in
both directions (sign/verify, encrypt/decrypt, import/export, signer rejection).

```bash
bash run-cross-checks.sh
```

Expected:

```
=============================================
  Results: 11 passed, 0 failed
=============================================
```

## 4. Stop

```bash
bash stop.sh
```

## Production-like mode (optional)

Tests the plugin under real file storage + init/unseal/auth instead of dev mode:

```bash
bash start-prod.sh --fresh   # wipe state and start clean
bash run-cross-checks.sh     # auto-detects the root token from init.json
bash stop.sh
```

## Notes

- **Binary selection:** `BAO_BIN` (if set) > `../openbao/bin/bao` > `bao` on
  `PATH`. Set `BAO_BIN=/path/to/bao` to test a different build.
- **Server logs:** `openbao-instance/logs/server.log`
- **Talk to the running instance directly:**
  ```bash
  export BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN=root
  ../openbao/bin/bao secrets list
  ```

See [readme.md](readme.md) for the full script/flag/option reference and a
description of each cross-check.
