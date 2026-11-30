#!/bin/bash
# Simulates a month of use on the wrongly released dev image (2026-10-22-r1-4deba11).
# usage: use-dev.sh <container> <output dir>
set -euo pipefail
C="${1:-npmt-dev}"
OUT="${2:-.}" # where the generated secrets are written
api() { # method path [json]
  docker exec "$C" curl -sk -b "/tmp/jar-${JAR:-admin}" -c "/tmp/jar-${JAR:-admin}" -X "$1" "https://127.0.0.1:81/api$2" -H 'Content-Type: application/json' ${3:+--data "$3"}
}
totp() { docker exec -w /app "$C" node -e "import('otplib').then(async m=>console.log(await m.generate({secret:'$1'})))"; }

# 1. admin logs in: bcrypt hash gets silently rehashed to argon2
api POST /tokens '{"identity":"admin@example.org","secret":"ProdPass123!"}'; echo
# 2. 2FA user logs in with TOTP (secret taken from the DB)
TFSECRET=$(docker exec -w /app "$C" node -e 'const D=require("better-sqlite3");const db=new D("/data/npmplus/database.sqlite");console.log(db.prepare("select secret from auth where type=?").get("totp").secret)')
JAR=tf api POST /tokens '{"identity":"tf@example.org","secret":"TfPass1234!"}'; echo
sleep 31 # avoid TOTP step reuse protection
JAR=tf api POST /tokens/totp "{\"code\":\"$(totp "$TFSECRET")\"}"; echo
# 3. admin enables TOTP under dev -> totp row + argon2 backup codes
ASECRET=$(api POST /users/1/mfa/totp | jq -r .secret)
api POST /users/1/mfa/totp/enable "{\"code\":\"$(totp "$ASECRET")\"}" > "$OUT/dev-admin-backup-codes.json"
echo "$ASECRET" > "$OUT/dev-admin-totp-secret.txt"
# 4. new proxy host created under dev
api POST /nginx/proxy-hosts '{"domain_names":["devhost.test"],"forward_scheme":"http","forward_host":"10.1.0.1","forward_port":3000,"npmplus_access_list_type":"custom","npmplus_access_list_ids":[1],"certificate_id":1,"ssl_forced":true,"npmplus_mtls_certificate_id":2,"npmplus_mtls_verify_client_optional":false,"npmplus_mtls_bypass_auth_request":true,"npmplus_auth_request":"tinyauth","locations":[{"path":"/files","forward_scheme":"path","forward_host":"/data/html/","forward_port":0,"npmplus_access_list_type":"public"},{"path":"/svc","forward_scheme":"http","forward_host":"10.1.0.2","forward_port":4000,"npmplus_access_list_type":"custom","npmplus_access_list_ids":[2,1]}]}' | jq -c '{id, err: .error}'
# 5. existing host edited under dev (H3: change forward port)
api PUT /nginx/proxy-hosts/3 '{"forward_port":8443}' | jq -c '{id, forward_port, err: .error}'
# 6. new user created under dev (argon2 password, empty nickname)
api POST /users '{"name":"Dev User","email":"Dev.User@Example.org","roles":[],"is_disabled":false,"auth":{"type":"password","secret":"DevPass1234!"}}' | jq -c '{id, err: .error}'
echo dev-usage done
