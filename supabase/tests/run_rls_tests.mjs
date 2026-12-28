#!/usr/bin/env node
/**
 * Runs the TacticLog SQL migrations and the RLS integration suite against an
 * in-process PostgreSQL (PGlite). No Docker or Supabase stack required.
 *
 *   cd supabase/tests && npm ci && npm test
 *
 * psql is not bundled with PGlite, so .sql files are split on top-level
 * semicolons with the same awareness psql has: dollar-quoted bodies and
 * comments are never treated as statement boundaries.
 */
import { PGlite } from "@electric-sql/pglite";
import { readdirSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, "..");

function splitStatements(sql) {
  // Drop psql meta-commands (e.g. \set ON_ERROR_STOP) which plain engines
  // and PGlite do not understand.
  sql = sql.split("\n").filter((l) => !l.trimStart().startsWith("\\")).join("\n");
  const statements = [];
  let current = "";
  let dollarTag = null;
  let line = "",
    block = false,
    quote = null;

  const atStatementEnd = () =>
    !dollarTag && !line && !block && quote === null;

  for (let i = 0; i < sql.length; i++) {
    const ch = sql[i];
    const next = sql[i + 1];

    if (dollarTag) {
      current += ch;
      if (ch === "$") {
        const end = sql.indexOf(dollarTag, i);
        if (end !== -1 && sql.slice(i, end + dollarTag.length) === dollarTag) {
          current += sql.slice(i + 1, end + dollarTag.length);
          i = end + dollarTag.length - 1;
          dollarTag = null;
        }
      }
      continue;
    }
    if (block) {
      current += ch;
      if (ch === "*" && next === "/") {
        current += next;
        i++;
        block = false;
      }
      continue;
    }
    if (line) {
      current += ch;
      if (ch === "\n") line = "";
      continue;
    }
    if (quote) {
      current += ch;
      if (ch === quote) {
        if (next === quote) {
          current += next;
          i++;
        } else quote = null;
      }
      continue;
    }

    if (ch === "-" && next === "-") {
      line = true;
      current += ch;
      continue;
    }
    if (ch === "/" && next === "*") {
      block = true;
      current += ch;
      continue;
    }
    if (ch === "'" || ch === '"') {
      quote = ch;
      current += ch;
      continue;
    }
    if (ch === "$") {
      const tag = /^\$[A-Za-z_0-9]*\$/.exec(sql.slice(i));
      if (tag) {
        dollarTag = tag[0];
        current += dollarTag;
        i += dollarTag.length - 1;
        continue;
      }
    }
    if (ch === ";" && atStatementEnd()) {
      statements.push(current);
      current = "";
      continue;
    }
    current += ch;
  }
  if (current.trim()) statements.push(current);
  return statements.filter((s) => s.trim().length > 0);
}

async function runFile(db, label, path) {
  const sql = readFileSync(path, "utf8");
  const statements = splitStatements(sql);
  for (let i = 0; i < statements.length; i++) {
    try {
      await db.exec(statements[i]);
    } catch (err) {
      console.error(`\nFAIL in ${label}, statement ${i + 1}:\n`);
      console.error(statements[i].slice(0, 600));
      console.error(`\n${err.message ?? err}`);
      process.exit(1);
    }
  }
  console.log(`ran ${label} (${statements.length} statements)`);
}

const db = new PGlite();
// Supabase-managed objects are provided by the bootstrap on plain engines.
await runFile(db, "bootstrap_local_auth.sql", join(root, "tests/database/bootstrap_local_auth.sql"));

const migrations = readdirSync(join(root, "migrations"))
  .filter((f) => f.endsWith(".sql"))
  .sort();
if (!migrations.length) {
  console.error("no migrations found");
  process.exit(1);
}
for (const f of migrations) {
  await runFile(db, `migrations/${f}`, join(root, "migrations", f));
}

console.log("\n--- rls_isolation.sql ---");
let suiteError = null;
const suites = ["rls_isolation.sql", "provider_infra.sql", "sync_revisions.sql"];
for (const suite of suites) {
  try {
    await runFile(db, `tests/database/${suite}`, join(root, "tests/database", suite));
  } catch (err) {
    suiteError = err;
    break;
  }
}

// Assertions were recorded in tests.log (see the suite header).
const { rows } = await db.query("select message from tests.log order by seq");
for (const r of rows) console.log(r.message);

if (suiteError) {
  console.error(`\nSUITE ABORTED: ${suiteError.message ?? suiteError}`);
  process.exit(1);
}
const failed = rows.filter((r) => r.message.startsWith("TEST FAILED"));
if (failed.length) {
  console.error(`\n${failed.length} assertion(s) failed`);
  process.exit(1);
}
console.log(`\nRESULT: ALL DATABASE TESTS PASSED (${rows.length} assertions)`);
await db.close();
