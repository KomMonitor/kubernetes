#!/usr/bin/env bash
#
# Provisionierung der technischen Bot-Benutzer im Realm "kommonitor".
#
#   bot_kommonitor      -> Secret kommonitor-processing-engine      (admin.*)
#   bot-kommonitor      -> Secret kommonitor-processing-scheduler   (admin.*)
#
# Konvergenz, keine Rotation: das Passwort kommt ausschliesslich aus dem Secret
# und wird bei jedem Lauf erneut gesetzt (PUT reset-password). Der Hook schreibt
# nie einen generierten Wert zurueck — das Secret ist die einzige Quelle der
# Wahrheit, Keycloak wird an es angeglichen und nicht umgekehrt.
#
# noetige Umgebungsvariablen (die sechs Zugangsdaten injiziert der kubelet per
# secretKeyRef, siehe templates/keycloak/provision-bot-users-job.yaml):
#   KC_BASE_URL / KC_MGMT_URL / KC_REALM / KC_ROLE   Defaults, muessen nicht gesetzt sein
#   KC_ADMIN_USERNAME / KC_ADMIN_PASSWORD             Secret keycloak-bootstrap-admin
#   ENGINE_ADMIN_USERNAME / ENGINE_ADMIN_PASSWORD     Secret kommonitor-processing-engine
#   SCHEDULER_ADMIN_USERNAME / SCHEDULER_ADMIN_PASSWORD  Secret kommonitor-processing-scheduler
#   CS_*                                              Client-Secrets der Service-Secrets
#
# Zusaetzlich gleicht der Hook die Secrets der vertraulichen Clients im Realm an
# die Service-Secrets an (gleiche Konvergenzregel wie bei den Bot-Passwoertern).
#
# Der Hook laeuft als PostSync: dann ist der Realm "kommonitor" durch
# kc.sh start --import-realm vorhanden und die Service-Secrets hat der
# PreSync-Hook bereits angelegt. Jeder Fehler bricht laut ab (Exit != 0), damit
# ArgoCD den Sync als fehlgeschlagen zeigt, statt still keinen Bot anzulegen.
#
# Kein ServiceAccount und kein RBAC: der Admin-Zugang laeuft ueber die Admin-API
# mit einem Token des Master-Realm-Clients admin-cli, nicht ueber die
# Kubernetes-API.

set -euo pipefail

# Evtl. aus der Container-Umgebung geerbte Proxy-Variablen zuruecksetzen:
# Keycloak liegt im selben Namespace; bliebe ein externer Proxy gesetzt,
# wuerde jede Anfrage darueber laufen und fehlschlagen.
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY
export no_proxy='*' NO_PROXY='*'

: "${KC_BASE_URL:=http://keycloak:8080}"
: "${KC_MGMT_URL:=http://keycloak:9000}"
: "${KC_REALM:=kommonitor}"
: "${KC_ROLE:=kommonitor-creator}"
: "${KC_ADMIN_USERNAME:?KC_ADMIN_USERNAME fehlt (Secret keycloak-bootstrap-admin, Schluessel username)}"
: "${KC_ADMIN_PASSWORD:?KC_ADMIN_PASSWORD fehlt (Secret keycloak-bootstrap-admin, Schluessel password)}"
: "${ENGINE_ADMIN_USERNAME:?ENGINE_ADMIN_USERNAME fehlt (Secret kommonitor-processing-engine, Schluessel admin.username)}"
: "${ENGINE_ADMIN_PASSWORD:?ENGINE_ADMIN_PASSWORD fehlt (Secret kommonitor-processing-engine, Schluessel admin.password)}"
: "${SCHEDULER_ADMIN_USERNAME:?SCHEDULER_ADMIN_USERNAME fehlt (Secret kommonitor-processing-scheduler, Schluessel admin.username)}"
: "${SCHEDULER_ADMIN_PASSWORD:?SCHEDULER_ADMIN_PASSWORD fehlt (Secret kommonitor-processing-scheduler, Schluessel admin.password)}"
: "${CS_ADMIN_CLI:?CS_ADMIN_CLI fehlt (Secret kommonitor-data-management, Schluessel keycloak.cli.secret)}"
: "${CS_DATA_MANAGEMENT:?CS_DATA_MANAGEMENT fehlt (Secret kommonitor-data-management, Schluessel keycloak.secret)}"
: "${CS_CLIENT_CONFIG:?CS_CLIENT_CONFIG fehlt (Secret kommonitor-client-config, Schluessel keycloak.secret)}"
: "${CS_IMPORTER:?CS_IMPORTER fehlt (Secret kommonitor-importer, Schluessel keycloak.secret)}"
: "${CS_PROCESSING_ENGINE:?CS_PROCESSING_ENGINE fehlt (Secret kommonitor-processing-engine, Schluessel keycloak.secret)}"
: "${CS_PROCESSING_SCHEDULER:?CS_PROCESSING_SCHEDULER fehlt (Secret kommonitor-processing-scheduler, Schluessel keycloak.secret)}"

