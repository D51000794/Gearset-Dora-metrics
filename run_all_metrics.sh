#!/bin/bash
# Runs every Gearset DORA metric and uploads each to GCS.
#
#   ./run_all_metrics.sh                     # dev bucket + gearset_dev.txt, last 7 days
#   ENVIRONMENT=prod ./run_all_metrics.sh    # prod bucket + gearset_prod.txt
#   START_TIME=2026-11-01T00:00:00Z END_TIME=2026-11-30T23:59:59Z ./run_all_metrics.sh
#   START_AT=4 ./run_all_metrics.sh          # resume at the 4th line of the list
#
# Deployment frequency covers the whole Gearset account, so it runs once.
# Each line of the list (gearset_<env>.txt) then runs:
#   lead time                               if it has a pipeline_id
#   change failure rate + time to restore   if it has an environment_id
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-${SCRIPT_DIR}/.env}"
if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$ENV_FILE"
  set +a
fi

ENVIRONMENT="${ENVIRONMENT:-dev}"
if [[ "$ENVIRONMENT" != "dev" && "$ENVIRONMENT" != "prod" ]]; then
  echo "Error: ENVIRONMENT must be 'dev' or 'prod', got '$ENVIRONMENT'" >&2
  exit 1
fi
# Each environment has its own pipeline list: gearset_dev.txt / gearset_prod.txt
LIST_FILE="${LIST_FILE:-${SCRIPT_DIR}/gearset_${ENVIRONMENT}.txt}"

# One time window for the whole run, so every metric covers the same period
END_TIME="${END_TIME:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
START_TIME="${START_TIME:-$(date -u -d '7 days ago' +%Y-%m-%dT%H:%M:%SZ)}"
export START_TIME END_TIME ENVIRONMENT

# Pacing: after every BATCH_SIZE lines, wait BATCH_PAUSE_SECONDS. BATCH_SIZE=0 turns it off.
BATCH_SIZE="${BATCH_SIZE:-5}"
BATCH_PAUSE_SECONDS="${BATCH_PAUSE_SECONDS:-60}"
# Resume: START_AT=4 skips the first 3 lines (deployment frequency is skipped too).
START_AT="${START_AT:-1}"
# Set to false to skip the account-wide deployment frequency
RUN_DEPLOYMENT_FREQUENCY="${RUN_DEPLOYMENT_FREQUENCY:-true}"

if [[ ! "$BATCH_SIZE" =~ ^[0-9]+$ || ! "$BATCH_PAUSE_SECONDS" =~ ^[0-9]+$ || ! "$START_AT" =~ ^[1-9][0-9]*$ ]]; then
  echo "Error: BATCH_SIZE, BATCH_PAUSE_SECONDS and START_AT must be whole numbers (START_AT >= 1)" >&2
  exit 1
fi
if [[ ! -f "$LIST_FILE" ]]; then
  echo "Error: list file not found at $LIST_FILE" >&2
  exit 1
fi
for s in DeplymentFrequency.sh Leadtimeforchange.sh Changefailurerate.sh Timetorestore.sh; do
  if [[ ! -x "${SCRIPT_DIR}/$s" ]]; then
    echo "Error: ${SCRIPT_DIR}/$s not found or not executable (run: chmod +x *.sh)" >&2
    exit 1
  fi
done

echo "Gearset DORA metrics: ${START_TIME} -> ${END_TIME}, bucket: ${ENVIRONMENT}, list: ${LIST_FILE##*/}"
FAILED=()

run() { # label script [args...]
  local label="$1" script="$2"; shift 2
  if ! "${SCRIPT_DIR}/${script}" "$@" < /dev/null; then
    echo "!!! Failed: ${label} (${script})" >&2
    FAILED+=("${label} (${script})")
  fi
}

if [[ "$RUN_DEPLOYMENT_FREQUENCY" == "true" && "$START_AT" -eq 1 ]]; then
  echo ">>> Deployment frequency (whole Gearset account)"
  run "Gearset" DeplymentFrequency.sh --name Gearset
  echo "---"
fi

TOTAL="$(grep -cvE '^[[:space:]]*(#|$)' "$LIST_FILE" || true)"
DONE=0
RAN=0
if (( START_AT > 1 )); then
  echo "Resuming at line ${START_AT}/${TOTAL} (skipping the first $(( START_AT - 1 )))."
fi

# Each line: <name>,<pipeline_id>,<environment_id>   (either ID may be empty)
while IFS=, read -r NAME PIPELINE_ID ENV_ID || [[ -n "${NAME:-}" ]]; do
  NAME="$(echo "$NAME" | tr -d '\r' | xargs)"
  PIPELINE_ID="$(echo "${PIPELINE_ID:-}" | tr -d '\r' | xargs)"
  ENV_ID="$(echo "${ENV_ID:-}" | tr -d '\r' | xargs)"
  [[ -z "$NAME" || "$NAME" == \#* ]] && continue

  DONE=$((DONE + 1))
  if (( DONE < START_AT )); then
    continue
  fi
  if (( BATCH_SIZE > 0 && RAN > 0 && RAN % BATCH_SIZE == 0 )); then
    echo "=== Batch done ($(( DONE - 1 ))/${TOTAL}). Pausing ${BATCH_PAUSE_SECONDS}s (deliberate, not a hang)..."
    sleep "$BATCH_PAUSE_SECONDS"
  fi
  RAN=$((RAN + 1))

  echo ">>> [${DONE}/${TOTAL}] ${NAME}"
  if [[ -z "$PIPELINE_ID" && -z "$ENV_ID" ]]; then
    echo "!!! ${NAME}: no pipeline_id or environment_id on this line, skipped" >&2
    FAILED+=("${NAME} (no IDs in ${LIST_FILE##*/})")
    continue
  fi
  if [[ -n "$PIPELINE_ID" ]]; then
    run "$NAME" Leadtimeforchange.sh --name "$NAME" --pipeline-id "$PIPELINE_ID"
  fi
  if [[ -n "$ENV_ID" ]]; then
    run "$NAME" Changefailurerate.sh --name "$NAME" --env-id "$ENV_ID"
    run "$NAME" Timetorestore.sh --name "$NAME" --env-id "$ENV_ID"
  fi
  echo "---"
done < "$LIST_FILE"

if [[ ${#FAILED[@]} -gt 0 ]]; then
  echo "Completed with failures:" >&2
  printf '  %s\n' "${FAILED[@]}" >&2
  exit 1
fi
echo "All Gearset metrics processed successfully."
