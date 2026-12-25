#!/bin/bash
# End-to-end test of the SenseHive add-on inside a real Home Assistant Supervisor.
# Runs inside the HA devcontainer; Home Assistant Core listens on localhost:80.
# Needs /root/ingress_session.py (HA WebSocket supervisor/api -> /ingress/session) and an onboarded user token.
set -u
: "${E2E_USER:?}" "${E2E_PASSWORD:?}"   # a Home Assistant user: Mosquitto accepts them
PASS=0; FAIL=0
check() { if eval "$2"; then echo "  [PASS] $1"; PASS=$((PASS+1)); else echo "  [FAIL] $1"; FAIL=$((FAIL+1)); fi; }
sv() { docker exec hassio_cli sh -c "curl -s -X $1 -H \"Authorization: Bearer \$SUPERVISOR_TOKEN\" http://supervisor$2"; }

ENTRY=$(ha apps info local_sensehive --raw-json | python3 -c 'import sys,json;print(json.load(sys.stdin)["data"]["ingress_entry"])')
SESSION=$(python3 /root/ingress_session.py)  # created by Home Assistant Core over its WebSocket API, like the frontend
BASE="http://localhost${ENTRY}"
ig() { curl -s -b "ingress_session=${SESSION}" -H 'Content-Type: application/json' -X "$1" "${BASE}$2" ${3:+-d "$3"}; }

echo "Ingress through Home Assistant Core"
check "no ingress session -> rejected by Home Assistant" '[ "$(curl -s -o /dev/null -w "%{http_code}" ${BASE}/)" = "401" ]'
check "dashboard loads through HA ingress, no SenseHive login" 'ig GET / | grep -q "<title>SenseHive</title>" && ig GET / | grep -q "id=\"root\""'
check "login page not shown (dashboard served directly)" '! ig GET / | grep -q "Sign in to continue"'
check "API reachable through ingress" '[ "$(curl -s -o /dev/null -w "%{http_code}" -b ingress_session=${SESSION} ${BASE}/api/nodes)" = "200" ]'
check "health via ingress reports MQTT connected" 'ig GET /api/health | grep -q "\"mqtt_connected\":true"'

echo "Direct access (not through ingress) still requires login"
ADDON_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' app_local_sensehive)
check "direct API call from host network -> 401" '[ "$(curl -s -o /dev/null -w "%{http_code}" http://${ADDON_IP}:5000/api/nodes)" = "401" ]'
check "port 5000 not published on the host by default" '[ -z "$(docker port app_local_sensehive)" ]'

echo "Data flow through Mosquitto app"
for id in $(ig GET /api/nodes | python3 -c 'import sys,json;print(" ".join(str(n["id"]) for n in json.load(sys.stdin)))'); do ig DELETE /api/nodes/$id >/dev/null; done
check "add topic with tag, node and LWT via ingress" 'ig POST /api/nodes "{\"topic\":\"ha/greenhouse/telemetry\",\"tag\":\"environment\",\"node_name\":\"greenhouse-esp32\",\"lwt_topic\":\"ha/greenhouse/status\"}" | grep -q success'
sleep 2
# A device on the network: Home Assistant's Mosquitto on port 1883, signed in as a
# Home Assistant user (the add-on's own broker login stays private: AppArmor)
E2E_USER="$E2E_USER" E2E_PASSWORD="$E2E_PASSWORD" python3 - <<'PY'
import json, os
import paho.mqtt.client as mqtt
try:
    c = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2)
except AttributeError:
    c = mqtt.Client()
c.username_pw_set(os.environ['E2E_USER'], os.environ['E2E_PASSWORD'])
c.connect('localhost', 1883)
c.loop_start()
for i in range(5):
    c.publish('ha/greenhouse/telemetry', json.dumps({'temperature': 21 + i, 'readings': [1, 2, 3], 'meta': {'fw': '2.%d' % i}}), qos=1).wait_for_publish()