# Wiederholungen fuer Admin-API-Anfragen: Keycloak kann kurz nach health/ready
# noch Verbindungen abweisen (Neustart, Rollout). curl wiederholt bei
# Verbindungsfehlern, Timeouts und 5xx, nicht bei 4xx.
CURL_RETRY=(--retry 5 --retry-connrefused --retry-delay 2)

# Admin-Token und das Ergebnis der letzten Admin-API-Anfrage
TOKEN=""
RESP_CODE=""
RESP_BODY=""

# Wartet auf die Bereitschaft ueber den Management-Port (plain HTTP, 9000).
# Maximal 120 x 5 s = 10 min; der Job hat darueber hinaus activeDeadlineSeconds.
wait_for_keycloak() {
  local i code
  for i in $(seq 1 120); do
    code="$(curl -s -o /dev/null -w '%{http_code}' "$KC_MGMT_URL/health/ready" || true)"
    if [ "$code" = "200" ]; then
      echo "Keycloak bereit (health/ready 200) nach $i Versuch(en)"
      return 0
    fi
    sleep 5
  done
  echo "TIMEOUT: Keycloak nicht bereit"
  return 1
}

# Token fuer die Admin-API. Der admin-cli des MASTER-Realms ist der oeffentliche
# eingebaute Client und braucht kein client_secret. Der admin-cli des Realms
# "kommonitor" ist dagegen vertraulich (client_secret ${KC_CLIENT_SECRET_ADMIN_CLI}
# im Realm) und kommt hier nicht in Frage.
#
# Gibt bei Erfolg nur den Token auf stdout aus. Bei einem Fehler protokolliert
# es HTTP-Code und error/error_description von Keycloak auf stderr (nie den
# Antwortkoerper selbst, der bei Erfolg den Token enthaelt) und endet mit 1.
admin_token() {
  local out code body token
  out="$(curl -sS "${CURL_RETRY[@]}" -X POST -w $'\n%{http_code}' \
    "$KC_BASE_URL/realms/master/protocol/openid-connect/token" \
    -d grant_type=password -d client_id=admin-cli \
    --data-urlencode username="$KC_ADMIN_USERNAME" \
    --data-urlencode password="$KC_ADMIN_PASSWORD")" || {
    echo "Token-Anfrage: Keycloak unter $KC_BASE_URL nicht erreichbar (curl exit $?)" >&2
    return 1
  }
  code="${out##*$'\n'}"
  body="${out%$'\n'*}"
  token="$(printf '%s' "$body" | jq -r '.access_token // empty' 2>/dev/null || true)"
  if [ "$code" != "200" ] || [ -z "$token" ]; then
    echo "Token-Anfrage: HTTP $code, $(printf '%s' "$body" | jq -c '{error, error_description}' 2>/dev/null || echo 'Antwort kein JSON')" >&2
    return 1
  fi
  printf '%s' "$token"
}

# Fuehrt eine Admin-API-Anfrage aus: $1 = HTTP-Methode, $2 = Pfad (ohne Host),
# Rest = weitere curl-Argumente. Setzt RESP_CODE und RESP_BODY und protokolliert
# den Statuscode. Ohne Temporaerdateien, weil das rootfs des Containers
# read-only ist.
#
# Ist Keycloak nach allen Wiederholungen nicht erreichbar, beendet die Funktion
# das ganze Skript. Ein return wuerde nicht reichen: die Aufrufer laufen hinter
# "|| { ... }", dort ist set -e aus, und HTTP 000 wuerde sonst als fachlicher
# Fehler gedeutet (etwa "Rolle existiert nicht").
call_api() {
  local method="$1" path="$2"
  shift 2
  local out rc=0
  out="$(curl -sS "${CURL_RETRY[@]}" -X "$method" -w $'\n%{http_code}' \
    -H "Authorization: Bearer $TOKEN" \
    "$KC_BASE_URL$path" "$@")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "FEHLER: Keycloak unter $KC_BASE_URL nicht erreichbar ($method $path, curl exit $rc)" >&2
    exit 1
  fi
  RESP_CODE="${out##*$'\n'}"
  RESP_BODY="${out%$'\n'*}"
  echo "HTTP $RESP_CODE ($method $path)"
}

