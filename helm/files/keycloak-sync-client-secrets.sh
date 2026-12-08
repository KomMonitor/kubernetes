#!/usr/bin/env bash
#
# Converge the secrets of the confidential clients in the KomMonitor realm to
# the values stored in the Kubernetes service secrets.
#
# The realm import resolves the ${KC_CLIENT_SECRET_*} placeholders only on the
# very first start. If a service secret is recreated later, Keycloak and the
# services would drift apart; this script brings Keycloak back in line.
# Convergence, not rotation: the Kubernetes secret is the single source of
# truth, the script never generates or writes back a value, and a run with
# unchanged secrets is a no-op. Secret values are never logged.
#
# Required environment (injected via secretKeyRef, see
# templates/keycloak/sync-client-secrets-job.yaml):
#   KC_BASE_URL / KC_MGMT_URL / KC_REALM    optional, defaults below
#   KC_ADMIN_USERNAME / KC_ADMIN_PASSWORD   secret keycloak-bootstrap-admin
#   CS_*                                    client secrets of the service secrets
#
# Runs after Keycloak is up (Argo CD PostSync): the realm exists only once the
# Keycloak pod has run "kc.sh start --import-realm". Any error exits non-zero
# so the sync is reported as failed instead of silently doing nothing.

set -euo pipefail

# Keycloak lives in the same namespace; an inherited proxy would break every
# request, so clear any proxy settings from the container environment.
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY
export no_proxy='*' NO_PROXY='*'

: "${KC_BASE_URL:=http://keycloak:8080}"
: "${KC_MGMT_URL:=http://keycloak:9000}"
: "${KC_REALM:=kommonitor}"
: "${KC_ADMIN_USERNAME:?KC_ADMIN_USERNAME missing (secret keycloak-bootstrap-admin, key username)}"
: "${KC_ADMIN_PASSWORD:?KC_ADMIN_PASSWORD missing (secret keycloak-bootstrap-admin, key password)}"
: "${CS_ADMIN_CLI:?CS_ADMIN_CLI missing (secret kommonitor-data-management, key keycloak.cli.secret)}"
: "${CS_DATA_MANAGEMENT:?CS_DATA_MANAGEMENT missing (secret kommonitor-data-management, key keycloak.secret)}"
: "${CS_CLIENT_CONFIG:?CS_CLIENT_CONFIG missing (secret kommonitor-client-config, key keycloak.secret)}"
: "${CS_IMPORTER:?CS_IMPORTER missing (secret kommonitor-importer, key keycloak.secret)}"

# Retries for Admin API calls: Keycloak may still refuse connections shortly
# after health/ready (restart, rollout). curl retries on connection errors,
# timeouts and 5xx, not on 4xx.
CURL_RETRY=(--retry 5 --retry-connrefused --retry-delay 2)

TOKEN=""
RESP_CODE=""
RESP_BODY=""

# Wait for readiness on the management port (plain HTTP, 9000).
# At most 120 x 5 s = 10 min; the Job also has an activeDeadlineSeconds.
wait_for_keycloak() {
  local i code
  for i in $(seq 1 120); do
    code="$(curl -s -o /dev/null -w '%{http_code}' "$KC_MGMT_URL/health/ready" || true)"
    if [ "$code" = "200" ]; then
      echo "Keycloak ready (health/ready 200) after $i attempt(s)"
      return 0
    fi
    sleep 5
  done
  echo "TIMEOUT: Keycloak not ready"
  return 1
}

