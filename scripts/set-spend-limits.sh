#!/usr/bin/env bash
# Usage: source docs/setup/env.sh (with GW_FQDN set) && scripts/set-spend-limits.sh
# Sets org / group spend caps through the gateway admin API. Amounts are USD cents as strings.
# Needs the gateway FQDN to resolve and be reachable.
set -euo pipefail
: "${GW_FQDN:?}" "${GATEWAY_ADMIN_KEY:?}" "${GROUP_DEVS_ID:?}" "${GROUP_RESTRICTED_ID:?}"

BASE="https://${GW_FQDN}/v1/organizations/spend_limits"

put() { # scope-json amount period
  curl -sS -X POST "$BASE" \
    -H "x-api-key: ${GATEWAY_ADMIN_KEY}" -H "content-type: application/json" \
    -d "{\"scope\":$1,\"amount\":\"$2\",\"period\":\"$3\"}"
  echo
}

put '{"type":"organization"}' 5000 monthly                                          # $50 / month org default
put "{\"type\":\"rbac_group\",\"rbac_group_id\":\"${GROUP_DEVS_ID}\"}" 2000 daily   # $20 / day devs
put "{\"type\":\"rbac_group\",\"rbac_group_id\":\"${GROUP_RESTRICTED_ID}\"}" 0 daily # $0 blocks every request

echo "--- effective caps ---"
curl -sS "$BASE/effective" -H "x-api-key: ${GATEWAY_ADMIN_KEY}"; echo
