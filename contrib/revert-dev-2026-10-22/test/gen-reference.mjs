// Generates a reference file from a database created by an NPMplus image.
// Run it inside that image, so that /app/migrations is the image's own list:
//   node gen-reference.mjs <database.sqlite> <output.json> <label>
import { readdirSync, writeFileSync } from "node:fs";
import { createStatements, Database, describeSchema } from "../revert/schema.mjs";

const [file, output, label] = process.argv.slice(2);
const db = new Database(file, { readonly: true, fileMustExist: true });
const schema = describeSchema(db);

// this default is the timestamp of the moment the dev migration ran, so it differs on every install
const token = schema.user?.columns.find((c) => c.name === "npmplus_token_valid_after");
if (token) token.dflt_value = "*";

const reference = {
	label,
	version: JSON.parse(await import("node:fs").then((fs) => fs.readFileSync("/app/package.json", "utf8"))).version,
	migrations: readdirSync("/app/migrations")
		.filter((f) => f.endsWith(".js"))
		.sort(),
	appliedMigrations: db.prepare("select name from migrations order by id").pluck().all(),
	schema,
	create: createStatements(db, Object.keys(schema)),
	createIndexes: Object.fromEntries(
		db.prepare("select name, sql from sqlite_master where type = 'index' and sql is not null order by name").all().map((r) => [r.name, r.sql]),
	),
};
writeFileSync(output, `${JSON.stringify(reference, null, "\t")}\n`);
console.log(`${output}: ${Object.keys(schema).length} tables, ${reference.migrations.length} migrations (${reference.version})`);
