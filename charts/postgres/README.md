# postgres chart

**Owns:** one PostgreSQL instance (StatefulSet + headless Service `postgres` + PVC), the NetworkPolicy
that limits who may connect, and the CronJob that dumps it to Cloudflare R2.

**Does not own:** the schema (migrations, `packages/db` in the app repo, run by the `migrate` hook in
`charts/sameway`), the Secrets it reads (`envs/prod/secrets/`: `postgres-secrets`, `postgres-backup-r2`),
or anything that uses the database (api, migrate).

**Who writes here:** humans, by pull request.

## Things to know

- **One instance, no replica.** The PVC is the only live copy; a node loss means downtime until the pod
  is rescheduled onto the volume. There is no WAL archiving, so a restore from a dump loses up to
  `backup.schedule` (6 h) of writes.
- **Plaintext, cluster-internal.** `postgresql://sameway:<password>@postgres:5432/sameway`. Only the api,
  the migrate Job and the backup Job may reach port 5432; the matching engine is not allowed (`CLAUDE.md` §1).
- **The password is read once.** The image applies `POSTGRES_PASSWORD` when it first creates the data
  directory. Changing the Secret later does nothing to the role: see `docs/deployment.md` §7.
- **`max_connections` is a ceiling for the api:** replicas × `DATABASE_POOL_MAX` (10), plus the migrate and
  backup connections, must stay below it.
- **Major upgrades are manual.** Changing `17` to `18` does not upgrade the data directory: dump, replace,
  restore.
- **Volume expansion on Civo is offline.** Size `persistence.size` with room to spare.

## Backups

`postgres-backup` runs `pg_dump -Fc`, encrypts it (`openssl enc -aes-256-cbc -pbkdf2`) and uploads
`db_backup/<UTC timestamp>.dump.enc` to the `sameway` bucket (`R2_BUCKET_NAME`). **That bucket is served
publicly** at its r2.dev URL, so anyone can fetch a file whose name they guess: the encryption is what
keeps the data private. Keep the passphrase (`BACKUP_PASSPHRASE` in `postgres-backup-r2`) in a password
manager as well: with the cluster gone, a dump is unreadable without it. The R2 key is the API's own
unless `seal-env.sh` is given a separate one. The init container dumps first, so a failed dump never
uploads a partial file. Expiry is an R2 lifecycle rule on the `db_backup/` prefix (set once in the
Cloudflare dashboard); the job never deletes. A private bucket would remove the reliance on the encryption.

Run one now:

```sh
kubectl -n sameway create job --from=cronjob/postgres-backup backup-now
kubectl -n sameway logs job/backup-now -c upload
```

Restore (scale the api to zero first so nothing writes while it runs). Download the `.dump.enc`, then:

```sh
openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -pass env:BACKUP_PASSPHRASE -in X.dump.enc -out X.dump
kubectl -n sameway scale deployment/api --replicas=0
kubectl -n sameway cp X.dump postgres-0:/tmp/restore.dump
kubectl -n sameway exec -it postgres-0 -- pg_restore --clean --if-exists --no-owner -U sameway -d sameway /tmp/restore.dump
kubectl -n sameway scale deployment/api --replicas=2
```
