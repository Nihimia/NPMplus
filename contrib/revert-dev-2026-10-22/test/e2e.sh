#!/usr/bin/env bash
# End-to-end test of the transitional image, with the real NPMplus images:
#   2026-10-14-r1 (prod) -> 2026-10-22-r1 dev build (released by mistake) -> transitional image -> official 2026-11-18-r1
# compared with a reference that went 2026-10-14-r1 -> 2026-11-18-r1 directly.
#
# Needs bash and docker (internet access: image pulls and the certbot DNS plugin installed by NPMplus).
# jq is taken from the NPMplus image when it is not installed.
# usage: test/e2e.sh <work dir> [transitional image tag]
#   SCENARIO=4deba11  stays on the 2026-10-22-r1 dev build
#   SCENARIO=ae6589f  (default) then follows develop up to ae6589f (2026-11-20), like installations that used :develop
#   STOP_AFTER_DEV=1  stops once the dev state is ready (to inspect it)
set -euo pipefail

[ $# -ge 1 ] || { echo "usage: $0 <work dir> [transitional image tag]"; exit 2; }
mkdir -p "$1"
WORK="$(realpath "$1")"
IMAGE="${2:-npmplus-revert:test}"
HERE="$(dirname "$(realpath "$0")")"

OLD=docker.io/zoeyvid/npmplus:2026-10-14-r1
# amd64 image of the develop build pushed as :latest / :2026-10-22-r1 on 2026-10-22 (version 2026-10-22-r1-4deba11-2.16.0)
DEVIMG=ghcr.io/zoeyvid/npmplus@sha256:cc398134ba90f562799c4c11de51584f6c88d421463963251b25ddf6edeba7f3
# amd64 image of the develop build ae6589f (2026-11-20), pushed as :develop
DEV2IMG=ghcr.io/zoeyvid/npmplus@sha256:529605a4c9a7a7401148d1c9c41774dece497b5806e4f8f1e54bbeef4cab3f31
PROD=docker.io/zoeyvid/npmplus:2026-11-18-r1@sha256:de97158ec24f463ce2b7fe6bbac58afe0ee9f4e2eb6beed380b9af041b1abcf6
SCENARIO="${SCENARIO:-ae6589f}"
case "$SCENARIO" in 4deba11 | ae6589f) ;; *) echo "SCENARIO must be 4deba11 or ae6589f"; exit 2 ;; esac
P=npmplus-revert-test
if ! command -v jq >/dev/null; then
	jq() { docker run --rm -i --network none --entrypoint jq "$PROD" "$@"; }
	export -f jq
	export PROD
fi
CAPS=(--cap-drop ALL --cap-add NET_BIND_SERVICE --cap-add SETGID --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER -e TZ=Europe/Paris -e DISABLE_GRAVATAR=true)

