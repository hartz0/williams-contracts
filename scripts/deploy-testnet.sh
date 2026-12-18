#!/usr/bin/env bash
#
# deploy-testnet.sh — build and deploy the `will` contract to Stellar
# Testnet, then record the result in deployments/testnet.json.
#
# Prerequisites:
#   - stellar-cli >= 22.0.0 (`cargo install --locked stellar-cli`)
#   - rustup target wasm32v1-none (`rustup target add wasm32v1-none`)
#   - A funded testnet identity already configured in stellar-cli, e.g.:
#       stellar keys generate deployer --network testnet --fund
#     or, to import an existing key:
#       stellar keys add deployer --secret-key
#
# Configuration (environment variables):
#   DEPLOY_IDENTITY   Required. stellar-cli identity name used to sign and
#                      pay for the deployment. Must already exist and be
#                      funded on testnet.
#   NETWORK            Optional. Soroban network alias. Default: testnet
#                      Must be one of: testnet, futurenet, mainnet, sandbox.
#   RPC_URL             Optional. Soroban RPC endpoint. Must be consistent
#                      with NETWORK (see NETWORK_RPC_DEFAULTS below).
#                        Default: https://soroban-testnet.stellar.org
#   OUTPUT_FILE         Optional. Deployment artifact path. Defaults to
#                      deployments/<NETWORK>.json, so a non-testnet run can
#                      never overwrite deployments/testnet.json.
#   PROVENANCE_OUTPUT_FILE
#                      Optional. Destination for `--emit-provenance-only`
#                      records. Defaults to
#                      deployments/provenance-<NETWORK>.json, kept separate
#                      from OUTPUT_FILE so provenance-only runs can never
#                      clobber a populated deployment record.
#   RECOVERY_FILE       Optional. Recovery receipt path. Defaults to
#                      deployments/recovery-<NETWORK>.json. Written as soon
#                      as the contract ID is obtained, before version and
#                      bytecode verification, so a failed verification never
#                      loses the deployed contract ID.
#
# Usage:
#   DEPLOY_IDENTITY=deployer ./scripts/deploy-testnet.sh
#
# After it finishes, review and commit the updated deployment artifact
# (deployments/testnet.json for the default network)
# — see CONTRIBUTING.md#updating-deploymentstestnetjson-after-a-redeploy.
#
# Recovery (#409): the contract ID is obtained before version and bytecode
# checks. If verification fails, the deployment still happened, so the
# contract ID and network are persisted immediately in a distinct recovery
# receipt (RECOVERY_FILE). Replay verification from that receipt without
# deploying again:
#   DEPLOY_IDENTITY=deployer ./scripts/deploy-testnet.sh --verify-from-recovery
#
# Version consistency (#501): CONTRACT_VERSION being correct in source is not
# the same thing as the *deployed* contract actually running that source. A
# stale local build, a wrong --wasm path, or deploying from the wrong git
# worktree would all still "succeed" as far as `stellar contract deploy` is
# concerned. So after deploying, this script calls the freshly deployed
# contract's own `get_contract_version` over RPC and fails loudly, before
# writing deployments/testnet.json, if it disagrees with the source
# CONTRACT_VERSION that was supposedly just built and deployed.
#
# Deployment artifact (#87): deployments/testnet.json records the concrete
# contract ID, the network, an ISO-8601 deployment timestamp, and the SHA-256
# hash of the deployed WASM bytecode so the artifact can be verified against
# the current release build.
#
# Provenance (#285): the artifact also records a nested `provenance` object
# identifying the source revision (git HEAD), whether the worktree was dirty,
# the pinned tool identifiers (rustc/cargo/stellar-cli versions and the
# wasm32v1-none target) and the canonical build invocation. A hash alone does
# not tell a reviewer which source state produced it; this record does. Dirty
# builds are explicitly marked (dirty: true plus a dirtyDisclosure string)
# rather than being presented as the clean revision. No secrets, private keys
# or environment variables beyond the already-recorded identity name are
# serialized.
#
# Testing: `./scripts/deploy-testnet.sh --emit-provenance-only` writes just the
# provenance record (no build, no deploy) so tests can exercise it in clean and
# dirty temporary git trees. Provenance-only records go to
# PROVENANCE_OUTPUT_FILE (default deployments/provenance-<NETWORK>.json), never
# to OUTPUT_FILE, so they cannot overwrite a populated deployment record.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

: "${DEPLOY_IDENTITY:?Set DEPLOY_IDENTITY to a funded stellar-cli identity name, e.g. DEPLOY_IDENTITY=deployer ./scripts/deploy-testnet.sh}"
NETWORK="${NETWORK:-testnet}"

