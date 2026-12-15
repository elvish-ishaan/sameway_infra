#!/bin/sh
# Creates every Phase 1 topic and its DLQ.
# Idempotent: --if-not-exists makes a re-run a no-op.
#
# The catalog (key, producer, consumers, ordering, DLQ consequence) lives in
# packages/kafka-schemas/src/topics.ts. Adding a topic here without a catalog
# row and a versioned schema there is a CLAUDE.md §5 violation.
#
# Partition counts are first-draft values; production sizing is HLD §17 #1.
# Production runs it as a release step with REPLICATION_FACTOR set to the
# broker count: 1 on today's single-broker compose host (infra/production),
# the real count on a multi-broker cluster — docs/deployment.md §3.
#
# It ends by listing the broker's topics and exits non-zero if any topic it
# should have created is missing, so a release never "succeeds" without them.
set -eu

KAFKA_TOPICS=/opt/kafka/bin/kafka-topics.sh
BOOTSTRAP="${BOOTSTRAP:-kafka:29092}"
REPLICATION_FACTOR="${REPLICATION_FACTOR:-1}"
EXPECTED=""

create() {
  "$KAFKA_TOPICS" --bootstrap-server "$BOOTSTRAP" --create --if-not-exists \
    --topic "$1" --partitions "$2" --replication-factor "$REPLICATION_FACTOR"
  EXPECTED="$EXPECTED $1"
}

# Main topics get 3 partitions so two Matching Engine instances in one
# consumer group can be seen splitting work.
for topic in ride.match.requested ride.match.candidates; do
  create "$topic" 3
  create "$topic.dlq" 1
done

# Core API consumes ride.match.requested.dlq, so that DLQ has its own DLQ.
create ride.match.requested.dlq.dlq 1

# Durable ride state transitions, keyed by rideId (ordering per ride).
create ride.lifecycle.events 3
create ride.lifecycle.events.dlq 1

# Captain platform-fee ledger facts, keyed by driverId (ordering per captain).
create captain.dues.events 3
create captain.dues.events.dlq 1

# Riders' online fare and tip payments, keyed by rideId.
create payment.events 3
create payment.events.dlq 1

# Captain payout outcomes (RazorpayX), keyed by driverId.
create captain.payout.events 3
create captain.payout.events.dlq 1

existing="$("$KAFKA_TOPICS" --bootstrap-server "$BOOTSTRAP" --list)"
printf '%s\n' "$existing"

missing=""
count=0
for topic in $EXPECTED; do
  count=$((count + 1))
  printf '%s\n' "$existing" | grep -Fqx "$topic" || missing="$missing $topic"
done
if [ -n "$missing" ]; then
  echo "topics missing after create:$missing" >&2
  exit 1
fi
echo "all $count topics present"
