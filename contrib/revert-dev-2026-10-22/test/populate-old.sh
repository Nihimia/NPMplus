#!/bin/bash
# Populates a running NPMplus 2026-10-14-r1 test container through its API.
# usage: populate-old.sh <container> <output dir>
set -euo pipefail
C="${1:-npmt-old}"
OUT="${2:-.}" # where the generated backup codes are written
api() { # method path [json]
  docker exec "$C" curl -sk -b "/tmp/jar-${JAR:-admin}" -c "/tmp/jar-${JAR:-admin}" -X "$1" "https://127.0.0.1:81/api$2" -H 'Content-Type: application/json' ${3:+--data "$3"}
}
api POST /tokens '{"identity":"admin@example.org","secret":"ProdPass123!"}' | jq -e .expires >/dev/null || { echo "login failed"; exit 1; }

# access lists
AL1=$(api POST /nginx/access-lists '{"name":"AL1 auth+clients","satisfy_any":true,"pass_auth":true,"items":[{"username":"bob","password":"bobpass"}],"clients":[{"address":"10.0.0.0/8","directive":"allow"},{"address":"all","directive":"deny"}]}' | jq -r .id)
AL2=$(api POST /nginx/access-lists '{"name":"AL2 clients","satisfy_any":false,"pass_auth":false,"items":[],"clients":[{"address":"192.168.0.0/16","directive":"allow"}]}' | jq -r .id)
AL3=$(api POST /nginx/access-lists '{"name":"AL3 to delete","items":[],"clients":[{"address":"1.2.3.4","directive":"allow"}]}' | jq -r .id)
echo "AL: $AL1 $AL2 $AL3"

# custom certificate + mtls CA
docker exec "$C" sh -c 'cd /tmp && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -subj "/CN=custom.test" -keyout k.pem -out c.pem 2>/dev/null && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -subj "/CN=Test CA" -keyout ca.key -out ca.pem 2>/dev/null'
CERT=$(api POST /nginx/certificates '{"provider":"other","nice_name":"custom cert"}' | jq -r .id)
docker exec "$C" curl -sk -X POST "https://127.0.0.1:81/api/nginx/certificates/$CERT/upload" -b /tmp/jar-admin -F certificate=@/tmp/c.pem -F certificate_key=@/tmp/k.pem >/dev/null
MTLS=$(api POST /nginx/certificates '{"provider":"mtls","nice_name":"mtls ca"}' | jq -r .id)
docker exec "$C" curl -sk -X POST "https://127.0.0.1:81/api/nginx/certificates/$MTLS/upload" -b /tmp/jar-admin -F certificate=@/tmp/ca.pem >/dev/null
echo "CERT: $CERT MTLS: $MTLS"

LOC_DEF='"caching_enabled":false,"block_exploits":false,"allow_websocket_upgrade":false,"npmplus_noindex":false,"npmplus_crowdsec_appsec":false,"npmplus_proxy_request_buffering":false,"npmplus_proxy_response_buffering":false,"npmplus_upstream_compression":false,"npmplus_fancyindex":false,"npmplus_x_frame_options":"SAMEORIGIN","npmplus_auth_request":"none","npmplus_auth_request_upstream":"","advanced_config":""'

