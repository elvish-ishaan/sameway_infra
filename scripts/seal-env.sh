#!/usr/bin/env bash
# Seals each service's production env file as its own Secret with the cluster's Sealed Secrets
# key, writing envs/prod/secrets/<name>.yaml. Commit those files; the env files themselves never
# leave your machine.
#
#   scripts/seal-env.sh <apps/api/.env.prod> <apps/matching-engine/.env.prod>
#   DOCKERHUB_USERNAME=… DOCKERHUB_TOKEN=… scripts/seal-env.sh <api env> <engine env>   # also (re)seals dockerhub-pull
#   R2_BACKUP_ACCESS_KEY_ID=… R2_BACKUP_SECRET_ACCESS_KEY=… scripts/seal-env.sh …         # backups use their own R2 token (default: the API's)
#
# DATABASE_URL is not read from the env files: the in-cluster Postgres (charts/postgres) is the
# database, and the URL is built here from its password. That password is taken from
# $POSTGRES_PASSWORD, else from the postgres-secrets Secret already in the cluster, else generated
# (first run only). It is never printed. Reusing the cluster's value matters: Postgres reads it once,
# when its data directory is first created, so a different value here would lock the app out.
#
# Needs: kubectl, kubeseal, and either access to the cluster (kubeseal fetches the controller's
# public certificate) or SEALED_SECRETS_CERT=<path to that certificate>.
#
# Each service gets ONLY its own variables (CLAUDE.md §1, §10): the engine never sees DATABASE_URL
# or the API's keys, and the API never sees the engine's Google credentials. To add a variable,
# add it to the right list below AND to charts/sameway/values.yaml if it is not a secret.
# Anything in an env file that is not listed (KAFKA_*, PORT, NODE_ENV, DUMMY_OTP, SEED_REDIS_URL,
# …) is left out: the chart sets the non-secret ones, and the rest is local-only.
# The env files use Compose quoting (docs/deployment.md §2): single quotes are stripped here.
set -euo pipefail

API_ENV="${1:?usage: seal-env.sh <api env file> <matching-engine env file>}"
ENGINE_ENV="${2:?usage: seal-env.sh <api env file> <matching-engine env file>}"
NAMESPACE=sameway
OUT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../envs/prod/secrets" && pwd)"

# Secret key names: the same as the container's env var names.
API_REQUIRED=(
  REDIS_URL JWT_PRIVATE_KEY JWT_PUBLIC_KEY JWT_KEY_ID ADMIN_TOTP_KEY
  HCAPTCHA_SECRET HCAPTCHA_SITE_KEY WHATSAPP_ACCESS_TOKEN WHATSAPP_PHONE_NUMBER_ID WHATSAPP_OTP_TEMPLATE
  GOOGLE_ROUTES_API_KEY GOOGLE_PLACES_API_KEY FIREBASE_SERVICE_ACCOUNT_JSON
  RAZORPAY_KEY_ID RAZORPAY_KEY_SECRET RAZORPAY_WEBHOOK_SECRET
  R2_ACCOUNT_ID R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_BUCKET_NAME R2_KYC_BUCKET R2_PUBLIC_URL
)
# Empty is allowed: the API treats these as "feature off".
API_OPTIONAL=(WHATSAPP_OTP_TEXT RAZORPAYX_ACCOUNT_NUMBER RAZORPAYX_WEBHOOK_SECRET OPENROUTER_API_KEY)
ENGINE_REQUIRED=(REDIS_URL GOOGLE_CLOUD_PROJECT GOOGLE_SERVICE_ACCOUNT_JSON ME_GOOGLE_ROUTES_API_KEY)