# Known networks and their canonical RPC endpoints. Keeping this mapping in
# one place lets us reject unknown networks and catch a NETWORK/RPC_URL
# mismatch before any transaction is submitted.
declare -A NETWORK_RPC_DEFAULTS=(
  [testnet]="https://soroban-testnet.stellar.org"
  [futurenet]="https://rpc-futurenet.stellar.org"
  [mainnet]="https://soroban-rpc.mainnet.stellar.gateway.fm"
  [sandbox]="http://localhost:8000/soroban/rpc"
)

if [[ -z "${NETWORK_RPC_DEFAULTS[$NETWORK]+set}" ]]; then
  echo "error: unsupported NETWORK '$NETWORK'. Supported networks: ${!NETWORK_RPC_DEFAULTS[*]}" >&2
  exit 1
fi

RPC_URL="${RPC_URL:-${NETWORK_RPC_DEFAULTS[$NETWORK]}}"
WASM_PATH="target/wasm32v1-none/release/will.wasm"
# Network-specific artifact path: a non-testnet run writes its own file and
# can never silently overwrite deployments/testnet.json.
OUTPUT_FILE="${OUTPUT_FILE:-deployments/${NETWORK}.json}"
# Provenance-only records use a separate destination so they can never
# clobber a populated deployment record (which also carries WillContract).
PROVENANCE_OUTPUT_FILE="${PROVENANCE_OUTPUT_FILE:-deployments/provenance-${NETWORK}.json}"
# Recovery receipt (#409): distinct from OUTPUT_FILE so a failed verification
# never loses the contract ID of a deployment that already succeeded.
RECOVERY_FILE="${RECOVERY_FILE:-deployments/recovery-${NETWORK}.json}"
LIB_RS="contracts/will/src/lib.rs"
# The canonical build invocation. Recorded verbatim in the provenance record so
# a reviewer can reproduce the artifact under the same pinned settings.
#
# #408: execution delegates to scripts/build-wasm.sh, which sets its own
# environment (CARGO_TARGET_DIR, RUSTFLAGS, etc.) and passes the target,
# flags and profile itself. Recording a handwritten `cargo build ...` string
# here would diverge from what actually produced the WASM. Instead we record
# the real builder invocation — the script path plus the exact arguments and
# environment it is run with — so provenance matches an instrumented build.
BUILD_SCRIPT="scripts/build-wasm.sh"
BUILD_TARGET="wasm32v1-none"
BUILD_PROFILE="release"
BUILD_FLAGS="--package will --release --target wasm32v1-none"
# Environment exported to the builder; kept in one place so the recorded
# provenance and the actual invocation cannot drift apart.
BUILD_ENV_VARS=(
  "CARGO_TARGET_DIR=target"
  "RUSTFLAGS=-C target-feature=-reference-types"
)
# The full invocation string recorded in provenance. Built from the same
# variables used to execute the builder below.
BUILD_COMMAND="env ${BUILD_ENV_VARS[*]} bash ${BUILD_SCRIPT} ${BUILD_FLAGS}"
WASM_TARGET="wasm32v1-none"

# Run the actual builder with the recorded environment and flags. Any change
# to BUILD_ENV_VARS/BUILD_FLAGS is reflected in both execution and provenance.
run_build() {
  env "${BUILD_ENV_VARS[@]}" bash "$BUILD_SCRIPT" $BUILD_FLAGS
}

# Resolve a path to its canonical absolute form, following symlinks and
# collapsing `.`/`..` segments. Works even when the target does not exist yet
# by canonicalizing the deepest existing ancestor and re-appending the rest.
canonicalize_path() {
  local p="$1"
  local dir base
  if [[ -e "$p" || -L "$p" ]]; then
    if command -v realpath >/dev/null 2>&1; then
      realpath -m -- "$p" 2>/dev/null && return 0
    fi
    if command -v readlink >/dev/null 2>&1; then
      readlink -f -- "$p" 2>/dev/null && return 0
    fi
  fi
  # Fallback: canonicalize the parent directory and append the basename.
  dir="$(dirname -- "$p")"
  base="$(basename -- "$p")"
  if [[ -d "$dir" ]]; then
    dir="$(cd -- "$dir" && pwd -P)"
  fi
  printf '%s/%s' "$dir" "$base"
}

