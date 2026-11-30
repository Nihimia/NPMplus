// Normalised description of an SQLite schema, used to compare a database with
// the reference schemas stored in ./reference.
import { createRequire } from "node:module";

const require = createRequire("/app/package.json");
export const Database = require("better-sqlite3");

/**
 * @param   {import("better-sqlite3").Database} db
 * @param   {string[]} [only]  restrict the description to these tables
 * @returns {Record<string, {columns: object[], indexes: object[], foreignKeys: object[]}>}
 */
export const describeSchema = (db, only) => {
	const tables = db
		.prepare("select name from sqlite_master where type = 'table' and name not like 'sqlite_%' order by name")
		.pluck()
		.all()
		.filter((name) => !only || only.includes(name));

	const schema = {};
	for (const name of tables) {
		const columns = db
			.prepare(`pragma table_info("${name}")`)
			.all()
			.map(({ name: column, type, notnull, dflt_value, pk }) => ({ name: column, type, notnull, dflt_value, pk }));
		const indexes = db
			.prepare(`pragma index_list("${name}")`)
			.all()
			.map((index) => ({
				name: index.origin === "pk" ? "(primary key)" : index.name,
				unique: index.unique,
				origin: index.origin,
				columns: db
					.prepare(`pragma index_info("${index.name}")`)
					.all()
					.map((c) => c.name),
			}))
			.sort((a, b) => a.name.localeCompare(b.name));
		const foreignKeys = db
			.prepare(`pragma foreign_key_list("${name}")`)
			.all()
			.map(({ from, table, to, on_update, on_delete }) => ({ from, table, to, on_update, on_delete }));
		schema[name] = { columns, indexes, foreignKeys };
	}
	return schema;
};

/**
 * The CREATE statements of the given tables, exactly as SQLite stores them
 */
export const createStatements = (db, tables) =>
	Object.fromEntries(
		tables.map((name) => [
			name,
			db.prepare("select sql from sqlite_master where type = 'table' and name = ?").pluck().get(name),
		]),
	);

/**
 * Lists the differences between two schema descriptions, as readable lines
 * Columns whose reference default is "*" accept any default (it depends on the install date).
 */
export const diffSchemas = (actual, expected) => {
	const problems = [];
	for (const table of new Set([...Object.keys(expected), ...Object.keys(actual)])) {
		const a = actual[table];
		const e = expected[table];
		if (!a) {
			problems.push(`table ${table} is missing`);
			continue;
		}
		if (!e) {
			problems.push(`table ${table} is unexpected`);
			continue;
		}
		const normalise = (columns, reference) =>
			columns.map((c, i) =>
				JSON.stringify(reference[i]?.name === c.name && reference[i]?.dflt_value === "*" ? { ...c, dflt_value: "*" } : c),
			);
		const ac = normalise(a.columns, e.columns);
		const ec = e.columns.map((c) => JSON.stringify(c));
		if (JSON.stringify(ac) !== JSON.stringify(ec)) {
			problems.push(`table ${table}: columns differ\n    actual:   ${ac.join("\n              ")}\n    expected: ${ec.join("\n              ")}`);
		}
		if (JSON.stringify(a.indexes) !== JSON.stringify(e.indexes)) {
			problems.push(`table ${table}: indexes differ: ${JSON.stringify(a.indexes)} != ${JSON.stringify(e.indexes)}`);
		}
		if (JSON.stringify(a.foreignKeys) !== JSON.stringify(e.foreignKeys)) {
			problems.push(`table ${table}: foreign keys differ: ${JSON.stringify(a.foreignKeys)} != ${JSON.stringify(e.foreignKeys)}`);
		}
	}
	return problems;
};
