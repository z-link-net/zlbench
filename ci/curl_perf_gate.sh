#!/usr/bin/env bash
# =============================================================================
# curl_perf_gate.sh — Portable CI/CD shell script to call zlbench API
# =============================================================================
set -euo pipefail

ZLBENCH_HOST="${ZLBENCH_HOST:-http://192.168.2.149:8091}"
PROJECT_NAME="${1:-sample-project}"
TARGET_URL="${2:-http://192.168.2.148:8080/}"
CONCURRENCY="${3:-1000}"
DURATION_S="${4:-10}"
MAX_P99_MS="${5:-20}"

echo ">>> [CI/CD Gate] Triggering zlbench performance verification..."
echo "    Project:     ${PROJECT_NAME}"
echo "    Target URL:  ${TARGET_URL}"
echo "    Concurrency: ${CONCURRENCY} (Duration: ${DURATION_S}s)"
echo "    SLA P99:     <= ${MAX_P99_MS} ms"

HTTP_CODE=$(curl -s -o /tmp/perf_result.json -w "%{http_code}" \
  -X POST "${ZLBENCH_HOST}/api/v1/benchmark" \
  -H "Content-Type: application/json" \
  -d "{
    \"project\": \"${PROJECT_NAME}\",
    \"target_url\": \"${TARGET_URL}\",
    \"scenario\": \"adaptive\",
    \"concurrency\": ${CONCURRENCY},
    \"duration_s\": ${DURATION_S},
    \"sla\": {
      \"max_p99_ms\": ${MAX_P99_MS},
      \"min_qps\": 100.0,
      \"max_error_rate\": 0.1
    }
  }")

cat /tmp/perf_result.json
echo ""

if [ "${HTTP_CODE}" -eq 200 ]; then
    echo "✅ [CI/CD Gate PASS] All performance SLA criteria met."
    exit 0
else
    echo "🔴 [CI/CD Gate FAIL] Performance SLA criteria violated (HTTP ${HTTP_CODE})."
    exit 2
fi