# Admin API token. The admin-cli client of the MASTER realm is the public
# built-in client and needs no client_secret (the admin-cli of the KomMonitor
# realm is confidential and is not used here).
#
# On success prints only the token to stdout. On failure logs the HTTP code
# and Keycloak's error/error_description to stderr (never the response body,
# which would contain the token on success) and returns 1.
admin_token() {
  local out code body token
  out="$(curl -sS "${CURL_RETRY[@]}" -X POST -w $'\n%{http_code}' \
    "$KC_BASE_URL/realms/master/protocol/openid-connect/token" \
    -d grant_type=password -d client_id=admin-cli \
    --data-urlencode username="$KC_ADMIN_USERNAME" \
    --data-urlencode password="$KC_ADMIN_PASSWORD")" || {
    echo "Token request: Keycloak at $KC_BASE_URL unreachable (curl exit $?)" >&2
    return 1
  }
  code="${out##*$'\n'}"
  body="${out%$'\n'*}"
  token="$(printf '%s' "$body" | jq -r '.access_token // empty' 2>/dev/null || true)"
  if [ "$code" != "200" ] || [ -z "$token" ]; then
    echo "Token request: HTTP $code, $(printf '%s' "$body" | jq -c '{error, error_description}' 2>/dev/null || echo 'response is not JSON')" >&2
    return 1
  fi
  printf '%s' "$token"
}

# Perform an Admin API request: $1 = HTTP method, $2 = path (without host),
# remaining args are passed to curl. Sets RESP_CODE and RESP_BODY and logs the
# status code. Uses no temporary files because the root filesystem may be
# read-only.
#
# If Keycloak stays unreachable after all retries, the whole script exits:
# callers run behind "|| { ... }" where set -e is off, and HTTP 000 would
# otherwise be misread as an application error.
call_api() {
  local method="$1" path="$2"
  shift 2
  local out rc=0
  out="$(curl -sS "${CURL_RETRY[@]}" -X "$method" -w $'\n%{http_code}' \
    -H "Authorization: Bearer $TOKEN" \
    "$KC_BASE_URL$path" "$@")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "ERROR: Keycloak at $KC_BASE_URL unreachable ($method $path, curl exit $rc)" >&2
    exit 1
  fi
  RESP_CODE="${out##*$'\n'}"
  RESP_BODY="${out%$'\n'*}"
  echo "HTTP $RESP_CODE ($method $path)"
}

# Set the secret of a confidential client to the value from the K8s secret.
converge_client_secret() {
  local client="$1" secret="$2" id current client_json
  call_api GET "/admin/realms/$KC_REALM/clients" \
    -G --data-urlencode "clientId=$client"
  id="$(printf '%s' "$RESP_BODY" | jq -r '.[0].id // empty')"
  if [ "$RESP_CODE" != "200" ] || [ -z "$id" ]; then
    echo "ERROR: client $client not found (HTTP $RESP_CODE)" >&2
    return 1
  fi
  call_api GET "/admin/realms/$KC_REALM/clients/$id/client-secret"
  current="$(printf '%s' "$RESP_BODY" | jq -r '.value // empty')"
  if [ "$current" = "$secret" ]; then
    echo "Client secret of $client unchanged"
    return 0
  fi
  call_api GET "/admin/realms/$KC_REALM/clients/$id"
  if [ "$RESP_CODE" != "200" ]; then
    echo "ERROR: client $client could not be read (HTTP $RESP_CODE)" >&2
    return 1
  fi
  client_json="$(printf '%s' "$RESP_BODY" | jq -c --arg s "$secret" '.secret = $s')"
  call_api PUT "/admin/realms/$KC_REALM/clients/$id" \
    -H 'Content-Type: application/json' -d "$client_json"
  if [ "$RESP_CODE" != "204" ]; then
    echo "ERROR: client secret of $client not set (HTTP $RESP_CODE)" >&2
    return 1
  fi
  echo "Client secret of $client set to the value from the K8s secret"
}

wait_for_keycloak || exit 1

TOKEN="$(admin_token || true)"
if [ -z "$TOKEN" ]; then
  echo "ERROR: no master admin token for user '$KC_ADMIN_USERNAME' (realm master, client admin-cli). Check secret keycloak-bootstrap-admin." >&2
  exit 1
fi
echo "Master admin token obtained (realm master, client admin-cli)"

while IFS='=' read -r client var; do
  converge_client_secret "$client" "${!var}" || exit 1
done <<'EOF'
admin-cli=CS_ADMIN_CLI
kommonitor-data-management=CS_DATA_MANAGEMENT
kommonitor-client-config=CS_CLIENT_CONFIG
kommonitor-importer=CS_IMPORTER
kommonitor-processes-api=CS_PROCESSES_API
prefect-ui=CS_PREFECT_UI
EOF
