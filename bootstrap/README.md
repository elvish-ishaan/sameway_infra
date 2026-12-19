# Bootstrap: from an empty Civo cluster to a running Sameway

Done once. After step 3, git is the only way to change the cluster.

## 1. The cluster

1. Create a Civo Kubernetes cluster: three small nodes, in the region closest to the managed
   Redis. Pick **Cilium** as the network plugin so NetworkPolicy works (check the
   options Civo currently offers). Keep the bundled Traefik ingress (it is the API's entrance;
   ingress-nginx was retired in March 2026 and is not used). Do not install other marketplace apps:
   everything else comes from this repo.
2. Download the kubeconfig and check `kubectl get nodes`.

## 2. Argo CD

Production's Argo CD (v2.13.3) came from Civo's marketplace when the cluster was created. On a
cluster without it, install it with Helm:

```sh
helm repo add argo https://argoproj.github.io/argo-helm
helm install argocd argo/argo-cd --version 10.20.12 --namespace argocd --create-namespace
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
kubectl -n argocd port-forward svc/argocd-server 8080:443     # UI at https://localhost:8080
```

The UI stays private (port-forward) until there is a reason to expose it.

The repo is public, so Argo CD needs no credentials to read it. If it is made private, add it to
Argo CD first (Settings → Repositories, with a read-only deploy key).

## 3. Hand over to git

```sh
kubectl apply -f bootstrap/root-app.yaml
```

Argo CD now installs, in order: cert-manager and Sealed Secrets (wave 0), the ClusterIssuer and the
Secrets (wave 1), Kafka and Postgres (wave 2), then `sameway` (wave 3). Each Application retries, so a step that
raced its predecessor settles by itself.

`sameway` stays failed until two things exist, both done by hand once:

1. **Sealed secrets.** Once the Sealed Secrets controller is Running:

   ```sh
   DOCKERHUB_USERNAME=… DOCKERHUB_TOKEN=… \
     scripts/seal-env.sh /path/to/apps/api/.env.prod /path/to/apps/matching-engine/.env.prod
   git add envs/prod/secrets && git commit -m "seal production secrets" && git push
   ```

   The script also generates the in-cluster Postgres password (never printed) and builds
   `DATABASE_URL` from it, so the api's env file needs no database URL. Run again later, it
   reuses the password already in the cluster, so the app is never locked out of a running
   database. On a rebuilt cluster with an empty database it generates a new one.
   The Docker Hub token should be read-only. Postgres backups use the API's R2 account and its
   `R2_BUCKET_NAME` bucket (folder `db_backup/`), encrypted with a generated passphrase: save that
   passphrase in a password manager (`kubectl -n sameway get secret postgres-backup-r2 -o
   jsonpath='{.data.BACKUP_PASSPHRASE}' | base64 -d`). Add an R2 lifecycle rule that expires the
   `db_backup/` prefix after 14 days. **Back up the controller's private key off the
   cluster** (a password manager or vault, never git):

   ```sh
   kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > sealed-secrets-key.backup.yaml
   ```

   Lose it and a rebuilt cluster cannot decrypt anything here: you would reseal every secret.
2. **First image tags.** Run the app repo's workflow (`Deploy backend`, Run workflow, `build` =
   `both`). It builds the images and commits the two tags into `envs/prod/sameway.values.yaml`;
   until they are set the chart refuses to render (tags are required, never `latest`).

## 4. Point DNS at it

When `kubectl -n sameway get ingress api` has an address and the certificate is Ready
(`kubectl -n sameway get certificate`), point `api.sameway.mobi` at it: a CNAME to the Ingress
address (`<cluster id>.k8s.civo.com`), which follows the nodes. Check that the client
address the API sees is the real one (`TRUST_PROXY`, docs/deployment.md §5), and that a Socket.IO
client connects over WebSocket.

## Pins to refresh now and then

cert-manager `v1.21.3`, Sealed Secrets chart `2.22.0`, Kafka `4.1.0`, Postgres `17.12`, aws-cli `2.44.5`; Argo CD is the cluster's own
(v2.13.3 from Civo; the Helm path above pins chart `10.20.12`).
Change a pin in `apps/` or a chart's `values.yaml` by pull request (a new Postgres major needs a dump and restore, not a tag change); Argo CD applies it.
