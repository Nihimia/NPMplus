#!/usr/bin/env node
// Reverts an NPMplus installation that was upgraded to the develop build wrongly published as
// 2026-10-22-r1 (commit 4deba11, version "2026-10-22-r1-4deba11-2.16.0") back to the state that
// NPMplus 2026-11-18-r1 expects, so that the normal release images can be used again.
// Installations that then followed :develop up to ae6589f (2026-11-20) are supported too: they are first
// brought back to the 2026-10-22-r1 dev build state, in the same transaction.
//
// It must run inside the 2026-11-18-r1 image (it uses its node, better-sqlite3 and migration list),
// before NPMplus starts. SQLite only.
//
// Environment:
//   NPMPLUS_REVERT_DRY_RUN=true  work on a temporary copy of the database, change nothing in /data
//
// Exit codes: 0 = done or nothing to do, 1 = refused or failed (nothing was changed in that case,
// unless the message says otherwise).

import { createHash } from "node:crypto";
import { copyFileSync, cpSync, existsSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { createStatements, Database, describeSchema, diffSchemas } from "./schema.mjs";

const here = path.dirname(fileURLToPath(import.meta.url));
const PROD = JSON.parse(readFileSync(path.join(here, "reference/prod-2026-11-18-r1.json"), "utf8"));
const DEV = JSON.parse(readFileSync(path.join(here, "reference/dev-2026-10-22-r1-4deba11.json"), "utf8"));
const LATER = JSON.parse(readFileSync(path.join(here, "reference/dev-ae6589f.json"), "utf8"));

const DATA = "/data";
const DB_FILE = `${DATA}/npmplus/database.sqlite`;
const DRY_RUN = process.env.NPMPLUS_REVERT_DRY_RUN === "true";
// written just before the commit and removed once the files are done, so that an interrupted run is finished by the next one
const PENDING = `${DATA}/npmplus/npmplus-revert-pending.json`;
let committed = false;
const DEV_ONLY_MIGRATIONS = DEV.migrations.filter((m) => !PROD.migrations.includes(m));
// develop after 2026-10-22: 9 more migrations, and 5 prod migrations whose files and rows it removed
const LATER_ONLY_MIGRATIONS = LATER.migrations.filter((m) => !DEV.migrations.includes(m));
const LATER_REMOVED_MIGRATIONS = DEV.migrations.filter((m) => !LATER.migrations.includes(m));
// the columns the develop migration 20261025170922_utc_dates converted from local time to UTC
const UTC_DATE_COLUMNS = [
	["auth", ["created_on", "modified_on"]],
	["user", ["created_on", "modified_on"]],
	["user_permission", ["created_on", "modified_on"]],
	["proxy_host", ["created_on", "modified_on"]],
	["redirection_host", ["created_on", "modified_on"]],
	["dead_host", ["created_on", "modified_on"]],
	["stream", ["created_on", "modified_on"]],
	["access_list", ["created_on", "modified_on"]],
	["certificate", ["created_on", "modified_on", "expires_on"]],
	["access_list_auth", ["created_on", "modified_on"]],
	["access_list_client", ["created_on", "modified_on"]],
	["audit_log", ["created_on", "modified_on"]],
];
// tables whose definition the dev migrations changed; they are rebuilt with the exact 2026-11-18-r1 definition
const REBUILT_TABLES = [
	"access_list",
	"certificate",
	"dead_host",
	"npmplus_proxy_host_access_list",
	"proxy_host",
	"redirection_host",
	"stream",
	"user",
];
// tables touched by the revert, checked against the dev reference before and the prod reference after
const TOUCHED_TABLES = [...REBUILT_TABLES, "auth", "migrations", "user_permission"];
const rebuiltWithProd = new Set();
const FACTOR_TYPES = ["totp", "totp_pending", "backup_code"];

const notes = [];
const log = (msg = "") => console.log(`[npmplus-revert] ${msg}`);
const note = (msg) => notes.push(msg);
class Refusal extends Error {}

const parseJson = (value, fallback) => {
	if (value === null || value === undefined || value === "") return fallback;
	if (typeof value !== "string") return value;
	try {
		return JSON.parse(value);
	} catch {
		return fallback;
	}
};
const isDevArgon2 = (secret) => typeof secret === "string" && secret.startsWith("{");
const sqliteToIso = (value) => `${String(value).replace(" ", "T")}${String(value).includes(".") ? "" : ".000"}Z`;

/* -------------------------------------------------------------------------- */
/* checks                                                                     */
/* -------------------------------------------------------------------------- */

const usesExternalDatabase = () => {
	const keys = ["DB_MYSQL_HOST", "DB_POSTGRES_HOST"];
	if (keys.some((k) => process.env[k])) return true;
	try {
		return readFileSync(`${DATA}/.env`, "utf8")
			.split("\n")
			.some((line) => keys.some((k) => new RegExp(`^\\s*(export\\s+)?${k}\\s*=\\s*\\S`).test(line)));
	} catch {
		return false;
	}
};

const checkImage = () => {
	const shipped = readdirSync("/app/migrations")
		.filter((f) => f.endsWith(".js"))
		.sort();
	if (JSON.stringify(shipped) !== JSON.stringify(PROD.migrations)) {
		throw new Refusal("this tool must run inside the NPMplus 2026-11-18-r1 image (its migration list differs)");
	}
};

/**
 * Compares sets, not the order of the ids: on an old installation the ids follow the dates the migrations
 * were applied, not the order of a fresh install.
 * @returns {"prod"|"dev"|"later"}  2026-11-18-r1, 2026-10-22-r1 dev build, develop ae6589f
 */
const detectState = (db) => {
	const applied = db.prepare("select name from migrations order by id").pluck().all();
	const set = new Set(applied);
	if (set.size !== applied.length) throw new Refusal("the migrations table contains the same migration twice");
	const known = new Set([...PROD.migrations, ...DEV_ONLY_MIGRATIONS, ...LATER_ONLY_MIGRATIONS]);
	const unknown = applied.filter((m) => !known.has(m));
	if (unknown.length) {
		throw new Refusal(
			`the database contains migrations this tool does not know, it was probably used with a develop build newer than ae6589f: ${unknown.join(", ")}`,
		);
	}
	const count = (list) => list.filter((m) => set.has(m)).length;
	const dev = count(DEV_ONLY_MIGRATIONS);
	const later = count(LATER_ONLY_MIGRATIONS);
	if (dev === 0 && later === 0) return "prod";
	if (dev !== DEV_ONLY_MIGRATIONS.length) {
		throw new Refusal(`only ${dev} of the ${DEV_ONLY_MIGRATIONS.length} migrations of the 2026-10-22-r1 dev build were applied, this state is not supported`);
	}
	if (later !== 0 && later !== LATER_ONLY_MIGRATIONS.length) {
		throw new Refusal(
			`only ${later} of the ${LATER_ONLY_MIGRATIONS.length} migrations of develop ae6589f were applied: this develop build is not supported, start develop ae6589f once (or tell the tool author)`,
		);
	}
	const removable = later ? LATER_REMOVED_MIGRATIONS : [];
	const missing = PROD.migrations.filter((m) => !set.has(m) && !removable.includes(m));
	if (missing.length) throw new Refusal(`prod migrations are missing from the database: ${missing.join(", ")}`);
	if (later && count(LATER_REMOVED_MIGRATIONS)) throw new Refusal("develop ae6589f should have removed 5 migration rows, they are still there");
	return later ? "later" : "dev";
};

const preflight = (db, state) => {
	const lock = db.prepare("select is_locked from migrations_lock").pluck().all();
	if (lock.some((l) => l)) throw new Refusal("the knex migration lock is held, is another NPMplus running on this /data ?");

	const reference = state === "later" ? LATER : DEV;
	const expected = Object.fromEntries([...TOUCHED_TABLES, "npmplus_location"].map((t) => [t, reference.schema[t]]));
	const problems = diffSchemas(describeSchema(db, Object.keys(expected)), expected);
	if (problems.length) {
		throw new Refusal(`the database schema is not the one of ${reference.label}:\n  ${problems.join("\n  ")}`);
	}

	if (state === "later") {
		// options of develop ae6589f without any 2026-11-18-r1 equivalent: approximating them would change the traffic
		const dollar = db
			.prepare("select distinct h.domain_names from npmplus_location l join proxy_host h on h.id = l.proxy_host_id where l.location_type = '$'")
			.pluck()
			.all();
		if (dollar.length) {
			throw new Refusal(`custom locations of type "$" do not exist in 2026-11-18-r1, change them first in the UI (hosts: ${dollar.join(" ")})`);
		}
		const v2 = db.prepare("select incoming_port from stream where npmplus_proxy_protocol_forwarding = 2").pluck().all();
		if (v2.length) {
			throw new Refusal(`PROXY protocol v2 forwarding does not exist in 2026-11-18-r1 (only v1), change these streams first in the UI (incoming ports: ${v2.join(" ")})`);
		}
		const modes = ["on_auto", "on_forced", "ram_only_auto", "ram_only_forced", "off_auto", "off_forced"];
		for (const table of ["proxy_host", "npmplus_location"]) {
			const odd = db.prepare(`select distinct npmplus_proxy_response_buffering from "${table}"`).pluck().all().filter((v) => !modes.includes(v));
			if (odd.length) throw new Refusal(`unknown response buffering value(s) in ${table}: ${odd.join(", ")}`);
		}
		const auth = ["global", "none", "anubis", "tinyauth", "oauth2proxy", "voidauth", "authelia", "authentik", "authentik-send-basic-auth"];
		const oddAuth = db.prepare("select distinct npmplus_auth_request from npmplus_location").pluck().all().filter((v) => !auth.includes(v));
		if (oddAuth.length) throw new Refusal(`unknown location auth request value(s): ${oddAuth.join(", ")}`);
	}

	const types = db.prepare("select distinct type from auth").pluck().all();
	const unknownTypes = types.filter((t) => t !== "password" && !FACTOR_TYPES.includes(t));
	if (unknownTypes.length) throw new Refusal(`unknown auth row types: ${unknownTypes.join(", ")}`);

	const orphans = db
		.prepare("select count(*) from npmplus_location where proxy_host_id not in (select id from proxy_host)")
		.pluck()
		.get();
	if (orphans) note(`${orphans} location(s) belonged to no proxy host and were dropped`);
};

/* -------------------------------------------------------------------------- */
/* database revert                                                            */
/* -------------------------------------------------------------------------- */

/**
 * Recreates a table with the exact definition of a reference (2026-11-18-r1 by default), with its secondary
 * indexes, keeping the AUTOINCREMENT counter
 */
const rebuildTable = (db, table, rows, map, reference = PROD) => {
	const seq = db.prepare("select seq from sqlite_sequence where name = ?").pluck().get(table);
	const columns = reference.schema[table].columns.map((c) => c.name);
	const old = `_npmplus_revert_old_${table}`;

	db.exec(`alter table "${table}" rename to "${old}"`);
	db.exec(reference.create[table]);
	const insert = db.prepare(
		`insert into "${table}" (${columns.map((c) => `"${c}"`).join(", ")}) values (${columns.map(() => "?").join(", ")})`,
	);
	for (const row of rows) {
		const out = map(row);
		for (const c of columns) {
			if (out[c] === undefined) throw new Error(`no value for ${table}.${c} (row ${JSON.stringify(row).slice(0, 200)})`);
		}
		insert.run(columns.map((c) => out[c]));
	}
	db.exec(`drop table "${old}"`);
	for (const index of reference.schema[table].indexes.filter((i) => i.origin === "c")) {
		const sql = reference.createIndexes[index.name];
		if (!sql) throw new Error(`no CREATE INDEX statement for ${index.name} in ${reference.label}`);
		db.exec(sql);
	}
	if (reference === PROD) rebuiltWithProd.add(table);

	if (seq !== undefined && seq !== null) {
		const current = db.prepare("select seq from sqlite_sequence where name = ?").pluck().get(table);
		if (current === undefined) db.prepare("insert into sqlite_sequence (name, seq) values (?, ?)").run(table, seq);
		else if (current < seq) db.prepare("update sqlite_sequence set seq = ? where name = ?").run(seq, table);
	}
};

/** meta of hosts and streams, as 2026-11-18-r1 stores it (dev moved these keys to columns) */
const hostMeta = (row) => {
	const meta = parseJson(row.meta, {}) ?? {};
	if (row.npmplus_mtls_certificate_id > 0) {
		meta.npmplus_mtls_certificate_id = row.npmplus_mtls_certificate_id;
		meta.npmplus_mtls_verify_client_optional = row.npmplus_mtls_verify_client_optional === 1;
	}
	if (row.npmplus_directory) meta.directory = row.npmplus_directory;
	meta.nginx_online = row.npmplus_nginx_online === 1;
	meta.nginx_err = row.npmplus_nginx_err === "" ? null : row.npmplus_nginx_err;
	return JSON.stringify(meta);
};

/**
 * develop ae6589f -> 2026-10-22-r1 dev build state (the rest is then done by revertDatabase)
 */
const revertLaterDevelop = (db) => {
	/* dates: 2026-11-18-r1 and the 2026-10-22-r1 dev build store local time, ae6589f converted everything to UTC.
	   SQLite uses the TZ of the container, which must be the one NPMplus runs with (the TZ env of the compose). */
	for (const [table, columns] of UTC_DATE_COLUMNS) {
		for (const c of columns) db.prepare(`update "${table}" set "${c}" = datetime("${c}", 'localtime') where "${c}" is not null`).run();
	}

	const buffering = (value) => (value === "off_auto" || value === "off_forced" ? 1 : 0);
	let forced = 0;
	let ramOnly = 0;
	const countBuffering = (value) => {
		if (value.endsWith("_forced")) forced++;
		if (value.startsWith("ram_only")) ramOnly++;
	};

	const hostAuth = new Map(db.prepare("select id, npmplus_auth_request from proxy_host").all().map((r) => [r.id, r.npmplus_auth_request]));
	rebuildTable(
		db,
		"proxy_host",
		db.prepare("select * from proxy_host order by id").all(),
		(row) => {
			countBuffering(row.npmplus_proxy_response_buffering);
			return {
				...row,
				npmplus_crowdsec_appsec: row.npmplus_disable_crowdsec_appsec,
				npmplus_proxy_request_buffering: row.npmplus_disable_proxy_request_buffering,
				npmplus_proxy_response_buffering: buffering(row.npmplus_proxy_response_buffering),
			};
		},
		DEV,
	);
	let inherited = 0;
	rebuildTable(
		db,
		"npmplus_location",
		db.prepare("select * from npmplus_location order by id").all(),
		(row) => {
			countBuffering(row.npmplus_proxy_response_buffering);
			let auth = row.npmplus_auth_request;
			if (auth === "global") {
				// what ae6589f does when it renders the config: the location uses the auth request of its host
				auth = hostAuth.get(row.proxy_host_id) ?? "none";
				inherited++;
			}
			return {
				...row,
				location_type: ["=", "^~", "~", "~*"].includes(row.location_type) ? `${row.location_type} ` : row.location_type,
				npmplus_auth_request: auth,
				npmplus_crowdsec_appsec: row.npmplus_disable_crowdsec_appsec,
				npmplus_proxy_request_buffering: row.npmplus_disable_proxy_request_buffering,
				npmplus_proxy_response_buffering: buffering(row.npmplus_proxy_response_buffering),
			};
		},
		DEV,
	);
	if (inherited) note(`${inherited} location(s) used the auth request "global" (= the host's), they now carry the host's value explicitly`);
	if (ramOnly) note(`${ramOnly} host(s)/location(s) used the response buffering "RAM only", which 2026-11-18-r1 does not have: buffering stays on`);
	if (forced) note(`${forced} host(s)/location(s) used a "forced" response buffering (ignoring X-Accel-Buffering), which 2026-11-18-r1 does not have`);

	rebuildTable(db, "certificate", db.prepare("select * from certificate order by id").all(), (row) => ({ ...row, npmplus_dns_challenge: row.npmplus_dns_provider ? 1 : 0 }), DEV);
	rebuildTable(db, "user", db.prepare('select * from "user" order by id').all(), (row) => ({ ...row, roles: row.npmplus_is_admin === 1 ? '["admin"]' : "[]" }), DEV);
	rebuildTable(db, "user_permission", db.prepare("select * from user_permission order by id").all(), (row) => row, PROD);

	/* migrations: forget the 9 later ones, give back the 5 prod rows ae6589f deleted */
	db.prepare(`delete from migrations where name in (${LATER_ONLY_MIGRATIONS.map(() => "?").join(", ")})`).run(...LATER_ONLY_MIGRATIONS);
	const rows = db.prepare("select id, name, batch, migration_time from migrations order by id").all();
	const firstDev = Math.min(...rows.filter((r) => DEV_ONLY_MIGRATIONS.includes(r.name)).map((r) => r.id));
	const used = new Set(rows.map((r) => r.id));
	const gaps = [];
	for (let id = 1; id < firstDev; id++) if (!used.has(id)) gaps.push(id);
	const names = [...LATER_REMOVED_MIGRATIONS].sort();
	const insert = db.prepare("insert into migrations (id, name, batch, migration_time) values (?, ?, ?, ?)");
	if (gaps.length === names.length) {
		// the deleted rows left these holes: same ids, batch and time of the row applied just before
		names.forEach((name, i) => {
			const before = rows.filter((r) => r.id < gaps[i]).at(-1) ?? rows[0];
			insert.run(gaps[i], name, before.batch, before.migration_time);
		});
	} else {
		const last = rows.filter((r) => r.id < firstDev).at(-1);
		for (const name of names) insert.run(null, name, last.batch, last.migration_time);
		note("the 5 migration rows deleted by develop ae6589f were added back after the others (their ids could not be found)");
	}

	const expected = Object.fromEntries([...TOUCHED_TABLES, "npmplus_location"].map((t) => [t, DEV.schema[t]]));
	const problems = diffSchemas(describeSchema(db, Object.keys(expected)), expected);
	if (problems.length) throw new Error(`develop ae6589f -> 2026-10-22-r1 dev build step did not give the expected schema, rolled back:\n  ${problems.join("\n  ")}`);
};

const revertDatabase = (db) => {
	const fileOps = { copies: [], deletes: [] };
	const validAccessLists = new Set(db.prepare("select id from access_list").pluck().all());
	const relations = db
		.prepare("select * from npmplus_proxy_host_access_list order by proxy_host_id, location_id, position, access_list_id")
		.all();
	const listIds = (hostId, locationId) => [
		...new Set(
			relations
				.filter((r) => r.proxy_host_id === hostId && r.location_id === locationId)
				.map((r) => r.access_list_id)
				.filter((id) => validAccessLists.has(id)),
		),
	];
	const locationsByHost = new Map();
	for (const location of db.prepare("select * from npmplus_location order by id").all()) {
		if (!locationsByHost.has(location.proxy_host_id)) locationsByHost.set(location.proxy_host_id, []);
		locationsByHost.get(location.proxy_host_id).push(location);
	}

	/* proxy hosts: locations back into the json column, access lists back into npmplus_access_list_ids */
	const newRelations = [];
	let emptiedCustom = 0;
	let bypassAuthRequest = 0;
	const proxyHosts = db.prepare("select * from proxy_host order by id").all();
	rebuildTable(db, "proxy_host", proxyHosts, (row) => {
		let type = row.npmplus_access_list_type;
		let ids = type === "custom" ? listIds(row.id, 0) : [];
		if (type === "custom" && ids.length === 0) {
			type = "public";
			emptiedCustom++;
		}
		if (row.npmplus_mtls_bypass_auth_request === 1) bypassAuthRequest++;

		const locations = (locationsByHost.get(row.id) ?? []).map((location, index) => {
			let locationType = location.npmplus_access_list_type;
			let locationIds = locationType === "custom" ? listIds(row.id, location.id) : [];
			if (locationType === "custom" && locationIds.length === 0) {
				locationType = "public";
				emptiedCustom++;
			}
			// same keys and order as a location saved by the 2026-11-18-r1 web UI
			return {
				npmplus_enabled: location.npmplus_enabled === 1,
				path: location.path,
				location_type: location.location_type,
				advanced_config: location.advanced_config,
				forward_scheme: location.forward_scheme,
				forward_host: location.forward_host,
				forward_port: location.forward_port > 0 ? location.forward_port : null,
				caching_enabled: false,
				block_exploits: false,
				allow_websocket_upgrade: true,
				npmplus_noindex: location.npmplus_noindex === 1,
				npmplus_crowdsec_appsec: location.npmplus_crowdsec_appsec === 1,
				npmplus_proxy_response_buffering: location.npmplus_proxy_response_buffering === 1,
				npmplus_proxy_request_buffering: location.npmplus_proxy_request_buffering === 1,
				// dev has no such options: false keeps the behaviour the dev build had
				npmplus_disable_uri_sanitisation: false,
				npmplus_spoof_host_header: false,
				npmplus_upstream_compression: location.npmplus_upstream_compression === 1,
				npmplus_fancyindex: location.npmplus_fancyindex === 1,
				npmplus_x_frame_options: location.npmplus_x_frame_options,
				npmplus_auth_request: location.npmplus_auth_request,
				npmplus_auth_request_upstream: location.npmplus_auth_request_upstream,
				id: index,
				npmplus_access_list_ids: locationIds,
				npmplus_access_list_type: locationType,
			};
		});

		// relation rows as 2026-11-18-r1 writes them: one row per (host, access list) used by the host or a location
		for (const id of new Set([...ids, ...locations.flatMap((l) => l.npmplus_access_list_ids)])) {
			newRelations.push({ proxy_host_id: row.id, access_list_id: id });
		}

		return {
			...row,
			forward_port: row.forward_port > 0 ? row.forward_port : null,
			locations: JSON.stringify(locations),
			npmplus_access_list_ids: JSON.stringify(ids),
			npmplus_access_list_type: type,
			// removed by dev, which always behaves as if both were off
			npmplus_disable_uri_sanitisation: 0,
			npmplus_spoof_host_header: 0,
			meta: hostMeta(row),
		};
	});
	rebuildTable(db, "npmplus_proxy_host_access_list", newRelations, (row) => row);
	db.exec("drop table npmplus_location");
	if (emptiedCustom) {
		note(`${emptiedCustom} host(s)/location(s) used "custom" access lists that no longer exist, they are now "public" (no access list), as they effectively were`);
	}
	if (bypassAuthRequest) {
		note(`${bypassAuthRequest} proxy host(s) used the dev-only option "mTLS bypasses auth request", 2026-11-18-r1 does not have it`);
	}

	/* other hosts and streams: meta columns back into meta */
	for (const table of ["redirection_host", "dead_host", "stream"]) {
		rebuildTable(db, table, db.prepare(`select * from "${table}" order by id`).all(), (row) => ({
			...row,
			meta: hostMeta(row),
		}));
	}

	/* certificates: certbot options back into meta, where setup.js and the renewal read them */
	rebuildTable(db, "certificate", db.prepare("select * from certificate order by id").all(), (row) => {
		const meta = parseJson(row.meta, {}) ?? {};
		if (row.npmplus_dns_challenge === 1) {
			meta.dns_challenge = true;
			meta.dns_provider = row.npmplus_dns_provider;
			meta.dns_provider_credentials = row.npmplus_dns_provider_credentials;
			if (row.npmplus_propagation_seconds > 0) meta.propagation_seconds = row.npmplus_propagation_seconds;
		}
		if (row.npmplus_reuse_key === 1) meta.reuse_key = true;
		return { ...row, meta: JSON.stringify(meta) };
	});

	/* access lists: only the column default changed */
	rebuildTable(db, "access_list", db.prepare("select * from access_list order by id").all(), (row) => row);

	/* users: nickname (emptied by dev) and avatars (stored differently by dev) */
	const gravatarExt = { png: "png", jpg: "jpeg", gif: "gif" };
	let nicknames = 0;
	rebuildTable(db, "user", db.prepare('select * from "user" order by id').all(), (row) => {
		let { nickname, avatar } = row;
		if (!nickname) {
			nickname = (row.name.trim().split(/\s+/)[0] || row.email.split("@")[0]).slice(0, 30);
			nicknames++;
		}
		const dev = /^\/images\/(gravatar|avatar)\/(\d+)\.(png|jpg|gif|webp)(\?.*)?$/.exec(avatar ?? "");
		if (dev) {
			const [, kind, id, ext] = dev;
			const source = `${DATA}/npmplus/${kind}/${id}.${ext}`;
			if (kind === "gravatar" && gravatarExt[ext] && existsSync(source)) {
				// 2026-11-18-r1 names the same gravatar picture after the sha256 of the email address
				const hash = createHash("sha256").update(row.email.trim().toLowerCase()).digest("hex");
				fileOps.copies.push({ from: source, to: `${DATA}/npmplus/gravatar/${hash}.${gravatarExt[ext]}` });
				avatar = `/images/gravatar/${hash}.${gravatarExt[ext]}`;
			} else {
				if (kind === "avatar") note(`the avatar uploaded under dev by ${row.email} is not supported by 2026-11-18-r1, the default picture is used`);
				avatar = "/images/default-avatar.jpg";
			}
		}
		return { ...row, nickname, avatar };
	});
	if (nicknames) note(`${nicknames} user nickname(s) had been emptied by dev, they were set from the user's name (editable in the UI)`);

	/* auth: second factors back into the meta of the password row */
	db.exec("drop index if exists auth_user_id_type_index");
	const authRows = db.prepare("select * from auth order by id").all();
	for (const userId of new Set(authRows.filter((r) => FACTOR_TYPES.includes(r.type)).map((r) => r.user_id))) {
		const rows = authRows.filter((r) => r.user_id === userId);
		const email = db.prepare('select email from "user" where id = ?').pluck().get(userId) ?? `user #${userId}`;
		const password = rows.find((r) => r.type === "password");
		const totp = rows.filter((r) => r.type === "totp").at(-1);
		const codes = rows.filter((r) => r.type === "backup_code");
		const keptCodes = codes.filter((r) => r.secret.startsWith("$2")).map((r) => r.secret);
		if (rows.some((r) => r.type === "totp_pending")) note(`${email}: an unfinished TOTP setup was dropped`);
		if (!totp) {
			if (codes.length) note(`${email}: ${codes.length} backup code(s) without TOTP were dropped`);
			continue;
		}
		if (!password) {
			note(`${email}: TOTP was enabled without a password login, 2026-11-18-r1 cannot store that, TOTP was dropped`);
			continue;
		}
		const meta = parseJson(password.meta, {}) ?? {};
		meta.totp_secret = totp.secret;
		meta.totp_enabled = true;
		meta.totp_enabled_at = sqliteToIso(totp.modified_on);
		meta.backup_codes = keptCodes;
		db.prepare("update auth set meta = ? where id = ?").run(JSON.stringify(meta), password.id);
		if (keptCodes.length !== codes.length) {
			note(`${email}: ${codes.length - keptCodes.length} backup code(s) generated under dev cannot be checked by 2026-11-18-r1 and were dropped, generate new ones in the UI (TOTP itself is kept)`);
		}
	}
	db.prepare(`delete from auth where type in (${FACTOR_TYPES.map(() => "?").join(", ")})`).run(...FACTOR_TYPES);

	/* migrations: forget the dev ones, as if they never ran */
	db.prepare(`delete from migrations where name in (${DEV_ONLY_MIGRATIONS.map(() => "?").join(", ")})`).run(...DEV_ONLY_MIGRATIONS);
	db.prepare("update sqlite_sequence set seq = (select coalesce(max(id), 0) from migrations) where name = 'migrations'").run();

	/* AUTOINCREMENT counters: dev rebuilt some tables after hard-deleting rows, which lowered their counter.
	   2026-11-18-r1 never reuses an id (files such as /data/access/<id> or npm-<id> may still exist),
	   so the counter is raised to the highest id the audit log ever mentioned. */
	const auditTypes = {
		access_list: "access-list",
		certificate: "certificate",
		dead_host: "dead-host",
		proxy_host: "proxy-host",
		redirection_host: "redirection-host",
		stream: "stream",
		user: "user",
	};
	for (const [table, type] of Object.entries(auditTypes)) {
		const highest = db.prepare("select max(object_id) from audit_log where object_type = ?").pluck().get(type) ?? 0;
		const seq = db.prepare("select seq from sqlite_sequence where name = ?").pluck().get(table);
		if (seq === undefined && highest > 0) db.prepare("insert into sqlite_sequence (name, seq) values (?, ?)").run(table, highest);
		else if (seq !== undefined && highest > seq) db.prepare("update sqlite_sequence set seq = ? where name = ?").run(highest, table);
	}

	/* final check, still inside the transaction: anything unexpected rolls everything back */
	const expected = Object.fromEntries(TOUCHED_TABLES.map((t) => [t, PROD.schema[t]]));
	const problems = diffSchemas(describeSchema(db, TOUCHED_TABLES), expected);
	const sql = createStatements(db, [...rebuiltWithProd]);
	for (const t of rebuiltWithProd) if (sql[t] !== PROD.create[t]) problems.push(`table ${t}: CREATE statement differs`);
	for (const t of rebuiltWithProd) {
		for (const { name, origin } of PROD.schema[t].indexes) {
			if (origin !== "c") continue;
			const actual = db.prepare("select sql from sqlite_master where type = 'index' and name = ?").pluck().get(name);
			if (actual !== PROD.createIndexes[name]) problems.push(`index ${name}: CREATE statement differs`);
		}
	}
	if (db.prepare("select count(*) from sqlite_master where name = 'npmplus_location'").pluck().get()) problems.push("npmplus_location still exists");
	const applied = db.prepare("select name from migrations order by id").pluck().all();
	if (applied.length !== PROD.migrations.length || PROD.migrations.some((m) => !applied.includes(m))) {
		problems.push("migrations table differs from 2026-11-18-r1");
	}
	const integrity = db.pragma("integrity_check", { simple: true });
	if (integrity !== "ok") problems.push(`integrity check: ${integrity}`);
	if (problems.length) throw new Error(`result differs from 2026-11-18-r1, rolled back:\n  ${problems.join("\n  ")}`);

	return fileOps;
};

/* -------------------------------------------------------------------------- */
/* files                                                                      */
/* -------------------------------------------------------------------------- */

const listDir = (dir) => {
	try {
		return readdirSync(dir, { withFileTypes: true });
	} catch {
		return [];
	}
};
const walk = (dir) =>
	listDir(dir).flatMap((e) => (e.isDirectory() ? walk(path.join(dir, e.name)) : [path.join(dir, e.name)]));

/** files written by the dev build that 2026-11-18-r1 neither writes nor reads */
const devFiles = () => {
	const files = [
		`${DATA}/npmplus/keys-ec.json`, // dev JWT keys, 2026-11-18-r1 creates its own keys.json
		`${DATA}/npmplus/keys-ed25519.json`, // same, develop ae6589f
		`${DATA}/nginx/default.conf`, // develop ae6589f, 2026-11-18-r1 writes them in /usr/local/nginx/conf/conf.d
		`${DATA}/nginx/ip_ranges.conf`,
		`${DATA}/npmplus/env.sha512sum`, // removing it makes 2026-11-18-r1 regenerate every nginx config
		`${DATA}/tls/ech/config-ids.json`,
		`${DATA}/tls/ech/config-ids.json.tmp`,
		`${DATA}/tls/ech/nginx.conf`,
	].filter((f) => existsSync(f));
	for (const e of listDir(`${DATA}/tls/custom`)) {
		const dir = `${DATA}/tls/custom/${e.name}`;
		if (!e.isDirectory() || !/^npm-\d+$/.test(e.name) || !existsSync(`${dir}/fullchain.pem`)) continue;
		for (const f of ["cert.pem", "chain.pem"]) if (existsSync(`${dir}/${f}`)) files.push(`${dir}/${f}`);
	}
	for (const e of listDir(`${DATA}/npmplus/gravatar`)) {
		if (e.isFile() && /^\d+\.(png|jpg|gif|webp)$/.test(e.name)) files.push(`${DATA}/npmplus/gravatar/${e.name}`);
	}
	if (existsSync(`${DATA}/npmplus/avatar`)) files.push(`${DATA}/npmplus/avatar`);
	files.push(...walk(`${DATA}/nginx`).filter((f) => f.endsWith(".conf.err")));
	return files;
};

const backup = async (db, fileOps, files) => {
	const stamp = new Date().toISOString().replace(/[-:]/g, "").replace(/\..*/, "");
	const dir = `${DATA}/npmplus-revert-backup-${stamp}`;
	mkdirSync(`${dir}/files`, { recursive: true, mode: 0o700 });
	await db.backup(`${dir}/database.sqlite`);
	for (const f of [...files, ...fileOps.copies.map((c) => c.to).filter((f) => existsSync(f))]) {
		cpSync(f, `${dir}/files/${path.relative(DATA, f)}`, { recursive: true, preserveTimestamps: true });
	}
	writeFileSync(
		`${dir}/README.txt`,
		[
			"Backup made by npmplus-revert before reverting the 2026-10-22-r1 dev build to 2026-11-18-r1.",
			"database.sqlite: the database as it was (dev state). files/: every file the revert removed or replaced.",
			"To undo the revert: stop NPMplus, copy database.sqlite to npmplus/database.sqlite (delete database.sqlite-wal/-shm),",
			"copy files/* back into the data folder, and start the 2026-10-22-r1 dev image again.",
			"This folder contains secrets (password hashes, DNS credentials): delete it once 2026-11-18-r1 works.",
			"",
		].join("\n"),
	);
	return dir;
};

const applyFiles = (fileOps, files) => {
	for (const { from, to } of fileOps.copies) if (existsSync(from) && !existsSync(to)) copyFileSync(from, to);
	for (const f of files) rmSync(f, { recursive: true, force: true });
	rmSync(PENDING, { force: true });
};

/* -------------------------------------------------------------------------- */
/* main                                                                       */
/* -------------------------------------------------------------------------- */

const reportPasswords = (db) => {
	const rows = db
		.prepare('select u.email, a.secret from auth a join "user" u on u.id = a.user_id where a.type = ? and u.is_deleted = 0')
		.all("password")
		.filter((r) => isDevArgon2(r.secret));
	if (rows.length === 0) {
		log("all passwords use the 2026-11-18-r1 format: you can now switch to the official image docker.io/zoeyvid/npmplus:2026-11-18-r1 (or :latest).");
		return;
	}
	log(`${rows.length} account(s) still have a password stored in the dev format, the official 2026-11-18-r1 image would refuse them:`);
	for (const r of rows) log(`  - ${r.email}`);
	log("Log in once with each of them while this transitional image runs (the password is then stored in the 2026-11-18-r1 format),");
	log("or reset it with: docker exec <container> password-reset.js <email> <password>. Then switch to the official image.");
};


/** runs the database revert on an open database, in one transaction */
const revertOn = (db, state) => {
	rebuiltWithProd.clear();
	db.pragma("foreign_keys = OFF");
	db.pragma("legacy_alter_table = ON");
	const fileOps = db
		.transaction(() => {
			if (state === "later") revertLaterDevelop(db);
			return revertDatabase(db);
		})
		.immediate();
	db.pragma("legacy_alter_table = OFF");
	return fileOps;
};

const reportUntouched = (db) => {
	const untouched = Object.keys(PROD.schema).filter((t) => !TOUCHED_TABLES.includes(t));
	const expected = Object.fromEntries(untouched.map((t) => [t, PROD.schema[t]]));
	for (const p of diffSchemas(describeSchema(db, untouched), expected)) {
		log(`note: a table the revert does not touch differs from a fresh 2026-11-18-r1 install (it already did before the dev build): ${p}`);
	}
};

const run = async () => {
	log(`NPMplus 2026-10-22-r1 (dev build) -> 2026-11-18-r1 revert${DRY_RUN ? " - DRY RUN: nothing in /data will be changed" : ""}`);
	if (usesExternalDatabase()) throw new Refusal("MySQL/MariaDB/PostgreSQL databases are not supported by this tool, only SQLite");
	if (!existsSync(DB_FILE)) {
		log(`no ${DB_FILE}, nothing to revert`);
		return;
	}
	checkImage();

	// a dry run never opens the real database: SQLite would create its -wal/-shm files next to it
	let source = DB_FILE;
	if (DRY_RUN) {
		source = "/tmp/npmplus-revert-dry-run-source.sqlite";
		for (const suffix of ["", "-wal"]) {
			rmSync(`${source}${suffix}`, { force: true });
			if (existsSync(`${DB_FILE}${suffix}`)) copyFileSync(`${DB_FILE}${suffix}`, `${source}${suffix}`);
		}
	}
	const db = new Database(source, { fileMustExist: true, readonly: DRY_RUN });
	try {
		const state = detectState(db);
		if (state === "prod") {
			if (existsSync(PENDING) && !DRY_RUN) {
				const { copies, files } = JSON.parse(readFileSync(PENDING, "utf8"));
				applyFiles({ copies }, files);
				log("finished the file step of an interrupted revert");
			} else {
				log("the database is already in the 2026-11-18-r1 state, nothing to revert");
			}
			reportPasswords(db);
			return;
		}
		if (existsSync(PENDING) && !DRY_RUN) {
			log("a previous revert stopped before its commit, starting again");
			rmSync(PENDING, { force: true });
		}
		preflight(db, state);
		if (state === "later") {
			log("develop ae6589f state detected and verified (2026-10-22-r1 dev build, then :develop up to 2026-11-20)");
			log(`dates will be converted back from UTC to local time with TZ=${process.env.TZ || "(unset, so UTC)"}: it must be the TZ NPMplus runs with`);
		} else {
			log("2026-10-22-r1 dev build state detected and verified");
		}

		// 1. always simulate on a copy first: proves the revert succeeds and lists every file that will change
		const copy = "/tmp/npmplus-revert-simulation.sqlite";
		rmSync(copy, { force: true });
		await db.backup(copy);
		const simulated = new Database(copy);
		const plannedOps = revertOn(simulated, state);
		const files = devFiles();
		log("simulation on a copy of the database succeeded");

		if (DRY_RUN) {
			reportUntouched(simulated);
			for (const c of plannedOps.copies) log(`would copy ${path.relative(DATA, c.from)} -> ${path.relative(DATA, c.to)}`);
			for (const f of files) log(`would remove ${path.relative(DATA, f)}`);
			for (const n of notes) log(`note: ${n}`);
			reportPasswords(simulated);
			simulated.close();
			rmSync(copy, { force: true });
			return;
		}
		simulated.close();
		rmSync(copy, { force: true });
		notes.length = 0;

		// 2. backup of the database and of every file that will be removed or replaced
		const backupDir = await backup(db, plannedOps, files);
		log(`backup written to ${backupDir}`);

		// 3. the real revert, in one transaction that is only committed if the result matches 2026-11-18-r1
		writeFileSync(PENDING, JSON.stringify({ copies: plannedOps.copies, files }));
		const fileOps = revertOn(db, state);
		committed = true;
		db.pragma("wal_checkpoint(TRUNCATE)");
		log("database reverted and verified against the 2026-11-18-r1 schema");

		// 4. files, only after the commit
		applyFiles(fileOps, files);
		for (const c of fileOps.copies) log(`copied ${path.relative(DATA, c.from)} -> ${path.relative(DATA, c.to)}`);
		for (const f of files) log(`removed ${path.relative(DATA, f)}`);

		reportUntouched(db);
		for (const n of notes) log(`note: ${n}`);
		reportPasswords(db);
		log(`done. Once 2026-11-18-r1 works, delete ${backupDir} (it contains secrets).`);
	} finally {
		db.close();
	}
};

try {
	await run();
} catch (err) {
	if (err instanceof Refusal) {
		log(`REFUSED: ${err.message}`);
		log("nothing was changed");
	} else {
		log(`FAILED: ${err.stack || err.message}`);
		if (committed) {
			log("the database WAS reverted, but the file step did not finish: start the container again, it will finish it");
		} else {
			if (!DRY_RUN) rmSync(PENDING, { force: true });
			log("the database transaction was rolled back and no file was changed (files are only changed after a successful commit)");
		}
	}
	process.exit(1);
}
