# Changing the live journal database

Follow this order for any change to the live database. **Every step that
touches the live database needs the owner's yes each time**, the read-only ones
included.

The watch keeps its own copy of the journal. Save that copy before you change
anything on the server (see [The watch's own copy](#the-watchs-own-copy)).

## What you need

- Postgres 16 or newer, for `pg_dump`, `pg_restore`, `initdb` and `psql`. They
  must be at least as new as the server. On a Mac, `brew install postgresql@16`
  leaves them off your `PATH`, so set `PG_BIN` to
  `$(brew --prefix postgresql@16)/bin`.
- The database's address in `DATABASE_URL`, set for one command only and never
  typed into a command, a chat or an issue. The Railway CLI can pass it on
  without showing it:

  ```bash
  railway run --service Postgres \
      bash -c 'DATABASE_URL="$DATABASE_PUBLIC_URL" ./scripts/journal-db.sh count'
  ```

`scripts/journal-db.sh` never writes to that database and never prints its
address, a password or a row. Unless the database is on your own machine, it
connects only when the connection is encrypted.

## The order

1. **Count.** `./scripts/journal-db.sh count` prints how many rows the journal
   table holds and the first and last date for each number. The three rows that
   ship with the server are marked as samples.
2. **Back up.** `./scripts/journal-db.sh backup journal-YYYY-MM-DD.dump` writes a
   file that only you can read. It never replaces an existing file. Keep the
   file out of the repository: it holds people's entries.
3. **Verify.** `./scripts/journal-db.sh verify journal-YYYY-MM-DD.dump` restores
   the file into a temporary database on your own machine and compares every
   table with the live one. Go on only when the last line says
   `OK: the backup restores and matches`. An entry logged after the backup shows
   as `NO MATCH`, so make a new backup and verify that one. Verify compares
   tables and their rows, not column names, indexes, views or
   counters.
4. **Rehearse.** Restore the backup into an empty local database, start the new
   version of the server against it, and check that the old rows are unchanged.
5. **Ask.** Show the owner the counts, the verify result and the rehearsal, and
   wait for a yes to the change itself.
6. **Change, then count again.** The journal table's rows must be the same as in
   step 1.

## Rehearsing on a copy

```bash
createdb journal_rehearsal
pg_restore --exit-on-error --no-owner --no-acl \
    --dbname=journal_rehearsal journal-YYYY-MM-DD.dump
DATABASE_URL=postgresql://localhost/journal_rehearsal uvicorn backend.app:app --port 8001
```

Delete the copy with `dropdb journal_rehearsal` when you are done.

## Going back

Changes to this database only ever add tables or columns, so going back means
deploying the previous version of the server. Restore from the backup only if
rows were lost, only into an empty database, and only on the owner's yes.

A device may hold changes that a backup doesn't. So before the server starts on a
restored database that has a `journal_account` table, give every journal a new
ID. Each device is then told to read its journal again (see
[after a restore](journal-sync.md#after-a-restore-409)):

```sql
UPDATE journal_account SET journal_id = gen_random_uuid(), restored_at = now();
```

**A backup still holds journals that people erased after it was made.** Before
replacing a database that can still be read, list its accounts, and remove from
the restored copy every account that is not on the list:

```sql
SELECT id FROM journal_account;
```

Delete every backup within 30 days, so that erased means erased.

## The watch's own copy

In Xcode, open **Window > Devices and Simulators**, choose the watch, select
WavelengthWatch under **Installed Apps**, and choose **Download Container** from
the menu below the list. Do this before installing a new build, and never
delete the app from the watch first.
