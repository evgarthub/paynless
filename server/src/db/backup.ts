import { Database } from "bun:sqlite";
import { copyFileSync, existsSync, mkdirSync, statSync } from "node:fs";
import { basename, dirname, join } from "node:path";

const DB_PATH = process.env.DB_PATH || "./data/paynless.db";
const BACKUP_DIR = process.env.BACKUP_DIR || join(dirname(DB_PATH), "backup");

// Usage: bun run src/db/backup.ts [filename]
// Writes a consistent snapshot of the SQLite database into <backup dir>.
// Used by deploy.sh (pre-deploy snapshot) and rollback.sh (pre-rollback snapshot).

function timestamp(): string {
  const d = new Date();
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}${pad(d.getMonth() + 1)}${pad(d.getDate())}-${pad(d.getHours())}${pad(d.getMinutes())}${pad(d.getSeconds())}`;
}

if (!existsSync(DB_PATH)) {
  console.error(`Backup failed: database not found at ${DB_PATH}`);
  process.exit(1);
}

const name = basename(process.argv[2] || `paynless-${timestamp()}.db`);
mkdirSync(BACKUP_DIR, { recursive: true });

const sqlite = new Database(DB_PATH);
// Flush the WAL into the main database file so the copy below is complete.
sqlite.exec("PRAGMA wal_checkpoint(TRUNCATE)");

const dest = join(BACKUP_DIR, name);
copyFileSync(DB_PATH, dest);
sqlite.close();

const size = statSync(dest).size;
if (size === 0) {
  console.error(`Backup failed: produced empty file at ${dest}`);
  process.exit(1);
}

console.log(`Backup written: ${dest} (${size} bytes)`);
