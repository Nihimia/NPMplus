// Dumps an NPMplus sqlite database in a normalised, diffable form.
// usage (inside an npmplus image): node dump-db.cjs /data/npmplus/database.sqlite schema|sql|data|all
const D = require("/app/node_modules/better-sqlite3");
const [file, mode = "all"] = process.argv.slice(2);
const db = new D(file, { readonly: true, fileMustExist: true });
if (mode === "sql") {
	for (const r of db.prepare("select type, name, sql from sqlite_master where name not like 'sqlite_%' order by name").all())
		console.log(`${r.type} ${r.name}: ${r.sql}`);
	process.exit(0);
}
const out = [];
const tables = db
	.prepare("select name, sql from sqlite_master where type='table' and name not like 'sqlite_%' order by name")
	.all();

if (mode === "schema" || mode === "all") {
	for (const { name } of tables) {
		out.push(`TABLE ${name}`);
		for (const c of db.prepare(`pragma table_info("${name}")`).all())
			out.push(`  col ${c.name} type=${c.type} notnull=${c.notnull} default=${c.dflt_value} pk=${c.pk}`);
		for (const fk of db.prepare(`pragma foreign_key_list("${name}")`).all())
			out.push(`  fk ${fk.from} -> ${fk.table}.${fk.to} on_delete=${fk.on_delete}`);
		const idx = db.prepare(`pragma index_list("${name}")`).all().sort((a, b) => a.name.localeCompare(b.name));
		for (const i of idx) {
			const cols = db.prepare(`pragma index_info("${i.name}")`).all().map((c) => c.name);
			out.push(`  index ${i.origin === "pk" ? "(pk)" : i.name} unique=${i.unique} origin=${i.origin} cols=${cols.join(",")}`);
		}
	}
}
if (mode === "data" || mode === "all") {
	for (const { name } of tables) {
		const cols = db.prepare(`pragma table_info("${name}")`).all().map((c) => c.name);
		const order = (cols.includes("id") ? ["id"] : cols).map((c) => `"${c}"`).join(",");
		out.push(`DATA ${name}`);
		for (const row of db.prepare(`select * from "${name}" order by ${order}`).all()) {
			const sorted = Object.fromEntries(Object.keys(row).sort().map((k) => [k, row[k]]));
			out.push(`  ${JSON.stringify(sorted)}`);
		}
	}
}
console.log(out.join("\n"));
