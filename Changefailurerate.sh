#!/bin/bash
# Gearset change failure rate -> NDJSON -> GCS.
# Non-interactive: every value comes from an environment variable or a flag, so
# run_all_metrics.sh (or cron) can call it. On its own:
#   ENVIRONMENT=prod ./Changefailurerate.sh --name CU --env-id <gearset-environment-id> --start 2026-11-01T00:00:00Z --end 2026-11-30T23:59:59Z
set -euo pipefail

command -v curl >/dev/null 2>&1 || { echo >&2 "curl is required but not installed."; exit 1; }
command -v jq >/dev/null 2>&1 || { echo >&2 "jq is required but not installed."; exit 1; }
command -v gcloud >/dev/null 2>&1 || { echo >&2 "gcloud CLI is required but not installed."; exit 1; }

METRICS_NAME="${METRICS_NAME:-ChangeFailureRate}"
PIPELINE_NAME="${PIPELINE_NAME:-}"   # label for the file name, e.g. CU, WU_L1, B2B
ENV_ID="${ENV_ID:-}"                     # Gearset environment ID (change failure rate, time to restore)
PIPELINE_ID="${PIPELINE_ID:-}"           # Gearset pipeline ID (lead time)
ENVIRONMENT="${ENVIRONMENT:-dev}"        # which GCS bucket: dev or prod

END_TIME="${END_TIME:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
START_TIME="${START_TIME:-$(date -u -d '7 days ago' +%Y-%m-%dT%H:%M:%SZ)}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) PIPELINE_NAME="$2"; shift 2 ;;
    --env-id) ENV_ID="$2"; shift 2 ;;
    --pipeline-id) PIPELINE_ID="$2"; shift 2 ;;
    --start) START_TIME="$2"; shift 2 ;;
    --end) END_TIME="$2"; shift 2 ;;
    --metrics-name) METRICS_NAME="$2"; shift 2 ;;
    --env) ENVIRONMENT="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

# Which Gearset ID this endpoint needs
REQUIRES="environment_id"
QUERY=(--data-urlencode "start_date=${START_TIME}" --data-urlencode "end_date=${END_TIME}")
case "$REQUIRES" in
  environment_id)
    [[ -n "$ENV_ID" ]] || { echo "Error: ENV_ID (--env-id) is required for ${METRICS_NAME}" >&2; exit 1; }
    QUERY+=(--data-urlencode "environment_id=${ENV_ID}") ;;
  pipeline_id)
    [[ -n "$PIPELINE_ID" ]] || { echo "Error: PIPELINE_ID (--pipeline-id) is required for ${METRICS_NAME}" >&2; exit 1; }
    QUERY+=(--data-urlencode "pipeline_id=${PIPELINE_ID}") ;;
esac
[[ -n "$PIPELINE_NAME" ]] || { echo "Error: PIPELINE_NAME (--name) is required" >&2; exit 1; }

# Same service-account variables as the Harness scripts
DEV_SA_KEY="${DEV_SA_KEY:-/home/peservices/gcp/keys/atge-dev-sa.json}"
PROD_SA_KEY="${PROD_SA_KEY:-/home/peservices/gcp/keys/atge-prod-sa.json}"

case "$ENVIRONMENT" in
  dev)  GCS_BUCKET="gs://gcp-atge-inbound-extracts-dev/gearset/change_failure_rate/";  SA_KEY="$DEV_SA_KEY" ;;
  prod) GCS_BUCKET="gs://gcp-atge-inbound-extracts-prod/gearset/change_failure_rate/"; SA_KEY="$PROD_SA_KEY" ;;
  *) echo "Error: ENVIRONMENT must be 'dev' or 'prod', got '$ENVIRONMENT'" >&2; exit 1 ;;
esac

API_URL="${GEARSET_API_BASE:-http://10.100.6.201:8000/api/gearset}/change-failure-rate"
# Gearset builds reports asynchronously and the API polls for up to an hour
CURL_MAX_TIME="${CURL_MAX_TIME:-3900}"

