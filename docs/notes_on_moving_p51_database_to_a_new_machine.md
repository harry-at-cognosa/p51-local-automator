# Notes on moving the p51 database to a new machine

Written 2026-12-03 from the M1 instance (`~/p51-local-automator`). At that date the database
was 10 MB on PostgreSQL 17.6 (Postgres.app), with no extensions beyond `plpgsql`, at Alembic
revision `c2a8e4f9b3d1`, holding 130 workflow runs.

## Status of the other machines

- M4 (macOS user `harry`): already has its own local database and a working instance. No clone needed.
- M2 (macOS user `harryAtMac`): no clone made and none required at present. The notes below
  apply if that changes.

## The transfer itself

The database is small and self-contained, so a custom-format dump and restore is sufficient.

```bash
# source machine
pg_dump -Fc -d p51_automator -f p51_automator.dump

# target machine
createdb p51_automator
pg_restore --no-owner -d p51_automator p51_automator.dump
```

`--no-owner` matters when the macOS user differs between machines. The source database is
owned by the role `harry`; on a machine whose user is `harryAtMac` that role does not exist,
and a restore without the flag fails on every `ALTER ... OWNER TO harry`.

The restore replaces the contents of any `p51_automator` database already on the target.
Take a dump of the target first if it holds anything worth keeping.

## What must line up on the target for the clone to run

### `TOKEN_ENCRYPTION_KEY`

The target's `.env` must carry the same value as the source's. Stored Gmail OAuth tokens and
encrypted App Password blobs do not decrypt under a different key.

### `SECRET`

If it differs, password hashes still verify, but existing JWTs are invalid and every user
logs in again. Harmless, but expected.

### Code revision

Compare the dump's Alembic revision with the target checkout.

- Target checkout ahead of the dump: run `alembic upgrade head` after the restore.
- Target checkout behind the dump: `git pull` before starting the app.

Confirm with `curl http://localhost:8000/api/v1/system/version`; `db_revision` should equal
`expected_db_revision`.

### `file_system_root` and the artifact files

`api_settings.file_system_root` is an absolute path. On the M1 it is
`/Users/harry/p51_input_output_area`. Two consequences:

- Run rows reference artifact files under that root. Copy the directory to the target, or the
  historical runs list artifacts that do not exist there.
- On a machine with a different macOS user the path itself is wrong. Update the
  `api_settings` row (and any `group_settings` override) to the target's path, for example
  `/Users/harryAtMac/p51_input_output_area`, at `/app/admin/settings` or directly in SQL.

### `DATABASE_URL` / `DATABASE_SYNC_URL`

Both embed the database role. Set them in the target's `.env` to the role that owns the
restored database there.

### Apple Mail workflows

These identify Mail.app accounts by name and run through the local Mail.app. They work on the
target only if the same accounts are configured in Mail.app there.

### Google OAuth

`GOOGLE_REDIRECT_URI` must match a redirect URI registered on the GCP OAuth client. If the
target is reached at a different host or port, reconnecting an account fails until the URI is
registered. Existing tokens keep working as long as `TOKEN_ENCRYPTION_KEY`,
`GOOGLE_CLIENT_ID`, and `GOOGLE_CLIENT_SECRET` match the source.