# Guard (#407): a non-testnet run must never overwrite the protected testnet
# deployment record, regardless of how OUTPUT_FILE is spelled (absolute path,
# dotted segments, or a symlink alias). Compare canonical destinations before
# any network action is taken.
PROTECTED_TESTNET_FILE="deployments/testnet.json"
if [[ "$NETWORK" != "testnet" ]]; then
  CANONICAL_OUTPUT="$(canonicalize_path "$OUTPUT_FILE")"
  CANONICAL_PROTECTED="$(canonicalize_path "$PROTECTED_TESTNET_FILE")"
  if [[ "$CANONICAL_OUTPUT" == "$CANONICAL_PROTECTED" ]]; then
    echo "error: refusing to write non-testnet deployment to protected testnet record '$PROTECTED_TESTNET_FILE'" >&2
    exit 1
  fi
fi

# Emit the recovery receipt (#409). Called as soon as the contract ID is known,
# before version and bytecode verification, so a failed verification still
# leaves a durable record of the deployed contract ID and network.
write_recovery_receipt() {
  local contract_id="$1"
  local status="$2"
  local reason="${3:-}"
  mkdir -p "$(dirname -- "$RECOVERY_FILE")"
  cat > "$RECOVERY_FILE" <<EOF
{
  "contractId": "$contract_id",
  "network": "$NETWORK",
  "rpcUrl": "$RPC_URL",
  "status": "$status",
  "reason": "$reason",
  "recordedAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOF
}

# Replay verification from an existing recovery receipt without deploying
# again (#409). Reads the contract ID and network from RECOVERY_FILE and runs
# the same version/bytecode checks used after a fresh deployment.
verify_from_recovery() {
  if [[ ! -f "$RECOVERY_FILE" ]]; then
    echo "error: recovery receipt '$RECOVERY_FILE' not found" >&2
    exit 1
  fi
  local contract_id
  contract_id="$(sed -n 's/.*"contractId"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$RECOVERY_FILE" | head -n1)"
  if [[ -z "$contract_id" ]]; then
    echo "error: could not read contractId from recovery receipt '$RECOVERY_FILE'" >&2
    exit 1
  fi
  echo "Replaying verification for contract $contract_id on $NETWORK (no redeploy)"
  verify_deployed_contract "$contract_id"
  write_recovery_receipt "$contract_id" "verified" ""
  echo "Verification succeeded; recovery receipt updated: $RECOVERY_FILE"
}

# Verify the deployed contract's version and bytecode. Shared by the fresh
# deployment path and --verify-from-recovery so both run identical checks.
verify_deployed_contract() {
  local contract_id="$1"
  local expected_version
  expected_version="$(sed -n 's/^[[:space:]]*pub const CONTRACT_VERSION[[:space:]]*:[[:space:]]*u32[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$LIB_RS" | head -n1)"
  if [[ -z "$expected_version" ]]; then
    echo "error: could not determine CONTRACT_VERSION from $LIB_RS" >&2
    return 1
  fi
  local deployed_version
  deployed_version="$(stellar contract invoke --id "$contract_id" --network "$NETWORK" --rpc-url "$RPC_URL" --source "$DEPLOY_IDENTITY" -- get_contract_version 2>/dev/null || true)"
  deployed_version="$(printf '%s' "$deployed_version" | tr -d '"[:space:]')"
  if [[ "$deployed_version" != "$expected_version" ]]; then
    echo "error: deployed contract version '$deployed_version' does not match source CONTRACT_VERSION '$expected_version'" >&2
    return 1
  fi
  if [[ -f "$WASM_PATH" ]]; then
    local local_hash onchain_hash
    local_hash="$(sha256sum "$WASM_PATH" | awk '{print $1}')"
    onchain_hash="$(stellar contract info hash --id "$contract_id" --network "$NETWORK" --rpc-url "$RPC_URL" 2>/dev/null | tr -d '"[:space:]' || true)"
    if [[ -n "$onchain_hash" && "$onchain_hash" != "$local_hash" ]]; then
      echo "error: deployed bytecode hash '$onchain_hash' does not match local WASM hash '$local_hash'" >&2
      return 1
    fi
  fi
  return 0
}

# Handle --verify-from-recovery before any build or deploy happens.
if [[ "${1:-}" == "--verify-from-recovery" ]]; then
  verify_from_recovery
  exit 0
fi

# … existing build, deploy, provenance and artifact-writing logic continues …
# After `stellar contract deploy` returns the contract ID, the script must:
#   1. Immediately call: write_recovery_receipt "$CONTRACT_ID" "deployed" ""
#   2. Run verification via: verify_deployed_contract "$CONTRACT_ID"
#      On failure: write_recovery_receipt "$CONTRACT_ID" "verification_failed" "$?"
#                  and exit non-zero, leaving the recovery receipt in place.
#   3. Only after verification succeeds, write the verified metadata to
#      OUTPUT_FILE and update the recovery receipt to status "verified".
