#!/usr/bin/env bash
# Large-file streaming cross-check for openbao-plugin-secrets-gpg
#
# Purpose
# -------
# Exercises the STREAMING encrypt/decrypt interface
# (gpg/encrypt-stream/*, gpg/decrypt-stream/*) with a data file LARGER THAN
# 750 MB, to cross-check the reported issue that the streaming path cannot
# handle large data. The single-shot /encrypt and /decrypt paths are NOT
# tested here — this is specifically about the chunked session API.
#
# It runs three independent phases, each asserting the DESIRED behaviour
# (a full, integrity-correct round-trip of the whole file):
#
#   PHASE 1  plugin stream-ENCRYPT of the >750 MB plaintext        (encrypt path)
#   PHASE 2  plugin stream-DECRYPT of a GnuPG-produced ciphertext  (decrypt path)
#            whose plaintext is the same >750 MB file
#   PHASE 3  full plugin round-trip: stream-encrypt then           (end-to-end)
#            stream-decrypt, SHA-256 must match the original
#            (only runs if PHASE 1 produced a complete ciphertext)
#
# Because the current plugin enforces hard per-session caps
# (encrypt-stream input 512 MB; decrypt-stream decrypted output 32 MB; see
# ../openbao-plugin-secrets-gpg/gpg/stream_session.go and
# ../openbao-plugin-secrets-gpg/Security-issues_todo.md), a >750 MB file
# CANNOT round-trip today: PHASE 1 aborts at ~512 MB and PHASE 2 aborts at
# ~32 MB. This script asserts the behaviour we WANT, so it currently fails
# RED and prints the exact server error — that failure IS the cross-check
# confirming the issue. When the caps are made configurable / lifted, the
# same script turns GREEN with no edits.
#
# Prerequisites: a running OpenBao instance with the gpg plugin mounted
#   bash test-bed/start-dev.sh        # then run this script
#
# Configuration (env vars):
#   SIZE_MB                plaintext size in MiB                  (default 800; must be > 750)
#   CHUNK_BYTES            per-chunk size in bytes (cap is 4 MiB) (default 4000000)
#   LARGE_STREAM_WORKDIR   scratch dir for the big files          (default: a fresh mktemp dir)
#   KEEP_FILES            "1" to keep scratch files for debugging (default: 0, cleaned up)
set -uo pipefail
# NOTE: deliberately no `-e` — chunk updates are expected to fail when a cap
# is hit; we detect and report that rather than aborting the whole script.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
export BAO_ADDR=${BAO_ADDR:-http://127.0.0.1:8200}

SIZE_MB=${SIZE_MB:-800}
CHUNK_BYTES=${CHUNK_BYTES:-4000000}
KEEP_FILES=${KEEP_FILES:-0}
KEY_NAME="large-stream-test"

# Hard caps the plugin currently enforces (for reporting only; keep in sync
# with gpg/stream_session.go). Used purely to annotate the output.
ENCRYPT_INPUT_CAP_MB=512
DECRYPT_OUTPUT_CAP_MB=32
CHUNK_CAP_BYTES=$((4 * 1024 * 1024))

# =============================================
#  Prerequisite checks
# =============================================
echo "Checking prerequisites..."

MISSING=()
for tool in jq gpg curl base64 split dd sha256sum stat; do
    command -v "$tool" >/dev/null 2>&1 || MISSING+=("$tool")
done
if [ ${#MISSING[@]} -gt 0 ]; then
    echo "ERROR: Required tools not found: ${MISSING[*]}"
    exit 1
fi

if [ "$SIZE_MB" -le 750 ]; then
    echo "ERROR: SIZE_MB must be > 750 (got $SIZE_MB); the point is to exceed 750 MB."
    exit 1
fi
if [ "$CHUNK_BYTES" -gt "$CHUNK_CAP_BYTES" ]; then
    echo "ERROR: CHUNK_BYTES ($CHUNK_BYTES) exceeds the plugin per-chunk cap of $CHUNK_CAP_BYTES bytes (4 MiB)."
    echo "       Updates would be rejected outright. Lower CHUNK_BYTES."
    exit 1
fi

# Locate bao binary: BAO_BIN env > main repo binary > PATH (mirrors run-cross-checks.sh)
REPO_BAO="$(cd "$SCRIPT_DIR/.." 2>/dev/null && pwd)/openbao/bin/bao"
if [ -n "${BAO_BIN:-}" ]; then
    BAO="$BAO_BIN"
elif [ -x "$REPO_BAO" ]; then
    BAO="$REPO_BAO"
elif command -v bao >/dev/null 2>&1; then
    BAO="$(command -v bao)"
else
    echo "ERROR: bao binary not found. Set BAO_BIN=/path/to/bao or add bao to PATH."
    exit 1
fi

# Auto-detect token: BAO_TOKEN env > init.json (non-dev) > "root" (dev)
if [ -z "${BAO_TOKEN:-}" ]; then
    INIT_FILE="$SCRIPT_DIR/openbao-instance/init.json"
    if [ -f "$INIT_FILE" ]; then
        export BAO_TOKEN=$(jq -r '.root_token' "$INIT_FILE")
    else
        export BAO_TOKEN=root
    fi
fi

# Server reachable
if ! curl -sf "$BAO_ADDR/v1/sys/health" >/dev/null 2>&1; then
    echo "ERROR: OpenBao server not reachable at $BAO_ADDR"
    echo "  Start it with: bash test-bed/start-dev.sh"
    exit 1
fi
# Plugin mounted
if ! "$BAO" secrets list 2>/dev/null | grep -q "^gpg/"; then
    echo "ERROR: GPG plugin not mounted at gpg/. Start it with: bash test-bed/start-dev.sh"
    exit 1
fi

# Disk-space sanity: we need roughly 3x the plaintext (plaintext + ciphertext + recovered).
NEED_KB=$(( SIZE_MB * 1024 * 3 + 524288 ))   # 3x + ~512 MB headroom
WORKDIR=${LARGE_STREAM_WORKDIR:-$(mktemp -d)}
mkdir -p "$WORKDIR"
AVAIL_KB=$(df -Pk "$WORKDIR" | awk 'NR==2 {print $4}')
if [ "${AVAIL_KB:-0}" -lt "$NEED_KB" ]; then
    echo "ERROR: not enough free space in $WORKDIR"
    echo "  need ~$((NEED_KB / 1024)) MB, have $((AVAIL_KB / 1024)) MB."
    echo "  Set LARGE_STREAM_WORKDIR to a roomier filesystem."
    exit 1
fi

export GNUPGHOME=$(mktemp -d)
cleanup() {
    "$BAO" delete "gpg/keys/$KEY_NAME" >/dev/null 2>&1 || true
    rm -rf "$GNUPGHOME"
    if [ "$KEEP_FILES" = "1" ]; then
        echo "(KEEP_FILES=1) scratch files left in: $WORKDIR"
    else
        rm -rf "$WORKDIR"
    fi
}
trap cleanup EXIT

PASS=0
FAIL=0
pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

# bao_json <path> [k=v ...] : run `bao write -force -format=json`, never abort
# the script on failure. Flags (-force, -format) MUST precede the path, so they
# are baked in here; callers pass only k=v data pairs. -force is harmless when
# data is supplied (it merely permits a write with no data, needed by start/
# finalize). Sets BAO_RC (exit code) and BAO_OUT (combined output).
bao_json() {
    local path="$1"; shift
    BAO_OUT=$("$BAO" write -force -format=json "$path" "$@" 2>&1)
    BAO_RC=$?
}

echo "Prerequisites OK."
echo ""
echo "============================================="
echo "  GPG Plugin — Large-File STREAMING Cross-Check"
echo "============================================="
echo "  plaintext size : ${SIZE_MB} MiB  (> 750 MB target)"
echo "  chunk size     : ${CHUNK_BYTES} bytes"
echo "  bao binary     : $BAO"
echo "  work dir       : $WORKDIR"
echo "  current caps   : encrypt-stream input ${ENCRYPT_INPUT_CAP_MB} MB, decrypt-stream output ${DECRYPT_OUTPUT_CAP_MB} MB"
echo "============================================="
echo ""

# =============================================
#  Key setup
# =============================================
echo "Setting up key '$KEY_NAME' and GnuPG keyring..."
"$BAO" delete "gpg/keys/$KEY_NAME" >/dev/null 2>&1 || true
# RSA-2048 generation is a probabilistic prime search and can occasionally
# exceed the request deadline ("context deadline exceeded"); retry a few times.
key_created=0
for attempt in 1 2 3; do
    if "$BAO" write "gpg/keys/$KEY_NAME" real_name="Large Stream Test" \
            email="largestream@test.local" generate=true key_bits=2048 exportable=true >/dev/null 2>&1; then
        key_created=1
        break
    fi
    echo "  keygen attempt $attempt failed, retrying..."
    "$BAO" delete "gpg/keys/$KEY_NAME" >/dev/null 2>&1 || true
done
if [ "$key_created" -ne 1 ]; then
    echo "ERROR: failed to create key '$KEY_NAME' after 3 attempts"
    exit 1
fi
FINGERPRINT=$("$BAO" read -field=fingerprint "gpg/keys/$KEY_NAME" 2>/dev/null)
"$BAO" read -field=public_key "gpg/keys/$KEY_NAME" 2>/dev/null | gpg --batch --import 2>/dev/null
if [ -z "$FINGERPRINT" ]; then
    echo "ERROR: could not read key fingerprint"
    exit 1
fi
echo "  fingerprint: $FINGERPRINT"
echo ""

# =============================================
#  Raise the streaming caps so the large round-trip is permitted.
#  Post-fix this enables >750 MB streaming. On an older plugin build without the
#  gpg/config endpoint this write simply fails and the built-in caps stay in
#  force (the script then documents the failure exactly as it did before).
# =============================================
echo "Enabling large-data streaming via gpg/config (max_stream_bytes=0, max_plaintext_size=0)..."
if "$BAO" write gpg/config max_stream_bytes=0 max_plaintext_size=0 session_timeout_seconds=3600 >/dev/null 2>&1; then
    echo "  caps raised (0 = unlimited)."
else
    echo "  WARNING: 'bao write gpg/config' failed — this plugin build may predate the"
    echo "           configurable-caps fix. Streaming caps remain at defaults; expect"
    echo "           PHASE 1/2 to abort at 512 MB / 32 MB."
fi
echo ""

# =============================================
#  Generate the >750 MB plaintext (incompressible, so caps are not masked
#  by PGP compression).
# =============================================
PLAINTEXT="$WORKDIR/plaintext.bin"
echo "Generating ${SIZE_MB} MiB of random plaintext (incompressible)..."
dd if=/dev/urandom of="$PLAINTEXT" bs=1M count="$SIZE_MB" status=none
ORIG_HASH=$(sha256sum "$PLAINTEXT" | awk '{print $1}')
ORIG_SIZE=$(stat -c%s "$PLAINTEXT")
echo "  $PLAINTEXT  ($ORIG_SIZE bytes, sha256=${ORIG_HASH:0:16}...)"
echo ""

# stream_encrypt <infile> <ct_outfile>
# Returns 0 only if the ENTIRE file was encrypted and finalized. On a cap
# (or any) failure, sets STREAM_ERR to the server message and returns 1.
STREAM_ERR=""
stream_encrypt() {
    local infile="$1" outfile="$2"
    local size blocks i sid b64
    size=$(stat -c%s "$infile")
    blocks=$(( (size + CHUNK_BYTES - 1) / CHUNK_BYTES ))
    : > "$outfile"

    bao_json "gpg/encrypt-stream/$KEY_NAME/start"
    if [ "$BAO_RC" -ne 0 ]; then STREAM_ERR="start: $BAO_OUT"; return 1; fi
    sid=$(echo "$BAO_OUT" | jq -r '.data.session_id')
    echo "$BAO_OUT" | jq -r '.data.data' | base64 -d >> "$outfile"

    for (( i = 0; i < blocks; i++ )); do
        dd if="$infile" bs="$CHUNK_BYTES" skip="$i" count=1 status=none 2>/dev/null \
            | base64 -w0 > "$WORKDIR/_chunk.b64"
        bao_json "gpg/encrypt-stream/$KEY_NAME/update" \
            session_id="$sid" data=@"$WORKDIR/_chunk.b64"
        if [ "$BAO_RC" -ne 0 ]; then
            STREAM_ERR="$(echo "$BAO_OUT" | tr '\n' ' ' | sed 's/  */ /g')"
            echo "    (encrypt aborted at chunk $((i + 1))/$blocks, ~$(( (i * CHUNK_BYTES) / 1024 / 1024 )) MB in)"
            return 1
        fi
        echo "$BAO_OUT" | jq -r '.data.data' | base64 -d >> "$outfile"
    done

    bao_json "gpg/encrypt-stream/$KEY_NAME/finalize" session_id="$sid"
    if [ "$BAO_RC" -ne 0 ]; then STREAM_ERR="finalize: $BAO_OUT"; return 1; fi
    echo "$BAO_OUT" | jq -r '.data.data' | base64 -d >> "$outfile"
    return 0
}

# stream_decrypt <ct_infile> <pt_outfile>
# Returns 0 only if the WHOLE ciphertext decrypted and finalized. On a cap
# (or any) failure, sets STREAM_ERR and returns 1.
stream_decrypt() {
    local infile="$1" outfile="$2"
    local size blocks i sid
    size=$(stat -c%s "$infile")
    blocks=$(( (size + CHUNK_BYTES - 1) / CHUNK_BYTES ))
    : > "$outfile"

    # First block -> start (must carry the PKESK header)
    dd if="$infile" bs="$CHUNK_BYTES" skip=0 count=1 status=none 2>/dev/null \
        | base64 -w0 > "$WORKDIR/_chunk.b64"
    bao_json "gpg/decrypt-stream/$KEY_NAME/start" data=@"$WORKDIR/_chunk.b64"
    if [ "$BAO_RC" -ne 0 ]; then STREAM_ERR="start: $(echo "$BAO_OUT" | tr '\n' ' ')"; return 1; fi
    sid=$(echo "$BAO_OUT" | jq -r '.data.session_id')
    echo "$BAO_OUT" | jq -r '.data.data' | base64 -d >> "$outfile"

    for (( i = 1; i < blocks; i++ )); do
        dd if="$infile" bs="$CHUNK_BYTES" skip="$i" count=1 status=none 2>/dev/null \
            | base64 -w0 > "$WORKDIR/_chunk.b64"
        bao_json "gpg/decrypt-stream/$KEY_NAME/update" \
            session_id="$sid" data=@"$WORKDIR/_chunk.b64"
        if [ "$BAO_RC" -ne 0 ]; then
            STREAM_ERR="$(echo "$BAO_OUT" | tr '\n' ' ' | sed 's/  */ /g')"
            echo "    (decrypt aborted at chunk $((i + 1))/$blocks, ~$(( (i * CHUNK_BYTES) / 1024 / 1024 )) MB of ciphertext in)"
            return 1
        fi
        echo "$BAO_OUT" | jq -r '.data.data' | base64 -d >> "$outfile"
    done

    bao_json "gpg/decrypt-stream/$KEY_NAME/finalize" session_id="$sid"
    if [ "$BAO_RC" -ne 0 ]; then STREAM_ERR="finalize: $(echo "$BAO_OUT" | tr '\n' ' ')"; return 1; fi
    echo "$BAO_OUT" | jq -r '.data.data' | base64 -d >> "$outfile"
    return 0
}

PLUGIN_CT="$WORKDIR/plugin_ciphertext.bin"
GPG_CT="$WORKDIR/gpg_ciphertext.bin"

# =============================================
#  PHASE 1 — plugin stream-ENCRYPT of the large plaintext
# =============================================
echo "PHASE 1: plugin stream-ENCRYPT of ${SIZE_MB} MiB"
PHASE1_OK=0
if stream_encrypt "$PLAINTEXT" "$PLUGIN_CT"; then
    CT_SIZE=$(stat -c%s "$PLUGIN_CT")
    pass "stream-encrypt produced a complete ciphertext ($CT_SIZE bytes)"
    PHASE1_OK=1
else
    fail "stream-encrypt of ${SIZE_MB} MiB did not complete — server said: ${STREAM_ERR:-<none>}"
fi
echo ""

# =============================================
#  PHASE 2 — plugin stream-DECRYPT of a GnuPG-made large ciphertext
#  (independently exercises the decrypt path past its own cap)
# =============================================
echo "PHASE 2: plugin stream-DECRYPT of a GnuPG ciphertext (${SIZE_MB} MiB plaintext)"
echo "  GnuPG-encrypting plaintext to $FINGERPRINT (compress: none)..."
if gpg --batch --yes --trust-model always --compress-algo none \
       --encrypt --recipient "$FINGERPRINT" --output "$GPG_CT" "$PLAINTEXT" 2>/dev/null \
   && [ -s "$GPG_CT" ]; then
    RECOVERED2="$WORKDIR/recovered_phase2.bin"
    if stream_decrypt "$GPG_CT" "$RECOVERED2"; then
        REC_HASH=$(sha256sum "$RECOVERED2" | awk '{print $1}')
        if [ "$REC_HASH" = "$ORIG_HASH" ]; then
            pass "stream-decrypt recovered the full ${SIZE_MB} MiB (SHA-256 match)"
        else
            fail "stream-decrypt completed but SHA-256 mismatch (data corruption)"
        fi
    else
        fail "stream-decrypt of ${SIZE_MB} MiB did not complete — server said: ${STREAM_ERR:-<none>}"
    fi
else
    fail "could not produce a GnuPG ciphertext for the decrypt test (gpg encrypt failed)"
fi
echo ""

# =============================================
#  PHASE 3 — full plugin round-trip (only if PHASE 1 yielded a full ciphertext)
# =============================================
echo "PHASE 3: full plugin round-trip (stream-encrypt -> stream-decrypt)"
if [ "$PHASE1_OK" = "1" ]; then
    RECOVERED3="$WORKDIR/recovered_phase3.bin"
    if stream_decrypt "$PLUGIN_CT" "$RECOVERED3"; then
        REC_HASH=$(sha256sum "$RECOVERED3" | awk '{print $1}')
        if [ "$REC_HASH" = "$ORIG_HASH" ]; then
            pass "full plugin streaming round-trip preserved ${SIZE_MB} MiB (SHA-256 match)"
        else
            fail "round-trip completed but SHA-256 mismatch (data corruption)"
        fi
    else
        fail "round-trip decrypt did not complete — server said: ${STREAM_ERR:-<none>}"
    fi
else
    echo "  SKIP: PHASE 1 did not produce a complete ciphertext, nothing to decrypt."
fi
echo ""

# =============================================
#  Summary
# =============================================
echo "============================================="
echo "  Results: $PASS passed, $FAIL failed"
echo "============================================="
if [ "$FAIL" -ne 0 ]; then
    echo ""
    echo "Interpretation: a >750 MB file did NOT survive the streaming interface."
    echo "This matches the reported issue. Current hard caps in"
    echo "  ../openbao-plugin-secrets-gpg/gpg/stream_session.go"
    echo "  - encrypt-stream total input : ${ENCRYPT_INPUT_CAP_MB} MB (defaultMaxStreamBytes)"
    echo "  - decrypt-stream decrypted out: ${DECRYPT_OUTPUT_CAP_MB} MB (defaultMaxPlaintextSize)"
    echo "block large-data streaming. See Security-issues_todo.md (item: 'Hard"
    echo "server-side caps block the 1TB operational mode'). When those caps are"
    echo "made configurable/raised, re-run this script — it should pass unchanged."
fi

[ "$FAIL" -eq 0 ] && exit 0 || exit 1