ok() { echo "  ok: $*"; }
fail() { echo "  FAIL: $*"; exit 1; }
section() { echo; echo "== $*"; }
cleanup() { docker ps -aq --filter "name=^$P-" | xargs -r docker rm -f >/dev/null; }
trap cleanup EXIT
w() { docker run --rm -v "$WORK:/w" alpine "$@"; } # file operations on root-owned test data
start() { # name image dir [extra docker args]
	local name="$P-$1" image="$2" dir="$3"
	shift 3
	docker run -d --name "$name" "${CAPS[@]}" "$@" -v "$WORK/$dir:/data" "$image" >/dev/null
	for _ in $(seq 1 150); do
		# the API root is /api/ up to 2026-11-18-r1 and /api on later develop builds
		for root in /api/ /api; do
			[ "$(docker exec "$name" curl -sk -o /dev/null -w '%{http_code}' "https://127.0.0.1:81$root" 2>/dev/null)" = 200 ] && return 0
		done
		sleep 2
	done
	docker logs "$name" | tail -40
	fail "$name did not start"
}
stop() { docker stop -t 30 "$P-$1" >/dev/null && docker rm "$P-$1" >/dev/null; }
api() { # container jar method path [json]
	docker exec "$P-$1" curl -sk -b "/tmp/jar-$2" -c "/tmp/jar-$2" -X "$3" "https://127.0.0.1:81/api$4" -H 'Content-Type: application/json' ${5:+--data "$5"}
}
totp() { docker exec -w /app "$P-$1" node -e "import('otplib').then(async m=>console.log(await m.generate({secret:'$2'})))"; }
dump() { docker run --rm --network none --entrypoint node -v "$HERE:/t:ro" -v "$WORK/$1:/data" "$PROD" /t/dump-db.cjs /data/npmplus/database.sqlite "$2"; }
revert() { # dir [extra docker args] : runs the revert tool alone, prints its output, returns its exit code
	local dir="$1"
	shift
	docker run --rm --network none -e TZ=Europe/Paris "$@" --entrypoint node -v "$WORK/$dir:/data" "$IMAGE" /usr/local/share/npmplus-revert/revert-dev.mjs
}
sqlite() { docker run --rm --network none --entrypoint node -v "$WORK/$1:/data" "$PROD" -e "const D=require('/app/node_modules/better-sqlite3');const db=new D('/data/npmplus/database.sqlite');$2"; }
logs() { docker logs "$P-$1" 2>&1; }
has() { grep -qi -- "$2" <<<"$(logs "$1")"; } # container text
table() { awk "/^DATA $2\$/{f=1;next} /^DATA /{f=0} f" "$WORK/$1.data"; }

section "images"
docker pull -q "$OLD" >/dev/null && docker pull -q "$PROD" >/dev/null && docker pull -q --platform linux/amd64 "$DEVIMG" >/dev/null
[ "$(docker run --rm --entrypoint jq "$DEVIMG" -r .version /app/package.json)" = "2026-10-22-r1-4deba11-2.16.0" ] || fail "unexpected dev image"
if [ "$SCENARIO" = ae6589f ]; then
	docker pull -q --platform linux/amd64 "$DEV2IMG" >/dev/null
	[ "$(docker run --rm --entrypoint jq "$DEV2IMG" -r .version /app/package.json)" = "ae6589f" ] || fail "unexpected develop image"
fi
orig="$(docker run --rm --entrypoint cat "$PROD" /app/models/auth.js)"
{ diff -u <(printf '%s\n' "$orig") "$HERE/../auth.js" || true; } | tail -n +3 | diff -q - <(tail -n +3 "$HERE/../auth-transition.patch") >/dev/null ||
	fail "auth.js is not 2026-11-18-r1's auth.js with auth-transition.patch applied"
docker build -q -t "$IMAGE" "$HERE/.." >/dev/null
ok "images ready, transitional image built as $IMAGE"

section "1. NPMplus 2026-10-14-r1 with test data"
[ -z "$(ls -A "$WORK")" ] || fail "$WORK must be empty"
w sh -c 'mkdir -p /w/old/tls/certbot/accounts/acme-v02.api.letsencrypt.org/directory/test && echo "{}" > /w/old/tls/certbot/accounts/acme-v02.api.letsencrypt.org/directory/test/regr.json'
start old "$OLD" old --network none -e INITIAL_ADMIN_EMAIL=Admin@Example.org -e "INITIAL_ADMIN_PASSWORD=ProdPass123!"
bash "$HERE/populate-old.sh" "$P-old" "$WORK" >/dev/null
# a DNS challenge certificate cannot be created offline through the API: insert it with its certbot files,
# expires_on in local time like 2026-11-18-r1 writes it
docker exec "$P-old" sh -c 'd=/data/tls/certbot; mkdir -p $d/archive/npm-3 $d/live/npm-3 && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 60 -subj "/CN=dns.test" -keyout $d/archive/npm-3/privkey1.pem -out $d/archive/npm-3/cert1.pem 2>/dev/null && for f in fullchain chain; do cp $d/archive/npm-3/cert1.pem $d/archive/npm-3/${f}1.pem; done && for f in cert privkey fullchain chain; do ln -rs $d/archive/npm-3/${f}1.pem $d/live/npm-3/$f.pem; done'
docker exec -w /app "$P-old" node -e '
const D=require("better-sqlite3"); const { X509Certificate } = require("node:crypto"); const fs=require("node:fs");
const local=(d)=>{const p=(n)=>String(n).padStart(2,"0"); return `${d.getFullYear()}-${p(d.getMonth()+1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;};
const expires=local(new Date(new X509Certificate(fs.readFileSync("/data/tls/certbot/archive/npm-3/cert1.pem")).validTo));
const db=new D("/data/npmplus/database.sqlite"); const now=local(new Date());
db.prepare("insert into certificate (created_on,modified_on,owner_user_id,is_deleted,provider,nice_name,domain_names,expires_on,meta) values (?,?,1,0,?,?,?,?,?)").run(now,now,"letsencrypt","dns.test, *.dns.test",JSON.stringify(["dns.test","*.dns.test"]),expires,JSON.stringify({dns_challenge:true,dns_provider:"cloudflare",dns_provider_credentials:"dns_cloudflare_api_token = 0123456789abcdef",propagation_seconds:30,reuse_key:true}));'
api old admin PUT /nginx/proxy-hosts/2 '{"certificate_id":3,"ssl_forced":true}' | jq -e '.certificate_id == 3' >/dev/null || fail "certificate assignment"
stop old
w cp -a /w/old /w/before
ok "test data created"

section "2. reference: 2026-10-14-r1 -> 2026-11-18-r1 directly"
w cp -a /w/before /w/ref
start ref "$PROD" ref
stop ref
ok "reference ready"

section "3. the mistake: 2026-10-14-r1 -> 2026-10-22-r1 dev build, then a month of use"
w cp -a /w/before /w/dev
start dev "$DEVIMG" dev
bash "$HERE/use-dev.sh" "$P-dev" "$WORK" >/dev/null
stop dev
if [ "$SCENARIO" = ae6589f ]; then
	start dev2 "$DEV2IMG" dev
	bash "$HERE/use-dev-ae6589f.sh" "$P-dev2" "$WORK" >/dev/null
	stop dev2
fi
w cp -a /w/dev /w/dev-snapshot
ok "dev state ready (scenario $SCENARIO)"
[ -z "${STOP_AFTER_DEV:-}" ] || { echo "stopped after the dev state, as asked"; trap - EXIT; cleanup; exit 0; }

section "4. dry run changes nothing"
w cp -a /w/dev-snapshot /w/dry
out="$(revert dry -e NPMPLUS_REVERT_DRY_RUN=true)" || fail "dry run exit code"
grep -q "simulation on a copy of the database succeeded" <<<"$out" || fail "dry run"
# the dry run works on a copy of the database in /tmp: not a single file of /data may change, appear or disappear
tree() { w sh -c "cd /w/$1 && find . | sort && find . -type f | sort | xargs sha256sum"; }
[ "$(tree dev-snapshot)" = "$(tree dry)" ] || fail "dry run changed /data"
ok "dry run simulated the revert and left /data byte-identical"

section "5. refusals change nothing"
check_refusal() { # label dir expected-text [docker args]
	local label="$1" dir="$2" text="$3"
	shift 3
	local before out
	before="$(w sha256sum "/w/$dir/npmplus/database.sqlite")"
	if out="$(revert "$dir" "$@")"; then fail "$label: accepted"; fi
	grep -q "$text" <<<"$out" || { echo "$out"; fail "$label: wrong message"; }
	[ "$before" = "$(w sha256sum "/w/$dir/npmplus/database.sqlite")" ] || fail "$label: database changed"
	[ -z "$(w find "/w/$dir" -maxdepth 1 -name "npmplus-revert-backup-*")" ] || fail "$label: backup written"
	ok "$label refused, nothing changed"
}
w cp -a /w/dev-snapshot /w/refuse1 && sqlite refuse1 'db.prepare("insert into migrations (name,batch,migration_time) values (?,3,0)").run("20261101000000_newer_dev.js")'
check_refusal "unknown migration" refuse1 "migrations this tool does not know"
w cp -a /w/dev-snapshot /w/refuse2 && sqlite refuse2 'db.exec("alter table proxy_host add column extra integer")'
check_refusal "unexpected schema" refuse2 "schema is not the one"
w cp -a /w/dev-snapshot /w/refuse3
check_refusal "MySQL configuration" refuse3 "only SQLite" -e DB_MYSQL_HOST=db
if [ "$SCENARIO" = ae6589f ]; then
	w cp -a /w/dev-snapshot /w/refuse4 && sqlite refuse4 'db.prepare("update npmplus_location set location_type = ? where id = (select min(id) from npmplus_location)").run("$")'
	check_refusal "location of type \$" refuse4 'type "\$" do not exist'
	w cp -a /w/dev-snapshot /w/refuse5 && sqlite refuse5 'db.prepare("update stream set npmplus_proxy_protocol_forwarding = 2").run()'
	check_refusal "PROXY protocol v2 stream" refuse5 "PROXY protocol v2"
fi
out="$(revert ref)" || fail "prod database: exit code"
grep -q "already in the 2026-11-18-r1 state" <<<"$out" || fail "prod database not recognised"
ok "a 2026-11-18-r1 database is left alone"

section "5b. raw output of the revert equals the reference"
w cp -a /w/dev-snapshot /w/rev
revert rev >/dev/null || fail "revert"
dump rev data > "$WORK/rev.data"; dump ref data > "$WORK/ref.data"
nomod() { sed 's/"modified_on":"[^"]*",//'; }
notime() { sed 's/"migration_time":[0-9]*,//'; }
if [ "$SCENARIO" = 4deba11 ]; then
	for t in migrations dead_host redirection_host stream setting access_list_auth; do
		diff <(table ref "$t") <(table rev "$t") >/dev/null || fail "table $t differs right after the revert"
	done
	ok "tables migrations, dead_host, redirection_host, stream, setting, access_list_auth identical to the reference, modified_on included"
else
	# ae6589f regenerated every config (its env hash differed), which sets modified_on; the 5 restored migration rows get
	# the time of their neighbour
	diff <(table ref migrations | notime) <(table rev migrations | notime) >/dev/null || fail "migrations table differs"
	for t in dead_host redirection_host stream setting access_list_auth; do
		diff <(table ref "$t" | nomod) <(table rev "$t" | nomod) >/dev/null || fail "table $t differs right after the revert"
	done
	ok "migrations (ids, names, batches) and tables dead_host, redirection_host, stream, setting, access_list_auth identical to the reference"
fi
# dates: develop ae6589f converted them to UTC, they must be back to the local time 2026-11-18-r1 writes
dates() { sed -n 's/.*"created_on":"\([^"]*\)".*"id":\([0-9]*\).*/\2 \1/p'; }
for t in access_list access_list_auth access_list_client auth certificate dead_host proxy_host redirection_host stream user user_permission; do
	join <(table ref "$t" | dates | sort) <(table rev "$t" | dates | sort) | awk -v t="$t" '$2" "$3 != $4" "$5 { print "  " t " id " $1 ": " $2 " " $3 " != " $4 " " $5; bad=1 } END { exit bad }' || fail "created_on of $t differs"
done
[ "$(table ref certificate | sed -n 's/.*"expires_on":"\([^"]*\)".*/\1/p')" = "$(table rev certificate | sed -n 's/.*"expires_on":"\([^"]*\)".*/\1/p')" ] || fail "certificate expires_on differs"
ok "created_on of every row and expires_on of the certificates identical to the reference (local time)"
if [ "$SCENARIO" = ae6589f ]; then
	q() { sqlite rev "console.log(JSON.stringify($1))"; }
	[ "$(q 'JSON.parse(db.prepare("select locations from proxy_host where id=7").get().locations).map(l=>[l.location_type,l.npmplus_auth_request,l.npmplus_proxy_response_buffering])')" = '[["= ","authelia",false],["^~ ","none",true]]' ] || fail "ae6589f locations"
	[ "$(q 'db.prepare("select npmplus_proxy_response_buffering b, npmplus_crowdsec_appsec c from proxy_host where id in (1,7) order by id").all()')" = '[{"b":1,"c":0},{"b":1,"c":1}]' ] || fail "ae6589f host options"
	[ "$(q 'db.prepare("select roles from user where email=?").get("admin2@example.org").roles')" = '"[\"admin\"]"' ] || fail "ae6589f admin role"
	[ "$(q 'JSON.parse(db.prepare("select meta from certificate where id=3").get().meta).dns_challenge')" = 'true' ] || fail "ae6589f dns challenge"
	ok "ae6589f options translated: global auth, location types, buffering, appsec, admin role, DNS challenge"
fi

section "5b2. old installation: migration ids in another order than a fresh install"
w cp -a /w/dev-snapshot /w/old-order
# on an old installation, migrations added later to the release got higher ids than migrations with "later" names
sqlite old-order 'const r=db.prepare("select id,name from migrations order by id limit 2").all(); db.prepare("update migrations set id=-1 where id=?").run(r[0].id); db.prepare("update migrations set id=? where id=?").run(r[0].id,r[1].id); db.prepare("update migrations set id=? where id=-1").run(r[1].id);'
out="$(revert old-order)" || { echo "$out"; fail "old installation refused"; }
grep -q "database reverted and verified" <<<"$out" || fail "old installation not reverted"
ok "migration ids in the order of an old installation are accepted"

section "5c. a run interrupted after its commit is finished by the next one"
w cp -a /w/dev-snapshot /w/intr
revert intr >/dev/null || fail "revert"
# put the dev files back as if the file step had not run, with the pending file written before the commit
devfiles="$(w sh -c 'cd /w/intr/npmplus-revert-backup-*/files && find . -type f | sed "s|^\./||"' | tr '\n' ' ')"
[ -n "$devfiles" ] || fail "test setup: no file in the backup"
w sh -c "cd /w/intr/npmplus-revert-backup-*/files && cp -a . /w/intr/"
pending="$(printf '"/data/%s",' $devfiles)"
w sh -c "printf '%s' '{\"copies\":[],\"files\":[${pending%,}]}' > /w/intr/npmplus/npmplus-revert-pending.json"
for f in $devfiles; do w test -e "/w/intr/$f" || fail "test setup: $f not restored"; done
out="$(revert intr)" || fail "resume exit code"
grep -q "finished the file step of an interrupted revert" <<<"$out" || { echo "$out"; fail "resume not detected"; }
for f in $devfiles npmplus/npmplus-revert-pending.json; do ! w test -e "/w/intr/$f" || fail "resume did not remove $f"; done
ok "interrupted file step finished on the next start"

section "6. transitional image on the dev state"
w cp -a /w/dev-snapshot /w/e2e
# a gravatar cached by dev (named after the user id) must be renamed the 2026-11-18-r1 way (sha256 of the email)
w sh -c 'printf "\211PNG test" > /w/e2e/npmplus/gravatar/2.png'
sqlite e2e 'db.prepare("update user set avatar = ? where id = 2").run("/images/gravatar/2.png?v=1")'
start e2e "$IMAGE" e2e
has e2e "database reverted and verified against the 2026-11-18-r1 schema" || fail "revert log"
has e2e "all hosts will be regenerated" || fail "nginx configs not regenerated"
! has e2e "corrupt\|Startup Error" || fail "backend startup error"
api e2e x POST /tokens '{"identity":"admin@example.org","secret":"wrong-password"}' | jq -e '.error' >/dev/null || fail "wrong password accepted"
ok "wrong password refused on a dev (argon2) hash"
CH="$(api e2e admin POST /tokens '{"identity":"admin@example.org","secret":"ProdPass123!"}' | jq -r .challenge_token)"
api e2e admin POST /tokens/2fa "{\"challenge_token\":\"$CH\",\"code\":\"$(totp e2e "$(cat "$WORK/dev-admin-totp-secret.txt")")\"}" | jq -e .expires >/dev/null || fail "admin login"
ok "admin: dev password accepted once, TOTP enabled under dev works"
TF="$(sqlite before 'console.log(JSON.parse(db.prepare("select meta from auth where user_id=2 and type=?").get("password").meta).totp_secret)')"
CH="$(api e2e tf POST /tokens '{"identity":"tf@example.org","secret":"TfPass1234!"}' | jq -r .challenge_token)"
api e2e tf POST /tokens/2fa "{\"challenge_token\":\"$CH\",\"code\":\"$(totp e2e "$TF")\"}" | jq -e .expires >/dev/null || fail "tf TOTP login"
CH="$(api e2e tf2 POST /tokens '{"identity":"tf@example.org","secret":"TfPass1234!"}' | jq -r .challenge_token)"
api e2e tf2 POST /tokens/2fa "{\"challenge_token\":\"$CH\",\"code\":\"$(jq -r '.backup_codes[0]' < "$WORK/prod-tf-backup-codes.json")\"}" | jq -e .expires >/dev/null || fail "tf backup code login"
ok "tf: original TOTP and original backup code work"
api e2e devuser POST /tokens '{"identity":"dev.user@example.org","secret":"DevPass1234!"}' | jq -e .expires >/dev/null || fail "dev user login"
ok "user created under dev can log in"
if [ "$SCENARIO" = ae6589f ]; then
	api e2e admin2 POST /tokens '{"identity":"admin2@example.org","secret":"Admin2Pass123!"}' | jq -e .expires >/dev/null || fail "ae6589f user login"
	api e2e admin2 GET /users | jq -e 'length >= 4' >/dev/null || fail "ae6589f admin user is not admin"
	ok "admin created under develop ae6589f can log in and is admin"
fi
[ "$(sqlite e2e 'console.log(db.prepare("select count(*) c from auth where type=? and secret not like ?").get("password","$2%").c)')" = 0 ] || fail "passwords not converted"
ok "every password is stored as bcrypt again"
HASH="$(printf '%s' tf@example.org | sha256sum | cut -d' ' -f1)"
w test -f "/w/e2e/npmplus/gravatar/$HASH.png" && ! w test -e /w/e2e/npmplus/gravatar/2.png || fail "gravatar not renamed"
[ "$(sqlite e2e 'console.log(db.prepare("select avatar from user where id=2").get().avatar)')" = "/images/gravatar/$HASH.png" ] || fail "avatar column"
ok "dev gravatar renamed the 2026-11-18-r1 way"
docker restart "$P-e2e" >/dev/null && sleep 5
has e2e "you can now switch to the official image" || fail "second start"
stop e2e
ok "second start: nothing left to revert"

section "7. official 2026-11-18-r1 image on the reverted data"
start official "$PROD" e2e
! has official "corrupt\|Startup Error" || fail "official image startup"
docker exec "$P-official" nginx -t >/dev/null 2>&1 || fail "nginx -t"
api official devuser POST /tokens '{"identity":"dev.user@example.org","secret":"DevPass1234!"}' | jq -e .expires >/dev/null || fail "login on official image"
api official admin POST /tokens '{"identity":"admin@example.org","secret":"ProdPass123!"}' | jq -e .requires_2fa >/dev/null || fail "admin 2FA on official image"
stop official
ok "official image starts, nginx -t passes, logins work"

section "8. comparison with the reference"
for d in ref e2e; do dump "$d" schema > "$WORK/$d.schema"; dump "$d" sql > "$WORK/$d.sql"; dump "$d" data > "$WORK/$d.data"; done
diff "$WORK/ref.schema" "$WORK/e2e.schema" || fail "schema differs from the reference"
ok "schema identical to the reference (columns, types, defaults, keys, indexes)"
diff "$WORK/ref.sql" "$WORK/e2e.sql" || fail "CREATE statements differ from the reference"
ok "CREATE statements identical to the reference, character for character"
# 2026-11-18-r1 sets modified_on whenever it regenerates a host config, which the revert asks it to do
for t in migrations dead_host redirection_host stream setting access_list_auth; do
	diff <(table ref "$t" | nomod | notime) <(table e2e "$t" | nomod | notime) >/dev/null || fail "table $t differs"
done
ok "after real use, the same tables are still identical to the reference (modified_on aside: set by every config regeneration)"
changed="$(w sh -c 'cd /w; for f in $(cd ref/nginx && find . -name "*.conf" | sort); do diff -q ref/nginx/$f e2e/nginx/$f >/dev/null 2>&1 || echo $f; done' | tr '\n' ' ')"
# proxy host 1 used the two options dev removed (and its buffering was changed under develop ae6589f),
# proxy host 3 was edited under dev
[ "$changed" = "./proxy_host/1.conf ./proxy_host/3.conf " ] || fail "unexpected nginx config differences: $changed"
ok "nginx configs identical to the reference, except the 2 hosts changed by dev itself"

echo
echo "ALL TESTS PASSED (scenario $SCENARIO)"
