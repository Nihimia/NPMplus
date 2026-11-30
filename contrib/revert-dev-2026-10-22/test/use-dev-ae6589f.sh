#!/bin/bash
# Simulates the use of a later develop build (ae6589f, 2026-11-20) on top of the 2026-10-22-r1 dev build state:
# login (TOTP), new host using the options introduced since, edit of an existing host, new admin user.
# usage: use-dev-ae6589f.sh <container> <output dir of use-dev.sh>
set -euo pipefail
C="${1:-npmt-dev2}"
OUT="${2:-.}"
api() { # method path [json]
	docker exec "$C" curl -sk -b "/tmp/jar-${JAR:-admin}" -c "/tmp/jar-${JAR:-admin}" -X "$1" "https://127.0.0.1:81/api$2" -H 'Content-Type: application/json' ${3:+--data "$3"}
}
# node:sqlite build, no otplib CLI helper in PATH: generate the code with the app's otplib
totp() { docker exec -w /app "$C" node -e "import('otplib').then(async m=>console.log(await m.generate({secret:'$1'})))"; }

# the admin enabled TOTP under the 2026-10-22-r1 dev build (use-dev.sh)
sleep 31 # this build refuses a TOTP code from an already used 30 s step
api POST /tokens '{"identity":"admin@example.org","secret":"ProdPass123!"}' | jq -e .requiresTotp >/dev/null
api POST /tokens/totp "{\"code\":\"$(totp "$(cat "$OUT/dev-admin-totp-secret.txt")")\"}" | jq -e .expires >/dev/null

# new host with the options added after 2026-10-22: response buffering modes, "global" auth request on a location
api POST /nginx/proxy-hosts '{"domain_names":["dev2host.test"],"forward_scheme":"http","forward_host":"10.2.0.1","forward_port":8000,
 "npmplus_proxy_response_buffering":"off_forced","npmplus_auth_request":"authelia","npmplus_auth_request_upstream":"http://10.0.0.50:9091",
 "npmplus_disable_crowdsec_appsec":true,"npmplus_access_list_type":"custom","npmplus_access_list_ids":[2],
 "locations":[
  {"path":"/exact","location_type":"=","forward_scheme":"http","forward_host":"10.2.0.2","forward_port":8001,"npmplus_proxy_response_buffering":"ram_only_auto"},
  {"path":"/open","location_type":"^~","forward_scheme":"http","forward_host":"10.2.0.3","forward_port":8002,"npmplus_auth_request":"none","npmplus_access_list_type":"public","npmplus_proxy_response_buffering":"off_auto"}
 ]}' | jq -c '{id, err: .error}'
# existing host edited
api PUT /nginx/proxy-hosts/1 '{"npmplus_proxy_response_buffering":"off_auto"}' | jq -c '{id, err: .error}'
# new admin user
api POST /users '{"name":"Second Admin","email":"admin2@example.org","npmplus_is_admin":true,"is_disabled":false,"auth":{"type":"password","secret":"Admin2Pass123!"}}' | jq -c '{id, err: .error}'
echo dev-ae6589f usage done