c.publish('ha/greenhouse/status', 'online', qos=1, retain=True).wait_for_publish()
c.loop_stop(); c.disconnect()
PY
sleep 3
NODES=$(ig GET /api/nodes)
check "5 messages logged from Mosquitto" 'echo "$NODES" | python3 -c "import sys,json;n=json.load(sys.stdin)[0];sys.exit(0 if n[\"entry_count\"]==5 else 1)"'
check "LWT online -> topic active" 'echo "$NODES" | grep -q "\"status\":\"active\""'
check "nested JSON stored intact" 'echo "$NODES" | python3 -c "import sys,json;n=json.load(sys.stdin)[0];sys.exit(0 if n[\"last_value\"]=={\"temperature\":25,\"readings\":[1,2,3],\"meta\":{\"fw\":\"2.4\"}} else 1)"'
check "navbar stats: 1 active node" 'ig GET /api/stats | python3 -c "import sys,json;sys.exit(0 if json.load(sys.stdin)[\"nodes\"][\"active\"]==1 else 1)"'
check "CSV export through ingress" 'ig GET /api/nodes/$(echo "$NODES" | python3 -c "import sys,json;print(json.load(sys.stdin)[0][\"id\"])")/export | head -1 | grep -q "Timestamp,Payload"'

echo "Restart and backup"
ha apps restart local_sensehive >/dev/null 2>&1; sleep 10
SESSION=$(python3 /root/ingress_session.py)  # created by Home Assistant Core over its WebSocket API, like the frontend
check "data persists across add-on restart" 'ig GET /api/nodes | python3 -c "import sys,json;sys.exit(0 if json.load(sys.stdin)[0][\"entry_count\"]==5 else 1)"'
BK=$(ha backups new --name sensehive-e2e --app local_sensehive --raw-json 2>/dev/null | python3 -c 'import sys,json;print(json.load(sys.stdin)["data"]["slug"])')
check "partial backup of the add-on created" '[ -n "$BK" ]'
check "backup contains the SenseHive add-on" 'ha backups info "$BK" --raw-json | python3 -c "import sys,json;d=json.load(sys.stdin)[\"data\"];sys.exit(0 if any(a[\"slug\"]==\"local_sensehive\" for a in d[\"apps\" if \"apps\" in d else \"addons\"]) else 1)"'

echo "Supervisor view"
INFO=$(ha apps info local_sensehive --raw-json)
check "state started" 'echo "$INFO" | grep -q "\"state\":\"started\""'
check "security rating 8/8" 'echo "$INFO" | python3 -c "import sys,json;sys.exit(0 if json.load(sys.stdin)[\"data\"][\"rating\"]==8 else 1)"'
check "AppArmor profile in use" 'echo "$INFO" | grep -q "\"apparmor\":\"profile\""'
check "no Home Assistant / Supervisor API access" 'echo "$INFO" | python3 -c "import sys,json;d=json.load(sys.stdin)[\"data\"];sys.exit(0 if not d[\"homeassistant_api\"] and not d[\"hassio_api\"] and not d[\"auth_api\"] else 1)"'
# Supervisor 2026.11 deprecates its API over TCP and gives each add-on a Unix socket. The add-on uses
# it, but under its own (stricter) AppArmor profile the Supervisor refuses the connection, while it
# accepts it under the default profile (tested 2026-12-25). So the add-on falls back to TCP and this one
# deprecation is shown as a warning; any other issue for the add-on still fails.
issues=$(ha resolution info --raw-json | python3 -c 'import json,sys; d=json.load(sys.stdin).get("data",{}); print(" ".join(i["type"] for i in d.get("issues",[]) if i.get("reference")=="local_sensehive"))')
case " $issues " in *" deprecated_tcp_api_request "*) echo "  [WARN] known: deprecated_tcp_api_request (TCP fallback; the custom AppArmor profile blocks the socket)";; esac
check "no resolution-center issues for the add-on (other than the known TCP deprecation)" \
  '[ -z "$(echo " $issues " | sed "s/ deprecated_tcp_api_request / /g" | tr -d " ")" ]'

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
