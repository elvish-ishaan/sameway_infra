#!/usr/bin/env bash
# Splits the production env file into one Secret per service and seals each one with the
# cluster's Sealed Secrets key, writing envs/prod/secrets/<name>.yaml. Commit those files; the
# env file itself never leaves your machine.
#
#   scripts/seal-env.sh <path to .env.prod>
#   DOCKERHUB_USERNAME=… DOCKERHUB_TOKEN=… scripts/seal-env.sh <env file>   # also (re)seals dockerhub-pull
#
# Needs: kubectl, kubeseal, and either access to the cluster (kubeseal fetches the controller's
# public certificate) or SEALED_SECRETS_CERT=<path to that certificate>.
#
# Each service gets ONLY its own variables (CLAUDE.md §1, §10): the engine never sees DATABASE_URL
# or the API's keys, and the API never sees the engine's Google credentials. To add a variable,
# add it to the right list below AND to charts/sameway/values.yaml if it is not a secret.
# The env file uses Compose quoting (docs/deployment.md §2): single quotes are stripped here.
set -euo pipefail

ENV_FILE="${1:?usage: seal-env.sh <env file>}"
NAMESPACE=sameway
OUT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../envs/prod/secrets" && pwd)"

# Secret key names (left) are the container's env var names; `SRC:DEST` renames one.
API_REQUIRED=(
  DATABASE_URL API_REDIS_URL:REDIS_URL JWT_PRIVATE_KEY JWT_PUBLIC_KEY JWT_KEY_ID ADMIN_TOTP_KEY
  HCAPTCHA_SECRET HCAPTCHA_SITE_KEY WHATSAPP_ACCESS_TOKEN WHATSAPP_PHONE_NUMBER_ID WHATSAPP_OTP_TEMPLATE
  GOOGLE_ROUTES_API_KEY GOOGLE_PLACES_API_KEY FIREBASE_SERVICE_ACCOUNT_JSON
  RAZORPAY_KEY_ID RAZORPAY_KEY_SECRET RAZORPAY_WEBHOOK_SECRET
  R2_ACCOUNT_ID R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_BUCKET_NAME R2_KYC_BUCKET R2_PUBLIC_URL
)
# Empty is allowed: the API treats these as "feature off".
API_OPTIONAL=(WHATSAPP_OTP_TEXT RAZORPAYX_ACCOUNT_NUMBER RAZORPAYX_WEBHOOK_SECRET OPENROUTER_API_KEY)
ENGINE_REQUIRED=(ENGINE_REDIS_URL:REDIS_URL GOOGLE_CLOUD_PROJECT GOOGLE_SERVICE_ACCOUNT_JSON ME_GOOGLE_ROUTES_API_KEY)

declare -A ENV
while IFS= read -r line || [ -n "$line" ]; do
  line="${line%$'\r'}"
  [[ "$line" =~ ^[[:space:]]*# || -z "${line//[[:space:]]/}" ]] && continue
  key="${line%%=*}"
  val="${line#*=}"
  # Compose single quotes are taken literally, so just drop the outer pair.
  [[ "$val" == \'*\' ]] && val="${val:1:${#val}-2}"
  ENV["$key"]="$val"
done < "$ENV_FILE"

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

# collect <file> <required|optional> <SRC[:DEST]>...
collect() {
  local file="$1" mode="$2" spec src dest
  shift 2
  for spec in "$@"; do
    src="${spec%%:*}"
    dest="${spec##*:}"
    if [ "$mode" = required ] && [ -z "${ENV[$src]:-}" ]; then
      echo "missing or empty $src in $ENV_FILE" >&2
      exit 1
    fi
    printf '%s=%s\n' "$dest" "${ENV[$src]:-}" >> "$file"
  done
}

: > "$WORK/api"; collect "$WORK/api" required "${API_REQUIRED[@]}"; collect "$WORK/api" optional "${API_OPTIONAL[@]}"
: > "$WORK/engine"; collect "$WORK/engine" required "${ENGINE_REQUIRED[@]}"
# The direct (non-pooled) URL when the API goes through a pooler: Prisma's migration lock fails
# through PgBouncer-style pooling (P1002).
printf 'DATABASE_URL=%s\n' "${ENV[MIGRATE_DATABASE_URL]:-${ENV[DATABASE_URL]:?DATABASE_URL missing}}" > "$WORK/migrate"

seal api-secrets "$WORK/api"
seal engine-secrets "$WORK/engine"
seal migrate-secrets "$WORK/migrate"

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