WORK_DIR="$(mktemp -d "/tmp/gearset_${METRICS_NAME}.XXXXXX")"
OUTPUT_FILE="${WORK_DIR}/api_response.json"
FINAL_FILE="${WORK_DIR}/${PIPELINE_NAME}_${METRICS_NAME}_$(date -u +%Y%m%d%H%M%S).ndjson"
PREVIOUS_ACCOUNT=""
cleanup() {
  if [[ -n "$PREVIOUS_ACCOUNT" ]]; then
    gcloud config set account "$PREVIOUS_ACCOUNT" >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

echo "Calling Gearset API: ${METRICS_NAME} for ${PIPELINE_NAME}${ENV_ID:+ (environment ${ENV_ID})}${PIPELINE_ID:+ (pipeline ${PIPELINE_ID})} (${START_TIME} -> ${END_TIME})..."
CURL_RC=0
HTTP_CODE="$(curl -s -G "$API_URL" "${QUERY[@]}" \
  --max-time "$CURL_MAX_TIME" \
  -H "accept: application/json" \
  -o "$OUTPUT_FILE" -w '%{http_code}')" || CURL_RC=$?
if (( CURL_RC != 0 )); then
  case "$CURL_RC" in
    6|7) HINT="cannot connect - is the API running and reachable at ${API_URL%/api/*}?" ;;
    28)  HINT="timed out after ${CURL_MAX_TIME}s - Gearset was still building the report" ;;
    *)   HINT="see 'man curl' exit codes" ;;
  esac
  echo "Error: API call failed for ${PIPELINE_NAME} (${METRICS_NAME}): curl exit ${CURL_RC}, ${HINT}" >&2
  echo "  URL: ${API_URL}" >&2
  exit 1
fi
if [[ "$HTTP_CODE" != 2* ]]; then
  echo "Error: API call failed for ${PIPELINE_NAME} (${METRICS_NAME}): HTTP ${HTTP_CODE} from ${API_URL}" >&2
  echo "  Response: $(head -c 1500 "$OUTPUT_FILE" 2>/dev/null)" >&2
  exit 1
fi

if ! jq empty "$OUTPUT_FILE" 2>/dev/null; then
  echo "Error: API response is not valid JSON." >&2
  head -c 2000 "$OUTPUT_FILE" >&2
  exit 1
fi

# One NDJSON line per Gearset record. The API passes Gearset's result through as-is,
# which comes back as a bare array of records, an object of record lists
# ({"Failure": [...], "Success": [...]}), or an array wrapping that object. Walk
# arrays and "container" objects (every value an object/array) down to the records,
# then add the run context to each record. Gearset's own fields win on a name clash.
JQ_RECORDS='
def is_container:
  (type == "array") or
  (type == "object" and length > 0 and all(.[]; type == "object" or type == "array"));
def records: if is_container then (.[] | records) else . end;
def nn: if . == "" then null else . end;

records
| select(. != null and . != {})
| (if type == "object" then . else {value: .} end) as $r
| {
    metric_name:            $metric,
    pipeline_name:          $name,
    gearset_environment_id: ($env_id | nn),
    gearset_pipeline_id:    ($pipeline_id | nn),
    time_range_start:       $range_start,
    time_range_end:         $range_end,
    extracted_at:           $now
  } + $r
'

if ! jq -c \
  --arg metric "$METRICS_NAME" --arg name "$PIPELINE_NAME" \
  --arg env_id "$ENV_ID" --arg pipeline_id "$PIPELINE_ID" \
  --arg range_start "$START_TIME" --arg range_end "$END_TIME" \
  --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  "$JQ_RECORDS" "$OUTPUT_FILE" > "$FINAL_FILE"; then
  echo "Error: failed to convert the response to NDJSON." >&2
  exit 1
fi

if [[ ! -s "$FINAL_FILE" ]]; then
  # A window with no deployments is a valid answer, not a failure
  echo "No ${METRICS_NAME} records for ${PIPELINE_NAME} in this window. Nothing to upload."
  exit 0
fi
echo "NDJSON saved to $(basename "$FINAL_FILE") ($(wc -l < "$FINAL_FILE") records)"
head -n 1 "$FINAL_FILE"

PREVIOUS_ACCOUNT="$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null || true)"
echo "Activating ${ENVIRONMENT} service account for GCS upload..."
if [[ ! -f "$SA_KEY" ]]; then
  echo "Error: service account key not found at $SA_KEY" >&2
  exit 1
fi
gcloud auth activate-service-account --key-file="$SA_KEY"

echo "Uploading $(basename "$FINAL_FILE") to ${GCS_BUCKET} (${ENVIRONMENT})..."
if ! gcloud storage cp "$FINAL_FILE" "$GCS_BUCKET"; then
  echo "Error: failed to upload to $GCS_BUCKET" >&2
  exit 1
fi
echo "Successfully uploaded to $GCS_BUCKET"
echo "Done."