declare -A API ENGINE
# load <env file> <array name>
load() {
  local -n target="$2"
  local line key val
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*# || -z "${line//[[:space:]]/}" ]] && continue
    key="${line%%=*}"
    val="${line#*=}"
    # Compose single quotes are taken literally, so just drop the outer pair.
    [[ "$val" == \'*\' ]] && val="${val:1:${#val}-2}"
    target["$key"]="$val"
  done < "$1"
}
load "$API_ENV" API
load "$ENGINE_ENV" ENGINE

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
umask 077

# seal <name> [--type <secret type>] <env file in $WORK>  ->  envs/prod/secrets/<name>.yaml
seal() {
  local name="$1" file="$2" type="${3:-Opaque}" cert=()
  [ -n "${SEALED_SECRETS_CERT:-}" ] && cert=(--cert "$SEALED_SECRETS_CERT")
  kubectl create secret generic "$name" --namespace "$NAMESPACE" --type "$type" \
    --from-env-file="$file" --dry-run=client -o yaml |
    kubeseal --format yaml --controller-name sealed-secrets-controller \
      --controller-namespace kube-system "${cert[@]}" > "$OUT_DIR/$name.yaml"
  echo "sealed $name -> envs/prod/secrets/$name.yaml"
}

# collect <out file> <array name> <required|optional> <key>...
# Names every missing required key at once (never a value), then stops before sealing anything.
MISSING=0
collect() {
  local out="$1" service="$2" mode="$3" key
  local -n source="$2"
  shift 3
  for key in "$@"; do
    if [ "$mode" = required ] && [ -z "${source[$key]:-}" ]; then
      echo "missing or empty: $key (in the $service env file)" >&2
      MISSING=1
    fi
    printf '%s=%s\n' "$key" "${source[$key]:-}" >> "$out"
  done
}

: > "$WORK/api"; collect "$WORK/api" API required "${API_REQUIRED[@]}"; collect "$WORK/api" API optional "${API_OPTIONAL[@]}"
: > "$WORK/engine"; collect "$WORK/engine" ENGINE required "${ENGINE_REQUIRED[@]}"
[ "$MISSING" = 0 ] || { echo "nothing sealed: fill the keys above in the env files and run again" >&2; exit 1; }

# The engine must hold its own read-only Redis user, not the API's (CLAUDE.md §10).
if [ "${API[REDIS_URL]}" = "${ENGINE[REDIS_URL]}" ]; then
  echo "nothing sealed: the engine's REDIS_URL is the API's. Use the read-only matching-engine user's URL" >&2
  exit 1
fi

POSTGRES_USER=sameway
POSTGRES_DB=sameway
if [ -z "${POSTGRES_PASSWORD:-}" ]; then
  POSTGRES_PASSWORD="$(kubectl get secret postgres-secrets --namespace "$NAMESPACE" \
    -o jsonpath='{.data.POSTGRES_PASSWORD}' 2>/dev/null | base64 -d || true)"
fi
# Hex only, so it needs no escaping inside the URL.
[ -n "$POSTGRES_PASSWORD" ] || POSTGRES_PASSWORD="$(openssl rand -hex 24)"
# In-cluster and plaintext, like Kafka. No pooler in between, so the same direct URL serves the
# API and the migrate Job (Prisma's migration lock fails through PgBouncer-style pooling, P1002).
DATABASE_URL="postgresql://$POSTGRES_USER:$POSTGRES_PASSWORD@postgres:5432/$POSTGRES_DB"
printf 'DATABASE_URL=%s\n' "$DATABASE_URL" >> "$WORK/api"
printf 'DATABASE_URL=%s\n' "$DATABASE_URL" > "$WORK/migrate"
printf 'POSTGRES_PASSWORD=%s\n' "$POSTGRES_PASSWORD" > "$WORK/postgres"

seal api-secrets "$WORK/api"
seal engine-secrets "$WORK/engine"
seal migrate-secrets "$WORK/migrate"
seal postgres-secrets "$WORK/postgres"

# Backups: the API's own R2 account and bucket (R2_BUCKET_NAME, folder db_backup/), unless a separate
# token is given. That bucket is served publicly, so every dump is encrypted before it is uploaded.
# The passphrase is reused from the cluster when it exists (older dumps need the old one).
if [ -z "${BACKUP_PASSPHRASE:-}" ]; then
  BACKUP_PASSPHRASE="$(kubectl get secret postgres-backup-r2 --namespace "$NAMESPACE" \
    -o jsonpath='{.data.BACKUP_PASSPHRASE}' 2>/dev/null | base64 -d || true)"
fi
[ -n "$BACKUP_PASSPHRASE" ] || BACKUP_PASSPHRASE="$(openssl rand -hex 32)"
{
  printf 'AWS_ACCESS_KEY_ID=%s\n' "${R2_BACKUP_ACCESS_KEY_ID:-${API[R2_ACCESS_KEY_ID]}}"
  printf 'AWS_SECRET_ACCESS_KEY=%s\n' "${R2_BACKUP_SECRET_ACCESS_KEY:-${API[R2_SECRET_ACCESS_KEY]}}"
  printf 'R2_ENDPOINT=https://%s.r2.cloudflarestorage.com\n' "${API[R2_ACCOUNT_ID]}"
  printf 'R2_BUCKET=%s\n' "${API[R2_BUCKET_NAME]}"
  printf 'BACKUP_PASSPHRASE=%s\n' "$BACKUP_PASSPHRASE"
} > "$WORK/backup-r2"
seal postgres-backup-r2 "$WORK/backup-r2"

if [ -n "${DOCKERHUB_USERNAME:-}" ] && [ -n "${DOCKERHUB_TOKEN:-}" ]; then
  auth="$(printf '%s:%s' "$DOCKERHUB_USERNAME" "$DOCKERHUB_TOKEN" | base64 | tr -d '\n')"
  printf '{"auths":{"https://index.docker.io/v1/":{"username":"%s","password":"%s","auth":"%s"}}}' \
    "$DOCKERHUB_USERNAME" "$DOCKERHUB_TOKEN" "$auth" > "$WORK/dockerconfig.json"
  kubectl create secret generic dockerhub-pull --namespace "$NAMESPACE" \
    --type kubernetes.io/dockerconfigjson --from-file=.dockerconfigjson="$WORK/dockerconfig.json" \
    --dry-run=client -o yaml |
    kubeseal --format yaml --controller-name sealed-secrets-controller \
      --controller-namespace kube-system ${SEALED_SECRETS_CERT:+--cert "$SEALED_SECRETS_CERT"} \
      > "$OUT_DIR/dockerhub-pull.yaml"
  echo "sealed dockerhub-pull -> envs/prod/secrets/dockerhub-pull.yaml"
else
  echo "skipped dockerhub-pull (set DOCKERHUB_USERNAME and DOCKERHUB_TOKEN to seal it)"
fi
