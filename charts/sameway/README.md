# sameway chart

**Owns:** the Core API (`api`), the Matching Engine (`matching-engine`), the `migrate` hook Job and
the API's Service + Ingress. A one-to-one translation of the app repo's
`infra/production/compose.yaml`.

**Does not own:** Kafka (`charts/kafka`), Postgres (`charts/postgres`), the Secrets it reads
(`envs/prod/secrets/`, SealedSecrets), Redis (managed, outside the cluster), cert-manager and the ClusterIssuer.

**Who writes here:** humans, by pull request. `envs/prod/sameway.values.yaml` (image tags) is the
only file the app repo's release workflow edits.

## Release order (one Argo CD sync)

1. `migrate` (PreSync hook) runs `prisma migrate deploy`. If it fails, the sync stops and the old
   api keeps serving.
2. `matching-engine` (wave 0) rolls and must be Healthy.
3. `api` (wave 1) rolls (`maxUnavailable: 0`, so a release has no outage).

## Secrets and config

Each service gets only its own variables (CLAUDE.md §1, §10): `api-secrets`, `engine-secrets` and
`migrate-secrets`, created from the two services' `.env.prod` files by `scripts/seal-env.sh`. Non-secret variables are in
`values.yaml` under `api.config` / `matchingEngine.config`. `DUMMY_OTP` is never defined. After
resealing a Secret, run `kubectl -n sameway rollout restart deployment/<name>`: a Secret change does
not restart pods by itself.

## Rollback

`git revert` the release commit in this repo. Migrations are forward-only and are not undone.
