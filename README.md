# sameway_infra

The GitOps repository for Sameway's production Kubernetes cluster (Civo). Argo CD watches `main`
and makes the cluster match it. Application code, images and the platform docs live in the app
repo (`sameway.in`); this repo only says *what runs where*.

**Owns:** the Helm charts for the Core API, Matching Engine, Kafka and Postgres, the Argo CD
Applications, cluster add-on config (cert-manager issuer) and the SealedSecrets (encrypted, safe to commit).

**Does not own:** Redis (managed Upstash, outside the cluster), the Traefik ingress (shipped
with Civo's k3s), the image builds (app repo CI), or the topic catalog (`packages/kafka-schemas`).

**Who writes here:** humans, by pull request, and one bot: the app repo's `Deploy backend`
workflow, which commits new image tags to `envs/prod/sameway.values.yaml` (and a refreshed
`charts/kafka/files/create-topics.sh` when topics change).

```
bootstrap/        one-time bring-up: README.md and root-app.yaml (the app of apps)
apps/             Argo CD Applications, ordered by sync-wave
charts/sameway/   api, matching-engine, migrate hook, Service, Ingress
charts/kafka/     single-broker KRaft Kafka + topics Job
charts/postgres/  single-instance Postgres + 6-hourly encrypted backups to R2
cluster/          cluster-wide objects (the Let's Encrypt ClusterIssuer)
envs/prod/        values per chart (image tags!) and envs/prod/secrets/ (SealedSecrets)
scripts/          seal-env.sh: the api and engine .env.prod files -> per-service SealedSecrets
```

## Deploying

Merge to the app repo's `main`. Its workflow builds the changed service(s), pushes
`elvishishaan/sameway-*:<git sha>`, and commits the tag here (an approval on the `production`
GitHub environment gates that commit). Argo CD then runs `prisma migrate deploy` (hook Job), rolls
the engine, then the API, with no downtime.

## Rolling back

`git revert` the release commit here (or run the app workflow with `api_tag` /
`matching_engine_tag`). Migrations are forward-only and are not undone.

## Changing secrets

Edit the service's `.env.prod`, run `scripts/seal-env.sh <api env> <engine env>`, commit the result, then
`kubectl -n sameway rollout restart deployment/api deployment/matching-engine` (a Secret change
does not restart pods by itself).

First-time setup: `bootstrap/README.md`. Platform docs: `docs/deployment.md` in the app repo.
