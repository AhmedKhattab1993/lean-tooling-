#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 1 ]; then
  echo "Usage: $0 <config-path-relative-to-lean> [launcher-args...]" >&2
  exit 1
fi

CONFIG_PATH=$1
shift || true
ADDITIONAL_ARGS=("$@")

# Provider alias for polygon (bash 3.2 compatible - no associative arrays)
POLYGON_PROVIDER="QuantConnect.Lean.DataSource.Polygon.PolygonDataProvider"

NEEDS_POLYGON_PROVIDER=0

# Translate provider aliases (bash 3.2 compatible version)
function to_lower() {
  echo "$1" | tr '[:upper:]' '[:lower:]'
}

function get_provider_alias() {
  local value=$1
  local lowered=$(to_lower "$value")
  if [[ "${lowered}" == "polygon" ]]; then
    echo "${POLYGON_PROVIDER}"
    return 0
  fi
  echo "${value}"
}

# Translate provider aliases in ADDITIONAL_ARGS (handle empty array case for bash 3.2)
translated_args=()
i=0
arg_count=${#ADDITIONAL_ARGS[@]}
while [[ $i -lt $arg_count ]]; do
  token="${ADDITIONAL_ARGS[$i]}"
  effective_flag="${token}"
  # Handle --data-provider-historical -> --history-provider rename
  if [[ "${token}" == "--data-provider-historical" ]]; then
    effective_flag="--history-provider"
  fi
  case "${token}" in
    --data-provider|--data-provider-historical|--data-provider-live|--data-provider-event|--history-provider)
      translated_args+=("${effective_flag}")
      if [[ $((i+1)) -lt $arg_count ]]; then
        value="${ADDITIONAL_ARGS[$((i+1))]}"
        lowered=$(to_lower "$value")
        translated_args+=("$(get_provider_alias "$value")")
        if [[ "${lowered}" == "polygon" ]]; then
          NEEDS_POLYGON_PROVIDER=1
        fi
        i=$((i+2))
        continue
      fi
      ;;
    *)
      translated_args+=("${token}")
      ;;
  esac
  i=$((i+1))
done
if [[ ${#translated_args[@]} -gt 0 ]]; then
  ADDITIONAL_ARGS=("${translated_args[@]}")
else
  ADDITIONAL_ARGS=()
fi

# If the caller requested the polygon alias but didn't specify an explicit
# data-provider flag, ensure the Lean config uses the Polygon provider.
# Polygon data source implements history and live queue handlers but not IDataProvider,
# so we intentionally leave the data-provider setting alone.

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
COMPOSE_CMD=${COMPOSE_CMD:-docker compose}
PROFILE=${COMPOSE_PROFILE:-backtest}
SERVICE=${COMPOSE_SERVICE:-algorithm-runner}
BACKTEST_TIMEOUT=${LEAN_BACKTEST_TIMEOUT:-900}

PROJECT_ROOT=${LEAN_PROJECT_ROOT:-$(pwd)}
LEAN_DIR_HOST=${LEAN_DIR_HOST:-"${PROJECT_ROOT}/lean"}

LEAN_DIR_ABS=$(cd "${LEAN_DIR_HOST}" && pwd)
CONFIG_PATH_HOST="${LEAN_DIR_ABS}/${CONFIG_PATH}"
BASE_CONFIG_HOST="${LEAN_DIR_ABS}/lean.json"

CONFIG_DIR=$(dirname "${CONFIG_PATH}")
if [[ "${CONFIG_DIR}" == "." ]]; then
  CONFIG_DIR=""
fi

TMP_DIR="${LEAN_DIR_ABS}/.tmp"
mkdir -p "${TMP_DIR}"
# Mac mktemp requires X's at the end - create temp then rename
MERGED_CONFIG_TMP=$(mktemp "${TMP_DIR}/merged-config-XXXXXX")
MERGED_CONFIG_HOST="${MERGED_CONFIG_TMP}.json"
mv "${MERGED_CONFIG_TMP}" "${MERGED_CONFIG_HOST}"

python3 - "$BASE_CONFIG_HOST" "$CONFIG_PATH_HOST" "$MERGED_CONFIG_HOST" <<'PY'
import json, sys
base_path, override_path, output_path = sys.argv[1:4]

def load(path):
    with open(path, 'r') as handle:
        return json.load(handle)

def deep_merge(target, source):
    for key, value in source.items():
        if isinstance(value, dict) and isinstance(target.get(key), dict):
            deep_merge(target[key], value)
        else:
            target[key] = value

base_cfg = load(base_path)
override_cfg = load(override_path)
deep_merge(base_cfg, override_cfg)

with open(output_path, 'w') as handle:
    json.dump(base_cfg, handle, indent=2)
PY

CONFIG_CONTAINER=${MERGED_CONFIG_HOST/${LEAN_DIR_ABS}/\/workspace\/lean}

TIMESTAMP=$(date -u +"%Y-%m-%d_%H-%M-%S")
if [[ -n "${CONFIG_DIR}" ]]; then
  RESULTS_HOST="${LEAN_DIR_ABS%/}/${CONFIG_DIR}/backtests/${TIMESTAMP}"
  RESULTS_CONTAINER="/workspace/lean/${CONFIG_DIR}/backtests/${TIMESTAMP}"
else
  RESULTS_HOST="${LEAN_DIR_ABS%/}/backtests/${TIMESTAMP}"
  RESULTS_CONTAINER="/workspace/lean/backtests/${TIMESTAMP}"
fi

mkdir -p "${RESULTS_HOST}"

LAUNCHER_ARGS=(
  "--config" "${CONFIG_CONTAINER}"
  "--data-folder" "/lean-data"
  "--results-destination-folder" "${RESULTS_CONTAINER}"
  "--close-automatically" "true"
)

if [ ${#ADDITIONAL_ARGS[@]} -gt 0 ]; then
  LAUNCHER_ARGS+=("${ADDITIONAL_ARGS[@]}")
fi

TIMEOUT_BIN=$(command -v timeout || true)

DETACH_ARGS=()
if [[ "${LEAN_ATTACH:-0}" != "1" ]]; then
  DETACH_ARGS+=("--detach")
fi

set +e
set -x
if [ -n "${TIMEOUT_BIN}" ] && [ "${BACKTEST_TIMEOUT}" -gt 0 ]; then
  if [ ${#DETACH_ARGS[@]} -gt 0 ]; then
    ${TIMEOUT_BIN} --signal=INT "${BACKTEST_TIMEOUT}" ${COMPOSE_CMD} --profile "${PROFILE}" run --rm "${DETACH_ARGS[@]}" "${SERVICE}" "${LAUNCHER_ARGS[@]}"
  else
    ${TIMEOUT_BIN} --signal=INT "${BACKTEST_TIMEOUT}" ${COMPOSE_CMD} --profile "${PROFILE}" run --rm "${SERVICE}" "${LAUNCHER_ARGS[@]}"
  fi
  status=$?
  if [ ${status} -eq 124 ]; then
    echo "Backtest exceeded ${BACKTEST_TIMEOUT}s and was terminated." >&2
  fi
else
  if [ ${#DETACH_ARGS[@]} -gt 0 ]; then
    ${COMPOSE_CMD} --profile "${PROFILE}" run --rm "${DETACH_ARGS[@]}" "${SERVICE}" "${LAUNCHER_ARGS[@]}"
  else
    ${COMPOSE_CMD} --profile "${PROFILE}" run --rm "${SERVICE}" "${LAUNCHER_ARGS[@]}"
  fi
  status=$?
fi
set +x
set -e

exit ${status}
