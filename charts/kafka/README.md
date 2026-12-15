# kafka chart

**Owns:** one KRaft Kafka broker (StatefulSet + headless Service `kafka` + PVC) and the one-shot
topics Job. Same image and broker settings as the app repo's `infra/production/compose.yaml`.

**Does not own:** the topic catalog (`packages/kafka-schemas/src/topics.ts` in the app repo) or
anything that uses Kafka (api, matching-engine: `charts/sameway`).

**Who writes here:** humans, by pull request. The app repo's release workflow also commits
`files/create-topics.sh` (a copy of `infra/scripts/create-topics.sh`) when it changes. Never edit
that file here.

## Things to know

- **No replication.** One broker, one volume: the PVC is the only copy of unconsumed events.
  Partition counts, retention and replication are HLD §17 #1.
- **Plaintext, cluster-internal.** `@repo/kafka` has no TLS/SASL yet. Clients use
  `KAFKA_BROKERS=kafka:29092` from the same namespace.
- **`enableServiceLinks: false` is required.** A Service named `kafka` makes Kubernetes inject
  `KAFKA_PORT=tcp://…`, which the image reads as broker config.
- **Ordering.** The StatefulSet is sync-wave 0; the topics Job is a `Sync` hook at wave 1, so it
  runs once the broker is Ready. The `sameway` Application depends on this one being Healthy.
- **Volume expansion on Civo is offline.** Size `persistence.size` with room to spare.