# Setzt einen Benutzer in den Sollzustand: vorhanden, Passwort = Secretwert,
# keine requiredActions, Realm-Rolle $KC_ROLE. Bricht mit 1 ab und nennt den
# Benutzernamen, damit die Fehlermeldung im Job-Log zuordenbar bleibt.
provision_user() {
  local user="$1" password="$2"
  local id user_json role_id role_json

  # 1) Existiert der Benutzer schon? exact=true schliesst Teiltreffer aus.
  call_api GET "/admin/realms/$KC_REALM/users" \
    -G --data-urlencode "username=$user" -d exact=true
  if [ "$RESP_CODE" != "200" ]; then
    echo "FEHLER: Benutzer $user konnte nicht gesucht werden (HTTP $RESP_CODE): $RESP_BODY" >&2
    return 1
  fi
  if [ "$(printf '%s' "$RESP_BODY" | jq 'length')" -eq 0 ]; then
    call_api POST "/admin/realms/$KC_REALM/users" \
      -H 'Content-Type: application/json' \
      -d "$(jq -cn --arg u "$user" '{username: $u, enabled: true}')"
    if [ "$RESP_CODE" != "201" ]; then
      echo "FEHLER: Benutzer $user nicht angelegt (HTTP $RESP_CODE): $RESP_BODY" >&2
      return 1
    fi
    echo "Benutzer $user angelegt"
    # Die Antwort des POST enthaelt keine User-ID, also erneut lesen.
    call_api GET "/admin/realms/$KC_REALM/users" \
      -G --data-urlencode "username=$user" -d exact=true
  else
    echo "Benutzer $user existiert bereits"
  fi
  id="$(printf '%s' "$RESP_BODY" | jq -r '.[0].id // empty')"
  if [ -z "$id" ]; then
    echo "FEHLER: keine User-ID fuer $user ermittelt (HTTP $RESP_CODE): $RESP_BODY" >&2
    return 1
  fi

  # 2) Passwort aus dem Secret setzen — bei jedem Lauf, das ist die Konvergenz.
  call_api PUT "/admin/realms/$KC_REALM/users/$id/reset-password" \
    -H 'Content-Type: application/json' \
    -d "$(jq -cn --arg p "$password" '{type: "password", value: $p}')"
  if [ "$RESP_CODE" != "204" ]; then
    echo "FEHLER: Passwort fuer $user nicht gesetzt (HTTP $RESP_CODE): $RESP_BODY" >&2
    return 1
  fi

  # 3) requiredActions leeren. Ein leeres Feld im POST-Body beim Anlegen wird von
  #    Keycloak ignoriert: der Realm-Default TERMS_AND_CONDITIONS bleibt stehen
  #    und der Password-Grant scheitert spaeter mit "Account is not fully set up".
  #    Noetig ist das PUT mit der vollstaendigen Benutzerrepraesentation.
  call_api GET "/admin/realms/$KC_REALM/users/$id"
  if [ "$RESP_CODE" != "200" ]; then
    echo "FEHLER: Benutzer $user konnte nicht gelesen werden (HTTP $RESP_CODE): $RESP_BODY" >&2
    return 1
  fi
  user_json="$(printf '%s' "$RESP_BODY" | jq -c '.requiredActions = []')"
  call_api PUT "/admin/realms/$KC_REALM/users/$id" \
    -H 'Content-Type: application/json' \
    -d "$user_json"
  if [ "$RESP_CODE" != "204" ]; then
    echo "FEHLER: requiredActions von $user nicht geleert (HTTP $RESP_CODE): $RESP_BODY" >&2
    return 1
  fi
  call_api GET "/admin/realms/$KC_REALM/users/$id"
  echo "requiredActions von $user nach der Korrektur: $(printf '%s' "$RESP_BODY" | jq -c '.requiredActions')"

  # 4) Realm-Rolle zuweisen. Die Zuweisung ist idempotent (Erneut-POST derselben
  #    Rolle antwortet mit 204); ein 400/409 "bereits zugewiesen" gilt ebenfalls
  #    als Erfolg und wird unveraendert protokolliert.
  call_api GET "/admin/realms/$KC_REALM/roles/$KC_ROLE"
  if [ "$RESP_CODE" = "404" ]; then
    echo "FEHLER: Rolle $KC_ROLE existiert nicht im Realm $KC_REALM" >&2
    return 1
  fi
  role_id="$(printf '%s' "$RESP_BODY" | jq -r '.id // empty')"
  if [ "$RESP_CODE" != "200" ] || [ -z "$role_id" ]; then
    echo "FEHLER: Rolle $KC_ROLE konnte nicht gelesen werden (HTTP $RESP_CODE): $RESP_BODY" >&2
    return 1
  fi
  role_json="$(printf '%s' "$RESP_BODY" | jq -c '{id: .id, name: .name, composite: (.composite // false)}')"
  call_api POST "/admin/realms/$KC_REALM/users/$id/role-mappings/realm" \
    -H 'Content-Type: application/json' \
    -d "[$role_json]"
  case "$RESP_CODE" in
    204) echo "Rolle $KC_ROLE zugewiesen" ;;
    400 | 409)
      echo "Rolle $KC_ROLE bereits zugewiesen — HTTP $RESP_CODE wie beantwortet: $(printf '%s' "$RESP_BODY" | tr -d '\n')"
      ;;
    *)
      echo "FEHLER: Rolle $KC_ROLE nicht zugewiesen (HTTP $RESP_CODE): $RESP_BODY" >&2
      return 1
      ;;
  esac

  # Kein eigener Token-Selbsttest: dafuer waere das Client-Secret des Fach-Clients
  # noetig, das hier bewusst nicht vorliegt. Den Nachweis fuehrt der QA-Harness.
  echo "Benutzer $user provisioniert"
}