H1=$(api POST /nginx/proxy-hosts "{\"domain_names\":[\"h1.test\"],\"forward_scheme\":\"http\",\"forward_host\":\"10.0.0.1\",\"forward_port\":8080,
 \"certificate_id\":$CERT,\"ssl_forced\":true,\"hsts_enabled\":true,\"block_exploits\":true,\"caching_enabled\":true,\"allow_websocket_upgrade\":true,
 \"npmplus_access_list_type\":\"custom\",\"npmplus_access_list_ids\":[$AL1],\"npmplus_spoof_host_header\":true,\"npmplus_disable_uri_sanitisation\":true,
 \"npmplus_location_config\":\"add_header X-Test 1;\",\"advanced_config\":\"# host advanced\",
 \"meta\":{\"npmplus_mtls_certificate_id\":$MTLS,\"npmplus_mtls_verify_client_optional\":false},
 \"locations\":[
  {\"path\":\"/api\",\"forward_scheme\":\"http\",\"forward_host\":\"10.0.0.2\",\"forward_port\":9000,\"npmplus_access_list_type\":\"custom\",\"npmplus_access_list_ids\":[$AL2],$LOC_DEF,\"npmplus_spoof_host_header\":true,\"npmplus_disable_uri_sanitisation\":false},
  {\"path\":\"/static\",\"location_type\":\"^~ \",\"forward_scheme\":\"path\",\"forward_host\":\"/data/html/\",\"forward_port\":null,\"npmplus_access_list_type\":\"public\",\"npmplus_access_list_ids\":[],$LOC_DEF,\"npmplus_fancyindex\":true},
  {\"path\":\"/php\",\"forward_scheme\":\"path\",\"forward_host\":\"/data/html\",\"forward_port\":84,\"npmplus_access_list_type\":\"global\",\"npmplus_access_list_ids\":[],$LOC_DEF},
  {\"path\":\"/sub/path\",\"forward_scheme\":\"https\",\"forward_host\":\"backend.test/deep/path\",\"forward_port\":8443,\"npmplus_access_list_type\":\"custom\",\"npmplus_access_list_ids\":[$AL1,$AL2],$LOC_DEF,\"npmplus_noindex\":true,\"npmplus_x_frame_options\":\"DENY\",\"advanced_config\":\"# loc advanced\"},
  {\"path\":\"/off\",\"npmplus_enabled\":false,\"forward_scheme\":\"http\",\"forward_host\":\"10.0.0.9\",\"forward_port\":80,\"npmplus_access_list_type\":\"global\",\"npmplus_access_list_ids\":[],$LOC_DEF}
 ]}" | jq -r '.id // .')
echo "H1: $H1"
H2=$(api POST /nginx/proxy-hosts '{"domain_names":["h2.test","www.h2.test"],"forward_scheme":"path","forward_host":"/data/html","forward_port":null,"npmplus_access_list_type":"public","npmplus_access_list_ids":[],"npmplus_fancyindex":true}' | jq -r '.id // .')
H3=$(api POST /nginx/proxy-hosts "{\"domain_names\":[\"h3.test\"],\"forward_scheme\":\"https\",\"forward_host\":\"10.0.0.3\",\"forward_port\":443,\"npmplus_access_list_type\":\"custom\",\"npmplus_access_list_ids\":[$AL2],\"npmplus_auth_request\":\"authelia\",\"npmplus_auth_request_upstream\":\"http://10.0.0.50:9091\",\"locations\":[{\"path\":\"/\",\"location_type\":\"= \",\"forward_scheme\":\"grpc\",\"forward_host\":\"10.0.0.4\",\"forward_port\":50051,\"npmplus_access_list_type\":\"custom\",\"npmplus_access_list_ids\":[$AL3],$LOC_DEF,\"caching_enabled\":true,\"block_exploits\":true}]}" | jq -r '.id // .')
H4=$(api POST /nginx/proxy-hosts '{"domain_names":["deleted.test"],"forward_scheme":"http","forward_host":"10.0.0.5","forward_port":80}' | jq -r '.id // .')
H5=$(api POST /nginx/proxy-hosts '{"domain_names":["disabled.test"],"forward_scheme":"http","forward_host":"10.0.0.6","forward_port":81}' | jq -r '.id // .')
echo "H2..H5: $H2 $H3 $H4 $H5"
api POST "/nginx/proxy-hosts/$H5/disable" >/dev/null
api DELETE "/nginx/proxy-hosts/$H4" >/dev/null
api DELETE "/nginx/access-lists/$AL3" >/dev/null

R1=$(api POST /nginx/redirection-hosts '{"domain_names":["r1.test"],"forward_scheme":"https","forward_domain_name":"example.org","forward_http_code":301,"preserve_path":true,"meta":{"npmplus_mtls_certificate_id":'$MTLS',"npmplus_mtls_verify_client_optional":true}}' | jq -r '.id // .')
D1=$(api POST /nginx/dead-hosts '{"domain_names":["d1.test"]}' | jq -r '.id // .')
S1=$(api POST /nginx/streams '{"incoming_port":"7000","forwarding_host":"10.0.0.7","forwarding_port":"7001","tcp_forwarding":true,"udp_forwarding":false,"npmplus_description":"stream one"}' | jq -r '.id // .')
echo "R1 D1 S1: $R1 $D1 $S1"

# users: one with 2FA, one soft-deleted
U2=$(api POST /users '{"name":"Two Factor","nickname":"tf","email":"TF@Example.org","roles":["admin"],"is_disabled":false,"auth":{"type":"password","secret":"TfPass1234!"}}' | jq -r '.id // .')
U3=$(api POST /users '{"name":"Gone","nickname":"gone","email":"gone@example.org","roles":[],"is_disabled":false,"auth":{"type":"password","secret":"GonePass123!"}}' | jq -r '.id // .')
echo "U2 U3: $U2 $U3"
api DELETE "/users/$U3" >/dev/null
JAR=tf api POST /tokens '{"identity":"tf@example.org","secret":"TfPass1234!"}' >/dev/null
SECRET=$(JAR=tf api POST "/users/$U2/2fa" | jq -r .secret)
CODE=$(docker exec -w /app "$C" node -e "import('otplib').then(async m=>console.log(await m.generate({secret:'$SECRET'})))")
JAR=tf api POST "/users/$U2/2fa/enable" "{\"code\":\"$CODE\"}" > "$OUT/prod-tf-backup-codes.json"
echo "2FA secret $SECRET enabled: $(JAR=tf api GET "/users/$U2/2fa")"
echo done