# Setzt das Secret eines vertraulichen Clients auf den Wert aus dem K8s-Secret.
# Der Realm-Import loest ${KC_CLIENT_SECRET_*} nur beim ersten Start auf; wird
# ein Service-Secret spaeter neu erzeugt, liefen Keycloak und Dienste sonst
# auseinander. Werte werden nie protokolliert, nur ob geschrieben wurde.
converge_client_secret() {
  local client="$1" secret="$2" id current client_json
  call_api GET "/admin/realms/$KC_REALM/clients" \
    -G --data-urlencode "clientId=$client"
  id="$(printf '%s' "$RESP_BODY" | jq -r '.[0].id // empty')"
  if [ "$RESP_CODE" != "200" ] || [ -z "$id" ]; then
    echo "FEHLER: Client $client nicht gefunden (HTTP $RESP_CODE)" >&2
    return 1
  fi
  call_api GET "/admin/realms/$KC_REALM/clients/$id/client-secret"
  current="$(printf '%s' "$RESP_BODY" | jq -r '.value // empty')"
  if [ "$current" = "$secret" ]; then
    echo "Client-Secret von $client unveraendert"
    return 0
  fi
  call_api GET "/admin/realms/$KC_REALM/clients/$id"
  if [ "$RESP_CODE" != "200" ]; then
    echo "FEHLER: Client $client konnte nicht gelesen werden (HTTP $RESP_CODE)" >&2
    return 1
  fi
  client_json="$(printf '%s' "$RESP_BODY" | jq -c --arg s "$secret" '.secret = $s')"
  call_api PUT "/admin/realms/$KC_REALM/clients/$id" \
    -H 'Content-Type: application/json' -d "$client_json"
  if [ "$RESP_CODE" != "204" ]; then
    echo "FEHLER: Client-Secret von $client nicht gesetzt (HTTP $RESP_CODE)" >&2
    return 1
  fi
  echo "Client-Secret von $client auf Wert aus K8s-Secret gesetzt"
}

wait_for_keycloak || exit 1

TOKEN="$(admin_token || true)"
if [ -z "$TOKEN" ]; then
  echo "FEHLER: kein Master-Admin-Token fuer Benutzer '$KC_ADMIN_USERNAME' (Realm master, Client admin-cli). Secret keycloak-bootstrap-admin pruefen." >&2
  exit 1
fi
echo "Master-Admin-Token erhalten (Realm master, Client admin-cli)"

provision_user "$ENGINE_ADMIN_USERNAME" "$ENGINE_ADMIN_PASSWORD" || {
  echo "FEHLER: Provisionierung von Benutzer $ENGINE_ADMIN_USERNAME fehlgeschlagen" >&2
  exit 1
}
provision_user "$SCHEDULER_ADMIN_USERNAME" "$SCHEDULER_ADMIN_PASSWORD" || {
  echo "FEHLER: Provisionierung von Benutzer $SCHEDULER_ADMIN_USERNAME fehlgeschlagen" >&2
  exit 1
}

while IFS='=' read -r client var; do
  converge_client_secret "$client" "${!var}" || exit 1
done <<'EOF'
admin-cli=CS_ADMIN_CLI
kommonitor-data-management=CS_DATA_MANAGEMENT
kommonitor-client-config=CS_CLIENT_CONFIG
kommonitor-importer=CS_IMPORTER
kommonitor-processing-engine=CS_PROCESSING_ENGINE
kommonitor-processing-scheduler=CS_PROCESSING_SCHEDULER
EOF
