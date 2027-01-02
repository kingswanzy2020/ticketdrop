# Decisions

Each entry records a choice, the reason for it, and what it costs. Entries are
added when a decision becomes real in the repository, oldest first.

## 1. The application is ticket drops, not a shop

**Decision.** The platform sells tickets in timed "drops": a sale opens at a set
moment and a limited number of tickets go to whoever orders first.

**Why.** A drop produces a real burst of load, so scaling on queue depth can be
measured instead of simulated. It also gives a result that is either true or
false: no ticket was sold twice.

**Cost.** The domain needs more care than a shop. Holding a ticket while a
payment is in progress, and releasing it if the payment fails, has to be
correct under concurrency.

## 2. One Go module, with a shared library in `pkg/platform`

**Decision.** All services live in one module. Logging, configuration, the HTTP
middleware, health probes, the database helper and the event bus are written
once in `pkg/platform` and used by every service.

**Why.** Nine services that each solve graceful shutdown or message handling
slightly differently would be nine sets of operational behaviour to learn.
With one library, a probe or a metric means the same thing everywhere.

**Cost.** A change to `pkg/platform` rebuilds every service. The CI path filter
has to treat `pkg/` and `go.mod` as belonging to all of them.

## 3. Each service has its own database

**Decision.** `orders` and `fulfillment` each own a database and never read the
other's tables. Locally the databases share one Postgres server.

**Why.** A service that owns its data can change its schema and be deployed
without coordinating with the others. What the services share is the event
contract in `pkg/contracts`, which is small and explicit.

**Cost.** No query can join across services. Checking that every order has the
right number of tickets means reading two databases and comparing, which is
what `scripts/slice-check.sh` did. That comparison now lives in
`scripts/drop-check.sh` ("orders with the wrong number of tickets"), which
reads the `orders` and `fulfillment` databases for every ticketed order.

## 4. Events fan out through one SNS topic to one SQS queue per consumer

**Decision.** Every service publishes to a single topic. Each consumer has its
own queue subscribed to that topic, with a filter policy on the `event_type`
message attribute and its own dead-letter queue. Subscriptions use raw message
delivery, so the message body is the event itself.

**Why.** Several services react to the same event. With one queue per consumer,
a slow or broken consumer builds a backlog on its own queue only, and each
queue's depth is a scaling signal for exactly one service.

**Cost.** More resources to create and to watch: a queue, a dead-letter queue,
a subscription and a filter for each consumer. A wrong filter policy fails
silently, because the event is simply never delivered.

## 5. Events are published through a transactional outbox

**Decision.** A service never calls SNS while handling a request. It writes the
event to an `outbox` table in the same transaction as the change the event
describes. A relay in the same process publishes outbox rows afterwards.

**Why.** Writing to the database and then publishing are two writes that can
disagree. A crash between them leaves an order that nobody was told about.
With the outbox, the order and its event commit together or not at all.

**Cost.** Delivery is at least once: if the process dies after publishing and
before marking the row, the event is sent again. Publishing is also slightly
delayed, by up to the relay interval (250 ms by default).

## 6. Consumers record the events they have handled

**Decision.** A handler does its work inside `events.Once`. That inserts the
event ID into `processed_events` in the same transaction as the handler's own
writes, and skips the work when the ID is already there. The `tickets` table
also has a unique constraint on `(order_id, seq)` as a second guard.

**Why.** SQS delivers at least once and so does the outbox, so the same event
will arrive twice sooner or later. Recording the ID in the same transaction as
the effect makes a redelivery either repeat all of the work or none of it.

**Cost.** One extra insert for each message, and a table that grows until it is
pruned. Pruning is not built yet.

## 7. A message that cannot be handled is left for the dead-letter queue

**Decision.** When a message cannot be parsed, or its handler returns an error,
the consumer does not delete it. SQS redelivers it, and after the queue's
`maxReceiveCount` moves it to the dead-letter queue. A handler also returns an
error for an event of a type it does not expect, because that means a
subscription is wired wrongly.

**Why.** Deleting an unreadable message hides a bug. Retrying it forever blocks
a handler slot. The dead-letter queue keeps the message where a person can
inspect it, and an alert on its depth says that something is wrong.

**Cost.** A poison message is attempted `maxReceiveCount` times before it is
set aside, and each attempt occupies a handler slot for one visibility timeout.

## 8. Probes and metrics are served on a separate admin port

**Decision.** Each service serves `/healthz`, `/readyz` and `/metrics` on port
9090. The application's own routes are on 8080.

**Why.** Only 8080 is routed from outside, so metrics and probes can never be
reached through the public address. A consumer with no public API still has
probes and metrics.

**Cost.** Two ports to declare for each service in every manifest.

## 9. Liveness never checks a dependency; readiness does

**Decision.** `/healthz` reports only that the process is running. `/readyz`
fails while the service is starting, as soon as shutdown begins, and while its
database does not answer. The gateway's readiness does not check the services
behind it.

**Why.** If liveness checked the database, a database outage would make
Kubernetes restart every pod, and a restart cannot fix a database. If the
gateway's readiness depended on `orders`, one failing service would take the
whole public API out of rotation.

**Cost.** A pod that is alive but permanently unable to work is not restarted
automatically. That case has to be caught by alerts.

## 10. Shutdown follows a fixed order

**Decision.** On SIGTERM a service turns readiness off, waits `SHUTDOWN_DELAY`,
drains in-flight HTTP requests, stops its consumers and lets running handlers
finish, has the outbox relay make a final pass, and stops the admin server
last.

**Why.** Each step protects work the previous one may still produce. Requests
keep arriving for a moment after readiness turns off. Handlers that finish
during shutdown still write events, so the relay has to stop after them.

**Cost.** The pod's `terminationGracePeriodSeconds` must be longer than
`SHUTDOWN_DELAY` plus `SHUTDOWN_TIMEOUT`, or Kubernetes kills the process
partway through.

## 11. Services apply their own schema migrations at startup

**Decision.** Each service embeds its `.sql` files and applies the ones not yet
recorded in `schema_migrations` when it starts. A Postgres advisory lock makes
replicas that start together take turns.

**Why.** There is no separate migration job to order before a deployment, and a
new environment needs no manual database step.

**Cost.** During a rolling update the old version runs against the new schema,
so every migration must be compatible with the previous release. A slow
migration delays startup and has to fit within the startup probe.

## 12. The gateway lists its routes one by one

**Decision.** The gateway forwards only the method and path combinations
registered in `services/gateway/internal/proxy`. Anything else is a 404 at the
gateway.

**Why.** Forwarding a whole path prefix would publish every endpoint a service
ever adds. With an explicit list, exposing a route is a deliberate change in
one file. It also keeps the `route` metric label to a known, small set.

**Cost.** Every new public endpoint needs a change to the gateway as well as to
its service.

## 13. goaws is the local SNS and SQS emulator

**Decision.** The local stack uses `admiralpiett/goaws` in place of LocalStack.

**Why.** Since 23 March 2026 the LocalStack image needs an account and an auth
token, even on its free plan. goaws is a single 6 MB container that needs
neither. Before it was adopted it was tested for what this project relies on:
filtered fan-out, raw delivery, long polling, redrive to a dead-letter queue,
and the queue depth attributes that KEDA reads.

**Cost.** goaws supports only exact-match filter policies, on one event type or
a list of them, which is all that is used so far. It reported `ApproximateReceiveCount` as 1 on a second delivery,
so code must not depend on that attribute locally. It has no S3, so storing
tickets will need a second emulator.

## 14. In the three-service slice, fulfillment consumes `order.created` directly

**Decision.** For now `fulfillment` issues tickets as soon as an order is
created, and rendering the ticket is replaced by a configurable delay
(`SIMULATED_RENDER_TIME`).

**Why.** The slice exists to prove the path from a request to an event to a
consumer and back, before six more services are built on it. Capacity is not
enforced yet; that is the job of `inventory`.

**Cost.** This is not the final flow. Once `payments` and `inventory` exist,
`fulfillment` will be subscribed to a later event in the order's lifecycle.
Every order event carries the same data, so that is a change of filter policy
and of one constant.

**Superseded.** `inventory` and `payments` now exist. `fulfillment` consumes
`order.confirmed` and capacity is enforced (entries 15 to 18). The change was
the one predicted: a filter policy and one constant. Rendering is still the
simulated delay.

## 15. An order is accepted only after inventory has held its tickets

**Decision.** `POST /v1/orders` makes a direct HTTP call from `orders` to
`inventory` to hold the tickets, and stores the order only if the hold
succeeds. A sold-out drop is answered at once with a 409. Everything after
that point is asynchronous.

**Why.** A buyer needs to know immediately whether they got tickets. An order
is also never accepted, and a customer never charged, for tickets that are
gone.

**Cost.** Ordering now depends on `inventory` being up: when it is down or
slower than `INVENTORY_TIMEOUT`, orders are refused with a 503. The hold and
the order live in different databases and cannot share a transaction, so a
failure between the two leaves a hold with no order. Such a hold is released
when it expires (entry 21), so those tickets are out of sale for the length of
a hold.

## 16. Stock is one counter per tier, taken with one conditional UPDATE

**Decision.** `inventory` keeps the number of available tickets in a single
row per tier and takes tickets with
`UPDATE stock SET available = available - n WHERE available >= n`. A CHECK
constraint keeps the number from going below zero. Postgres is the only store.

**Why.** The comparison and the subtraction happen under one row lock, so two
orders racing for the last ticket cannot both win. There is no step where the
number is read and then written back. In a test, 400 concurrent requests for
100 tickets were granted exactly 100 holds.

**Cost.** Every hold for a tier waits on the same row lock, which puts a
ceiling on orders per second for one tier. The original plan put Valkey in
front of Postgres for this. It has been left out until a load test shows the
row is the bottleneck, because a second store brings its own consistency
problems.

**Superseded in part.** The prediction held. The first load test (17 November
2026, `docs/PROOF.md`) found this row to be the bottleneck: about 110 to 130
holds a second for one tier on the Docker Desktop cluster, with holds queueing
on its lock. Valkey was not added. Holds are now granted in batches, many per
transaction (entry 56). The single conditional `UPDATE` became a locked read
and one `UPDATE` per batch. The row lock and the CHECK still decide, so the
reason above still holds.

## 17. A declined payment and a provider outage are handled differently

**Decision.** A decline is an answer: `payments` publishes `payment.failed`,
the order becomes `failed`, and `inventory` returns its tickets to stock. An
outage is a fault: the handler returns an error, SQS redelivers the message,
and after three attempts it goes to the dead-letter queue.

**Why.** Retrying a decline can never succeed. An outage is usually temporary,
so the same message may succeed a few seconds later.

**Cost.** A payment that reaches the dead-letter queue is not retried on its
own. Its order stays `pending` and its tickets stay held until the hold
expires (entry 21); then the order fails and the tickets return to stock. An
outage that lasts longer than a hold therefore loses those sales, though not
the tickets. If the message is moved back to the queue before the hold
expires, the order completes; after it, the payment is refused without a
charge. Both were tested.

## 18. An order has two final states and reaches them only from `pending`

**Decision.** An order ends as `ticketed` or `failed`. Both updates carry the
condition `WHERE status = 'pending'`.

**Why.** The events that end an order come from different services through a
queue with no ordering guarantee, and any of them can arrive twice. The
condition makes the first final state permanent.

**Cost.** The `orders` service does not record the steps in between. Whether a
pending order has been paid for is visible only in the other services' data
and in the logs under the order's correlation ID.

## 19. Catalog owns a drop's details, and inventory learns them when it opens

**Decision.** A drop's name, venue, opening time, tiers, prices and capacities
live in `catalog`. When the drop opens, `catalog` publishes `drop.opened` with
each tier's capacity, and `inventory` creates the stock from that event. There
is no other way to create stock. Once a drop is open, `catalog` refuses changes
to it.

**Why.** One place decides how many tickets exist. Until the event arrives,
`inventory` has no stock for the drop, so an order placed early is refused by
the same check that refuses an unknown drop. Nothing extra enforces the
opening time.

**Cost.** A drop becomes orderable a moment after its opening time, not at it:
in three test runs, between 0.4 and 0.9 seconds later, and in three later runs
on a different machine between 1.1 and 1.2 seconds (PROOF.md). The delay is
made of the scheduler's one-second tick, the outbox interval and the delivery
to inventory. A capacity cannot be
corrected after the drop has opened; that would need a new event and a
decision about tickets already sold.

## 20. The scheduler only keeps time, and one replica at a time does it

**Decision.** `scheduler` does none of the work itself. On a timer it calls an
internal endpoint on `catalog` (open the drops that are due) and on
`inventory` (release the holds that have expired). Two replicas run; the one
holding a PostgreSQL advisory lock is the leader and runs the timers.

**Why.** The services own their data, so they must be the ones to change it.
Both endpoints are safe to call twice at once, which means correctness never
depends on there being exactly one leader: the lock avoids wasted calls, it
does not prevent damage. The lock belongs to a database session and is
released by the server when that session ends, so a killed leader needs no
cleanup. In a test the standby took over 5 seconds after the leader was
killed, and in a later run 1 second: a standby tries the lock every
`LEADER_RETRY`, so the takeover depends on where it was in that interval.

**Cost.** The scheduler needs a database connection, and a database of its
own, only to hold a lock. Kubernetes has its own mechanism for this, the Lease
object, which would remove that dependency but would not run under docker
compose. While no replica leads, drops open late and holds expire late, by up
to `LEADER_RETRY` (5 seconds).

## 21. A hold expires, and an order is never charged after its hold has

**Decision.** A hold lasts `HOLD_TTL` (10 minutes). `inventory` releases a
hold that is still unsettled `HOLD_GRACE` (30 seconds) after that, returns its
tickets to stock, and publishes `hold.expired`, which fails the order.
`order.created` carries the hold's expiry, and `payments` refuses to charge an
order once it has passed.

**Why.** Without an expiry, an order whose payment never gets an outcome keeps
its tickets out of sale for ever. Without the check in `payments`, a payment
retried long after an outage would charge a customer whose tickets had already
been sold to someone else. The grace period gives a charge that began just
before the expiry time to finish and be confirmed.

**Cost.** One gap remains. If a charge succeeds before the expiry but its
`payment.succeeded` event reaches `inventory` more than `HOLD_GRACE` late, the
hold is already gone. That message fails and goes to the dead-letter queue for
a person to refund; nothing refunds automatically. It needs `inventory` to be
down or badly backlogged for over 30 seconds at exactly the wrong moment.

## 22. Orders announces how each order ended

**Decision.** When an order reaches its final status, `orders` publishes
`order.ticketed` or `order.failed` in the same transaction as the status
change. The event carries the order, including the customer's email address,
and for a failure the reason.

**Why.** Each service that can end an order knows only its own part:
`fulfillment` has no email address, and `inventory` does not know why a
payment failed. One event from the service that owns the order says how it
turned out, whichever path led there. Because it is written with the status
change, there is exactly one for each order.

**Cost.** One more event for every order, and one more hop before the customer
hears: up to an outbox interval (250 ms). The event puts a customer's email
address on the topic and in a queue, so on AWS both hold personal data and
need encryption and tight access.

## 23. Notifications keeps no record, so a message can be sent twice

**Decision.** `notifications` has no database and does not use `events.Once`.
If the same event is delivered to its queue twice, it sends the message twice.

**Why.** A repeated email is a nuisance; a repeated charge or ticket would be
a loss, which is why every other consumer keeps a record. A record could not
prevent the repeat here anyway, because sending an email cannot be part of a
database transaction. With nothing to store, the service needs nothing
provisioned and can scale up from zero.

**Cost.** It is the one exception to the rule that every consumer is
idempotent, and it has to be remembered when a real email provider replaces
the log line. The event ID is passed as the message ID, so that a provider
which accepts an idempotency key can drop the repeat. The drop check finds
exactly one message for each order, but in runs where this service is not
interrupted.

## 24. The shopfront is rendered on the server and uses only the public API

**Decision.** `web` renders HTML with Go templates. htmx, a single script
served from the binary, swaps in the few parts that change without a reload:
the tickets left, the moment a drop opens, and an order's progress. Everything
it shows comes from the gateway's public API.

**Why.** There is no Node toolchain and nothing to build. Placing an order
works as a plain form post with JavaScript off. The shopfront has no private
way into the services, so it can do nothing the API does not allow. No page
depends on an outside CDN during a drop.

**Cost.** Every page costs an extra hop: browser to `web` to `gateway` to a
service. Progress is found by asking: a customer waiting on an order asks once
a second, and every open drop page asks for the ticket count every two
seconds. That load grows with the audience and has not been measured yet. With
JavaScript off, an order's page has to be reloaded by hand to see it finish.
Prices are shown in dollars because the catalog stores no currency.

## 25. Kubernetes 1.36, locally and on EKS

**Decision.** The local cluster and the EKS cluster both run Kubernetes 1.36,
on the latest patch available when each is created. Locally that is Docker
Desktop's kind provisioner, which is the only one that lets the version be
chosen, with one node. kubectl stays at its newer version, which the skew
policy allows against a 1.36 server.

**Why.** KEDA is on the path that scales `fulfillment` from zero, and its
v2.21 is tested against Kubernetes 1.34 to 1.36; no KEDA release lists 1.37.
Karpenter supports 1.36 from 1.13. 1.36 is supported upstream until
2027-06-28 and on EKS until 2027-08-02, which covers the project. 1.37 was
released upstream on 2026-08-26 and reached EKS on 2026-10-01, so problems in
Traefik, CloudNativePG or KEDA charts would be met here first. Using one
version in both places means an API difference cannot make a manifest pass
locally and fail on EKS.

**Cost.** 1.37 is skipped, and an upgrade is due as 1.36 nears the end of its
support. The decision is to be revisited when KEDA's compatibility table
lists 1.37. CloudNativePG's supported versions were not checked when this was
written and need checking before its chart is pinned. The name kind mode gives
the kubeconfig context on Linux was not confirmed, and the workbook expects
`docker-desktop`.

## 26. Local images are tagged `dev`, not `latest`

**Decision.** Each service in `deploy/local/compose.yaml` names its image
`ticketdrop/<service>:${TAG:-dev}`. The tag is `dev` unless `TAG` is set, for
example to a short commit ID. Nothing in the cluster refers to `latest`.

**Why.** Kubernetes pulls an image tagged `latest` from a registry every time,
and there is no registry locally, so the pod fails with `ErrImagePull`. A
pull policy of `Always` fails the same way for any tag. A running pod does not
pick up a rebuilt image either way; it needs to be recreated. A tag that
changes with each build changes the pod spec, so a rollout follows by itself.

**Cost.** The first build creates new images beside the old
`ticketdrop-<service>:latest` ones, which are removed by hand. The pull policy
the chart uses locally is not decided here; it is set when the chart is
written. Whether the cluster can see images built on the host has not been
checked.

## 27. The emulator runs in `data` as one pod, and names itself by its cluster address

**Decision.** goaws runs in the `data` namespace as a ConfigMap, a Deployment
with one replica and a Service on port 4100. Its `Host` setting is the
Service's full in-cluster name, `goaws.data.svc.cluster.local`. Every manifest
sets `namespace:` in its own metadata and is not relied on to be applied with
`-n`. The `ticketdrop` namespace enforces the `restricted` Pod Security
standard; `data` has no Pod Security label.

**Why.** `data` holds what the services depend on, the emulator and the
Postgres cluster, and `ticketdrop` holds only the nine services; on AWS the
emulator is replaced by SNS and SQS and has no place in the cluster, and the
network rules in step 7 can let `ticketdrop` reach `data` with one rule.
goaws writes `Host` into the queue URLs it returns, so a bare `goaws`
works only for pods inside `data`; the services in `ticketdrop` need the full
name. Its queues live in memory, so one replica is the only way to have a
single set of queues. A ConfigMap mounted with `subPath` is never refreshed in
a running pod, and goaws reads the file only at start, so a change to it is
followed by a restart of the Deployment. `data` is left unenforced because the
goaws image runs as root and what the database operator's pods need has not
been checked yet (step 5).

**Cost.** Any restart of the pod, from a rollout, a drain or a crash, empties
every queue and the topic, and messages in flight are lost; the liveness probe
is lenient for that reason. The URLs it returns carry the region in front of
the host, `us-east-1.goaws.data.svc.cluster.local`, and the services ignore
them and use their own configured URLs. Nothing in `data` is checked for Pod
Security until a label is added there. The Deployment sets requests of 50m CPU
and 64Mi of memory, which were chosen, not measured.

**Superseded.** The network rules came in step 9, not step 7, and are not one
rule for the namespace: each service may reach only the pods in `data` it uses,
by pod label (entry 51). One rule for all of `ticketdrop` would also let a
debug pod reach Postgres.

## 28. Each service can reach only its own database, enforced by `pg_hba`

**Decision.** The Postgres cluster `pg` holds the six databases, and each has a
login role of the same name. Two `pg_hba` lines in the Cluster manifest decide
who may connect where:

```
hostssl sameuser all all scram-sha-256
host    all      all all reject
```

The first lets a role connect, over TLS and with its password, only to the
database that has its name. The second refuses every other network
connection. CloudNativePG places these after its own fixed rules and before
its default `host all all all scram-sha-256`, and Postgres uses the first rule
that matches, so `reject` wins over the default.

**Why.** Postgres grants `CONNECT` on every new database to `PUBLIC`, and
CloudNativePG's `Database` resource has no field to take it away, so without a
rule `orders` could log into `catalog`. The rule lives in the Cluster
manifest, in git, so a rebuilt cluster has it from the start and nothing has
to be remembered. A change to `pg_hba` is applied with a reload, not a
restart. The operator connects over the local socket and replication uses
certificate rules that come earlier, so neither is affected.

The alternative was `REVOKE CONNECT ON DATABASE <db> FROM PUBLIC` in each of
the six databases. That is Postgres's own privilege model and works whatever
the roles are called, and the operator leaves such grants alone. It was not
chosen because the statements are run by hand through `kubectl exec`, are not
in git, and are lost when the cluster is recreated; forgetting them on a
rebuild silently reopens every database to every role. It also leaves the
refusal to the privilege check after authentication, where `pg_hba` refuses
before a password is checked. The two can be combined later: REVOKE as a
second layer, `pg_hba` as the one that is declared.

**Cost.** `sameuser` works only while every role has the same name as its
database; a role named differently, or one that needs two databases, needs
its own line. Every network connection must use TLS, so `sslmode=disable`
anywhere, including a `DATABASE_URL`, is refused. A refusal reads
`pg_hba.conf rejects connection`, which says nothing about privileges, so the
cause has to be known to be found. Inside the database nothing is restricted:
a role that does connect is the owner of its database and can do anything in
it.

## 29. Deleting a role or database object leaves the real one in Postgres

**Decision.** The `DatabaseRole` and `Database` objects for the five services
other than catalog keep CloudNativePG's default reclaim policy, `retain`
(`databaseRoleReclaimPolicy` and `databaseReclaimPolicy`). Deleting one of
these objects from Kubernetes stops the operator managing it, and leaves the
role or the database, with its data, in Postgres.

**Why.** These databases hold orders, payments and stock. With `delete`, a
manifest removed from git, a renamed file or a `kubectl delete -f` of the
wrong directory would drop a database and everything in it. With `retain`, the
same mistake only stops the operator managing it, and applying the object
again picks it back up. Dropping something is then a deliberate act: setting
`ensure: absent` on the object, or a `DROP` run by hand.

**Cost.** Removing a service from the manifests does not remove its role or
database; they stay behind until they are dropped by hand, and nothing reports
them. Deleting the Cluster itself is not covered: its volume, and with it
every database, goes with it, whatever this policy says.

## 30. CloudNativePG is installed from its Helm chart, pinned

**Decision.** The operator is installed with the `cloudnative-pg` Helm chart,
version 0.29.1 (operator 1.30.1), as release `cnpg` in the `cnpg-system`
namespace. Its values are in `platform/cnpg/values.yaml` in the GitOps
repository and set only the operator's resources: requests of 100m CPU and
128Mi of memory, a 256Mi memory limit and no CPU limit. `cnpg-system` is
declared in `platform/namespaces.yaml` and enforces the `restricted` Pod
Security standard, which the operator's pod meets.

**Why.** The chart is what Argo CD will install on EKS, so the same version
and values file carry over. Pinning the version means a reinstall gives the
same operator, and 1.30 supports Kubernetes 1.34 to 1.36, which closes the
question left open in entry 25. The operator can create pods, Secrets and
volumes in every namespace, so nothing in its own namespace is allowed to run
as root or privileged.

**Cost.** One more tool to trust. The chart ships its CRDs as templates, so
`helm upgrade` changes them for the whole cluster, and `helm uninstall` leaves
them behind on purpose, because deleting them deletes every Cluster's data.
Under Argo CD the CRDs are too large for a client-side apply and will need
server-side apply. Moving to a newer operator means moving the chart. The
operator's resources were chosen, not measured.

## 31. One Postgres cluster, with one instance, holds all six databases

**Decision.** A single CloudNativePG `Cluster` named `pg` in `data` runs one
instance and holds the six databases. Its image is pinned to
`ghcr.io/cloudnative-pg/postgresql:18.6-system-trixie`, the same Postgres 18.6
that compose uses. It requests 250m CPU and 512Mi of memory, with a 1Gi
memory limit and no CPU limit, and sets `shared_buffers` to 256MB, a quarter of
that limit. Its volume is 2Gi on the `standard` StorageClass. Superuser access
is left off.

**Why.** One cluster is one Postgres pod and one volume on a laptop with one
node, and matches the local compose stack. On one node, more instances would
add replicas without adding failover, because they all go down with the node.
Pinning the image keeps an operator upgrade from changing the Postgres
version. No service needs a superuser.

**Cost.** A restart or a heavy query affects all six services at once, and
they are separated only by role and database, not by process or disk. With
one instance there is no failover, and `pg-ro` has no endpoints. The
`standard` class cannot grow a volume, so 2Gi is final, and it does not
enforce the size either; the write-ahead log shares the volume. The sizes were
chosen, not measured, and the pod is Burstable, where CloudNativePG recommends
Guaranteed for production. Running six clusters is to be reconsidered for
EKS.

## 32. Database passwords are made once into ignored files, and the Secrets are created from them

**Decision.** Each service's password is generated once with
`openssl rand -hex 24` into `secrets/<service>.password` in the GitOps
repository, which `.gitignore` keeps out of git. Two Secrets are created from
that file with `kubectl`: `pg-<service>` in `data`, of type
`kubernetes.io/basic-auth`, which CloudNativePG reads for the role's password,
and `<service>-db` in `ticketdrop`, holding the `DATABASE_URL` the service
reads. The commands are written out in `docs/guide/phase-2-commands.md`, and
`scripts/db-secrets.sh` runs the same steps for a rebuild. External Secrets
Operator, Sealed Secrets and SOPS were considered and not adopted now.

**Why.** Each password has one source, so the two Secrets for a service always
agree. The commands use `--dry-run=client -o yaml | kubectl apply`, so running
them again changes nothing that is right, and keeping the files lets a rebuilt
cluster get the same passwords. Typing the commands is part of learning what
each Secret is for; the script is a backup. The plan moves secrets to AWS
Secrets Manager in Phases 5 and 6, so an encrypted-in-git tool now would be
replaced soon after.

**Cost.** The password files are the only copy; losing them means new
passwords and new Secrets. The Secrets are created by hand, not by the
manifests in git, so a rebuild has a step that is not declarative. A
`DATABASE_URL` reaches a pod as an environment variable, so a changed password
needs a restart. It is not yet checked whether the Secrets Store CSI driver in
the plan can supply CloudNativePG's Secrets: the driver creates a Kubernetes
Secret only while a pod mounts it, and the operator mounts none. This is to be
settled before Phase 5.

## 33. The catalog role and database are left to the cluster's bootstrap

**Decision.** `catalog` and its owner role are created by the Cluster's
`bootstrap.initdb`, with the password from `pg-catalog`. They have no
`DatabaseRole` or `Database` object; the other five services each have both.

**Why.** The operator already keeps the owner's password in line with
`pg-catalog` every time it reconciles the Cluster. A `DatabaseRole` for an
existing role takes it over and resets every attribute it does not list, and
two controllers would then manage one password. A `Database` object would add
nothing to a database that already exists. Making `catalog` the bootstrap
database also avoids the default `app` database and role, which nothing uses.

**Cost.** `catalog` is managed differently from the other five, which has to
be remembered when looking for it: `kubectl get databaserole,database` lists
five of each, not six. The bootstrap runs only once, so the `pg-catalog`
Secret must exist before the Cluster is first applied.

## 34. Pods in `ticketdrop` must run as non-root, enforced by Pod Security Admission

**Decision.** The `ticketdrop` namespace, where the nine services run, carries
the label `pod-security.kubernetes.io/enforce: restricted`. Kubernetes refuses
any pod there that does not set `runAsNonRoot: true` and a `seccompProfile` of
`RuntimeDefault` (pod level), and `allowPrivilegeEscalation: false` and
`capabilities.drop: ["ALL"]` (container level). Only `enforce` is set, with no
pinned version, so it follows the cluster's current rules.

**Why.** The service images are already built to run as a non-root user,
distroless `nonroot` with UID 65532, so the rule costs them nothing; it turns
a property of the images into one the cluster checks. A pod that asks for
root, or a chart that leaves out the security settings, is refused when it is
created, not found later. The refusal was seen: a plain `nginx` pod, which runs
as root, was rejected (`docs/evidence/phase-2/02-restricted-rejects-root-pod.txt`).
The image's `USER` alone is not enough: Pod Security reads only the pod spec,
so the gateway image, which does run as 65532, was also refused until the
four settings were written into the pod.

**Cost.** Every pod in the namespace, including throwaway test pods, has to
carry the four settings. `runAsNonRoot` can only be checked for an image whose
user is a number; one with a user name needs `runAsUser` as well. A
read-only root filesystem is not part of `restricted`, so it is not enforced
here and has to be set by the chart if it is wanted. With `enforce` only,
there is no warning before a pod is refused. The rule covers only
`ticketdrop`: `data` is not enforced (entry 27), and `cnpg-system` is (entry
30).

## 35. The services are installed from one shared Helm chart, one release per service

**Decision.** `charts/service` in the GitOps repository is the only chart for
the nine services. Each service is its own release, named after the service
(`helm install orders charts/service -n ticketdrop -f
charts/service/values/values-orders.yaml`). `values.yaml` holds defaults
safe for every service; `values/values-<service>.yaml` holds only what
differs. Names, labels and the image (`ticketdrop/<release>:dev` unless set)
come from helpers in `templates/_helpers.tpl`. The selector uses only
`app.kubernetes.io/name`. The namespace comes from `helm -n`, not the chart.
A service's database Secret is named in `databaseSecret` and loaded with
`envFrom`; when it is empty, as for gateway, web and notifications, the pod
refers to no Secret. Every container sets a read-only root filesystem besides
the settings Pod Security requires (entry 34).

**Why.** A release per service can be upgraded, rolled back and inspected
(`helm history orders`) without touching the other eight, and maps onto one
ArgoCD Application per service in Phase 3. A first version put all nine
services in one release and looped over them in the templates; it was replaced
before it was installed; the chart now lints clean
(`docs/evidence/phase-2/06-helm-lint-clean.txt`). A Deployment's selector
cannot change once it exists,
so a label that may change, such as a version, kept out of it does not break a
later `helm upgrade`.

**Cost.** Nine releases to install and track instead of one. A template
change reaches every service at its next upgrade, so a mistake in the chart is
a mistake in nine places. Whether the chart fits services that serve only on
the admin port (payments, fulfillment, notifications, scheduler) is tested in
step 7; the `http` port is optional (entry 38). How environments are separated,
Helm values files per environment or Kustomize overlays on the rendered
output, is not decided here: there is only the local environment so far.

## 36. Pods stop with a 5s delay inside a 40s grace period, and get 80s to start

**Decision.** The chart sets `SHUTDOWN_DELAY=5s` and
`terminationGracePeriodSeconds: 40`, and leaves `SHUTDOWN_TIMEOUT` at its 25s
default. All three probes use the admin port (9090): startup and liveness ask
`/healthz`, readiness asks `/readyz` every 2s. The startup probe allows
2s × 40 = 80s. Each container requests 50m CPU and 64Mi of memory, with no
limits.

**Why.** The delay keeps the pod serving while its endpoint is removed from
the Service, so requests already on their way are answered. 40s is more than
5s + 25s, so Kubernetes does not send SIGKILL while the workers stop. The
admin server opens only after a service has waited up to 60s for Postgres and
run its migrations, so the startup probe has to outlast that, and it keeps
liveness from restarting a pod that is still booting. Seen on orders: ready
within a second of starting, and when its pod was deleted it logged
`shutdown signal received` with `delay=5s` and `stopped` 5s later, with no
timeout warning (`docs/evidence/phase-2/06-orders-shutdown-in-order.txt`).
The drain and the worker stops log only when one runs late, and the exit code
is not in the capture; a clean exit is inferred from `stopped` with no SIGKILL.

**Cost.** Every pod takes at least 5s to stop, which slows rollouts. A
service that hangs in a way `/healthz` cannot see is not restarted. The
resource requests are placeholders, not measured; without limits a pod can
use more than it asked for. With no queue backlog the drain was instant, so
how long a busy pod takes to stop has not been seen.

## 37. The chart pulls images `IfNotPresent` locally

**Decision.** `image.pullPolicy` defaults to `IfNotPresent`, with the `dev`
tag from entry 26.

**Why.** There is no registry locally, so the image has to be the one already
on the node. Docker Desktop's cluster uses the host's image store: the orders
pod ran `ticketdrop/orders:dev` as built by `make up`, which settles the
question left open in entry 26.

**Cost.** A rebuilt image with the same `dev` tag is not picked up by a
running Deployment, because the pod spec does not change; the pod has to be
deleted or the Deployment restarted. `Always` cannot be used locally. The
policy is to be looked at again when images come from ECR in Phase 4.

**Superseded in part.** The policy stands; the reason above was wrong. On 17
November 2026 a rebuilt `inventory:dev` and a `rollout restart` still left the
pods on the old code (TROUBLESHOOTING 8). The node, `desktop-control-plane`,
has its own containerd image store, separate from the host's, and nothing
copies a rebuild into it. So a restart is not enough: the image has to be
loaded into the node first (`docker save ... | docker exec -i
desktop-control-plane ctr -n k8s.io images import -`), and the restart after
that is what picks it up. Why the orders pod ran the `make up` build when this
entry was written is not known. `IfNotPresent` is still right, because there
is no registry to pull from, and it is what lets a loaded image be used.

## 38. A service turns off the chart's `http` port with `http: null`

**Decision.** `ports.http` defaults to 8080 in the chart's `values.yaml`. A
service with no app server sets `ports: {http: null}` in its values file, and
the templates then leave the `http` entry out of both the container's ports
and the Service, using `{{- with .Values.ports.http }}`. The `admin` port
(9090) is always present, so the Service always exists. Payments,
fulfillment, notifications and scheduler set `http: null`; web, gateway,
catalog, orders and inventory keep 8080.

**Why.** The four services pass no app handler to `service.Serve`, so nothing
listens on 8080 in their pods, and a port named there would point at nothing.
One key does the job: the number is both the setting and the switch, where an
`enabled` flag beside it could disagree with it and `0` is not a port. The
Service stays because Prometheus scrapes `/metrics` on the admin port through
it. Checked with `helm template`: orders renders exactly as before, and with
`ports.http=null` both the Deployment and the Service carry only `admin`;
`helm lint` and a server-side dry run of the payments objects pass.

**Cost.** Leaving `http` out of a values file does not remove it: Helm merges
the file over the defaults, so the service still gets 8080. Only an explicit
`null` deletes a default, which is easy to miss. The number labels the port
only; the app listens on `HTTP_ADDR`, so changing the number in values
without setting `HTTP_ADDR` sends the Service's traffic to a port nothing
listens on.

## 39. A service with more than one replica gets a PDB of `maxUnavailable: 1`

**Decision.** The chart's `templates/pdb.yaml` renders a `policy/v1`
PodDisruptionBudget only when `replicaCount` is above 1. It sets
`maxUnavailable` from `pdb.maxUnavailable` (default 1), selects on the same
`service.selectorLabels` as the Deployment, and sets
`unhealthyPodEvictionPolicy: AlwaysAllow`.

**Why.** A drain, or later Karpenter consolidating nodes, evicts pods through
the eviction API, which honours the budget, so a two-replica service keeps
one pod serving while the other moves. A budget on one replica either
protects nothing (`maxUnavailable: 1`) or blocks every drain
(`minAvailable: 1`), so none is rendered. A whole number is used because a
percentage rounds, which on two or three replicas gives a different number
than intended. `AlwaysAllow` lets a drain evict a pod that is not ready,
since a crash-looping pod serves nothing and would otherwise stall the drain.
Checked with `helm template`: no PDB at one replica, and at two its
`matchLabels` equal the Deployment's; lint and a server-side dry run of all
nine services pass.

**Cost.** The budget guards only voluntary evictions: a node failing, or
`kubectl delete pod`, ignores it. A service left at one replica has no
protection and drops traffic while its pod moves. Because of `AlwaysAllow`,
a drain during a rollout can evict a new pod that has not passed readiness yet.

## 40. Replicas spread by hostname as a preference locally, by zone on EKS

**Decision.** The Deployment carries one `topologySpreadConstraints` entry
from `topologySpread` in values: `maxSkew: 1`, selecting on
`service.selectorLabels`, with `matchLabelKeys: [pod-template-hash]`. The
chart default is `topologyKey: kubernetes.io/hostname` with
`whenUnsatisfiable: ScheduleAnyway`. On EKS it is to be
`topology.kubernetes.io/zone` with `DoNotSchedule`, set by that environment's
values. How the environment values are layered is not decided yet.

**Why.** Two replicas on one node, or in one zone, go down together, which
defeats the PDB in entry 39. The local cluster has one node, labelled with a
hostname and no zone. Under a `DoNotSchedule` constraint a node without the
key's label is not eligible at all, so a zone key would leave every pod
Pending here, and hostname with `DoNotSchedule` would allow only one replica.
`ScheduleAnyway` makes the spread a scoring preference, so both replicas still
land. `pod-template-hash` makes a rolling update count only the new
ReplicaSet's pods. Locally this only proves the block renders and the pods
schedule.

**Cost.** Locally the spread does nothing, so an error in the zone setting
will first show on EKS. On EKS `DoNotSchedule` by zone leaves a replica
Pending whenever no zone has room, instead of crowding one zone. Karpenter
then has to bring up a node in the right zone.

## 41. Six services run two replicas; the three queue consumers run one

**Decision.** Web, gateway, catalog, orders, inventory and scheduler set
`replicaCount: 2` in their values files, which also gives each a PDB (entry
39). Payments, fulfillment and notifications keep the chart default of 1.

**Why.** The first five answer HTTP requests, so with one pod a drain or a
crash is an outage for callers; two replicas behind the PDB keep one serving.
The scheduler runs two so a standby is ready to take the advisory lock when
the leader goes; only the leader acts (`scheduler_leader` 1 on one pod, 0 on
the other, in `07-scheduler-one-leader.txt`). The three consumers serve no
requests: while their pod is away, messages wait in SQS and are processed
when it returns, so a gap is a delay, not an error. Fulfillment's replica
count is to be handed to KEDA, which scales it on queue depth (step 10).
Evidence: `docs/evidence/phase-2/07-nine-services-ready.txt` (15 pods Ready,
six PDBs each allowing one disruption) and `07-order-ticketed-shopfront.png`
(an order through the shopfront ending confirmed).

**Cost.** Six extra pods on a single node, all requesting CPU and memory. On
one node the second replica does not survive the node itself failing; that
needs the zone spread on EKS (entry 40). A consumer with one replica falls
behind during a drain or a crash, and payments' delay holds tickets that
much longer.

## 42. Gateway API CRDs: Standard v1.6.3, vendored, applied server-side

**Decision.** The Gateway API CRDs are the Standard channel of release
v1.6.3, downloaded unchanged into
`ticketdrop-gitops/platform/gateway-api/standard-install-v1.6.3.yaml`
(sha256 `356c2b8e286a964dc20995435659ad1095386329974793af10bbfe3eff977fe5`)
and applied with `kubectl apply --server-side`. They are installed on their
own, before Traefik, and not by the Traefik chart. The file holds ten CRDs
(GatewayClass, Gateway, HTTPRoute, GRPCRoute, ReferenceGrant,
BackendTLSPolicy, ListenerSet, TCPRoute, TLSRoute, UDPRoute) and the
`safe-upgrades` ValidatingAdmissionPolicy with its binding.

**Why.** The CRDs are a cluster-wide API that any controller reads, so they
should not be installed or removed with one controller; the Traefik chart no
longer ships them for that reason. Traefik v3.7's Gateway provider is tested
against Standard v1.6.3, and Standard is the stable set; only HTTPRoute is
needed. Keeping the file in the repo makes Git the record of what is in the
cluster, which is what ArgoCD will sync in Phase 3, turns an upgrade into a
diff, and lets a rebuild work without GitHub. A plain `kubectl apply` stores
the whole object in the `last-applied-configuration` annotation, which is
capped at 262144 bytes; the HTTPRoute CRD is about 429 KB, so only a
server-side apply fits. Evidence:
`docs/evidence/phase-2/08-gateway-api-crds.txt` (checksum, apply output, all
ten CRDs at `v1.6.3`/`standard`, Established).

**Cost.** A 1.17 MB generated file in the repo that must never be edited by
hand. Upgrades are manual and must move with the Traefik version. Deleting
the CRDs deletes every Gateway and HTTPRoute in the cluster, and deleting the
namespaces does not remove them. ArgoCD will need `ServerSideApply=true` for
this file. `safe-upgrades` refuses experimental CRDs over these and any
version below v1.5.0 until it is deliberately removed.

## 43. Traefik's CRD provider is off; routing uses only the Gateway API

**Decision.** `platform/traefik/values.yaml` sets
`providers.kubernetesCRD.enabled: false`, so Traefik does not read its own
IngressRoute and Middleware objects. The chart's Traefik CRDs are left out with
`--skip-crds`.

**Why.** The chart turns this provider on by default, which would leave two
routing APIs in the cluster. Routes here are HTTPRoutes (entry 42), a standard
that other controllers also read, so they should carry over to EKS unchanged;
IngressRoutes work only with Traefik. With the provider off, nothing would use
the chart's 25 Traefik CRDs, and Helm never upgrades CRDs it installed that way.

**Cost.** Traefik Middlewares, such as rate limiting or header rules, are not
available as Traefik objects. Using one means turning the provider back on and
applying its CRDs from a pinned file.

## 44. Traefik comes from its official chart, pinned, in a `restricted` namespace

**Decision.** Traefik is Helm release `traefik` from `traefik/traefik` chart
42.1.3 (Traefik v3.7.16), with values in `platform/traefik/values.yaml` in the
GitOps repo. Its namespace, `traefik`, is declared in `platform/namespaces.yaml`
and enforces the `restricted` Pod Security level.

**Why.** Traefik v3.7 is the version the Gateway API CRDs in entry 42 are tested
against, and a pinned chart installs the same thing on a rebuild. The chart's
default security contexts already meet `restricted` (non-root UID 65532, seccomp
`RuntimeDefault`, no privilege escalation, all capabilities dropped, read-only
root filesystem), so the level costs no overrides. Declaring the namespace in
the file, instead of `--create-namespace`, keeps its label in Git. Evidence:
`docs/evidence/phase-2/08-traefik-installed.txt` (pod 1/1, GatewayClass
`ACCEPTED True`, the Gateway provider started, no error lines in the log).

**Cost.** The chart is bumped by hand and has to stay in step with the CRDs. The
log carries `aliasHeadersStrategy` warnings for each entrypoint, about headers
reaching backends that derive variable names from header names; the default was
left as it is.

## 45. Traefik reads only the Gateway API, and the chart's other routing is off

**Decision.** Beyond the CRD provider (entry 43), the values turn off
`providers.kubernetesIngress` and `ingressClass`, and set `gateway.enabled:
false`. `gatewayClass` stays on, which creates GatewayClass `traefik`.
`experimentalChannel` stays `false`. `api.dashboard` is `true`, and no route
points at it.

**Why.** Ingress is an older API nothing here uses, and an IngressClass with
nothing behind it is noise. The chart's own Gateway is off because the Gateway is
written by hand in the next task, so its listener and the namespaces it admits are
in a file. The GatewayClass names the controller and carries no configuration
worth owning, so the chart can keep it. Experimental mode would make Traefik look
for kinds the Standard CRDs do not all carry.

**Cost.** Nothing answers until the Gateway and HTTPRoutes exist: `localhost:8088`
returns Traefik's own 404. The dashboard can be reached only by port-forward, and
routing it through the Gateway later would make it public.

## 46. The public port is 8088, Traefik listens on 8000, and HTTPS is not exposed

**Decision.** `ports.web.exposedPort` is 8088 and `ports.web.port` stays 8000.
`ports.websecure.expose.default` is `false`. `ports.traefik` is 8080 inside the
pod and is not exposed. The Service is a `LoadBalancer` with the default
`externalTrafficPolicy: Cluster`. The Gateway listener has to use 8000, the
entrypoint inside the pod, not the Service's 8088.

**Why.** 8080 is already taken on the host, and the host's unprivileged port range
starts at 1024, so the chart's defaults of 80 and 443 were ruled out without being
tried. There is no TLS locally. 8000 is the chart's default; `web` cannot share
8080 with the `traefik` entrypoint in one pod. `Cluster` is the default, and with
one node `Local` would have nothing to choose between.

This settles how Docker Desktop's kind-based cluster exposes a LoadBalancer, as
observed in `docs/evidence/phase-2/08-loadbalancer-first-address.txt`: the Service
received an address about a second after the install (`EnsuredLoadBalancer`),
`172.18.0.5` with `ipMode: Proxy`, and the host listens on `0.0.0.0:8088`.
`curl localhost:8088/` gets Traefik's 404. `curl 172.18.0.5:8088/` from the host
times out, so the EXTERNAL-IP is not the address to use here; `localhost` is. What
holds the host port was not identified. A LoadBalancer on this cluster can be
reached without a port-forward, so no NodePort fallback is needed.

**Cost.** The port is bound on all host interfaces (`0.0.0.0`), so with no firewall
rule the shop is open to the local network. Any other LoadBalancer Service on this
cluster needs a different free port. On EKS the port and the address both change,
and HTTPS comes with a certificate. The capture was taken about five minutes after
the install, not during it; it rests on the Service's events and status.

## 47. Traefik runs one replica, with limits as well as requests, and access logs on

**Decision.** `deployment.replicas` is 1. Traefik requests `100m` CPU and `128Mi`
of memory and is limited to `500m` and `512Mi`. `accessLog.enabled` is `true`, and
both the access log and the Traefik log are JSON at level `INFO`.

**Why.** One local node gains little from a second replica, and the chart's PDB is
off. The chart's default of no requests would break the rule that every container
has them. The limits stop one component from taking the laptop's resources. An
access log line per request shows which router and backend answered, which is how
a routing problem gets diagnosed here.

**Cost.** One replica means the only way in goes down during a Traefik restart or a
drain, so EKS needs two or more with a PDB. The CPU limit differs from the nine
services and the CloudNativePG operator, which have none (entries 30 and 36): under
load Traefik is throttled at half a core, so a load test can measure that limit and
not the services behind it. Access logs add a line per request, which adds up
during a load test.

## 48. One Gateway in `traefik` admits routes from `ticketdrop` only, through one HTTPRoute

**Decision.** Gateway `ticketdrop` lives in the `traefik` namespace with one HTTP
listener on port 8000 and no hostname. Its `allowedRoutes` uses a `Selector` on
`kubernetes.io/metadata.name: ticketdrop`. One HTTPRoute, also named `ticketdrop`,
lives in the `ticketdrop` namespace with two rules: `PathPrefix /v1` goes to Service
`gateway` on 8080, and `PathPrefix /` goes to Service `web` on 8080. Both files are
in `platform/routes/` in the GitOps repo.

**Why.** The listener port has to be the `web` entrypoint inside the Traefik pod
(entry 46), not the Service's 8088. With no hostname the listener answers
`localhost`. The Gateway is the platform's front door and the routes belong to the
app, so they sit in their own namespaces, and a `Selector` admits only the namespace
that should publish through it, where `All` would admit any. `/v1` goes to the API
gateway, not to a service directly, so only the routes it lists are reachable: in
`docs/evidence/phase-2/08-routes-through-gateway.txt`,
`/v1/drops/x/availability` gets inventory's JSON 404, and `/v1/healthz` gets a plain
404 from the gateway, which Traefik's access log confirms. The most specific match
wins whatever the order, so `/v1` is never taken by `/`. One route with two rules is
fewer objects than two, and both paths change together. `08-shopfront-through-gateway.png`
shows the shopfront through this path.

**Cost.** Every path shares one route object, so a bad edit can affect both, and its
status does not separate them. The listener has no hostname and no TLS; EKS needs
both, and the listener's port changes with the entrypoint. A new namespace that
publishes routes needs the selector changed. The Gateway and the route need
`kubectl apply` by hand until ArgoCD syncs them in Phase 3.

## 49. NetworkPolicy is proven on the local cluster, not left for EKS

**Decision.** Docker Desktop's cluster enforces NetworkPolicy in both directions,
so the step 9 policies are written and proven here rather than written blind and
proven only on EKS. This settles the open question in the Phase 2 workbook.

**Why.** In `docs/evidence/phase-2/09-networkpolicy-enforcement-test.txt`, two pods
in a scratch namespace `netpol-test` first reached goaws (`10.244.0.7:4100`) and a
test server (`10.244.0.25:8000`) with a new TCP connection each time (`exit=0`). A
policy selecting every pod with `policyTypes: [Egress]` and no rules made the goaws
probe time out (`exit=124`); deleting it brought `exit=0` back. A policy with
`policyTypes: [Ingress]` and no rules made the server probe time out while the
client's egress to goaws still worked; deleting it brought the server back. The
enforcer is kindnet's `kube-network-policies` controller (image
`kindest/kindnetd:v20260820-69b56db7`, Kubernetes v1.36.4), whose log reports
"Policy engine is ready". A blocked connection timed out after the probe's three
seconds instead of being refused, so this enforcer drops packets.

**Cost.** The proof is of kindnet, not of the plugin EKS will run, so the policies
must be proven again there; on EKS, enforcement depends on how the cluster's network
plugin is configured. Only new connections were tested: whether a connection opened
before a policy survives it was not, so after a policy change the pods are restarted
before anything is called proven. A blocked call fails by timing out, so a missing
rule shows up as a slow failure rather than a fast refusal. The `kubectl describe`
output of the two test policies was not captured; the policy files themselves were
throwaway files in the GitOps repo's ignored `scratch/`. A pod's first moments
were not tested either, and are not policed: a pod that calls out the moment it
starts gets through (TROUBLESHOOTING 18).

## 50. Each service's NetworkPolicy comes from the chart; default-deny and DNS are plain manifests

**Decision.** `charts/service/templates/networkpolicy.yaml` renders one
NetworkPolicy per release, named after the service. Each `values-<svc>.yaml`
names its peers under `networkPolicy`: `callers` and `calls` are services in
`ticketdrop`, and `externalCallers` and `externalCalls` are keys of
`networkPolicy.external` in the chart's `values.yaml`, which defines `traefik`,
`postgres` and `goaws` by namespace, pod labels and port. The two policies that
select every pod in `ticketdrop`, `default-deny` and `allow-dns`, are plain
manifests in `platform/network-policies/` in the GitOps repo.

**Why.** A service's connections are reviewed next to the env vars that make
them, and are installed and removed with its release; a new service gets its
policy from its values file. The peers are named, not worked out from
`databaseSecret` or `AWS_ENDPOINT_URL`, so the intent can be read in the values
file and the destinations can change per environment without touching the
template. A policy that selects the whole namespace cannot come from the chart:
nine releases would render the same object, and Helm refuses an object another
release owns (known Helm behaviour, not tried here). `default-deny` must also
exist with no release installed, because it covers pods no chart creates. A DNS
rule inside each service's policy was the alternative; it was not taken because
pods outside the chart, such as the step 9 test pod, would then have no DNS, and
a failed probe would show a missing lookup instead of a blocked connection. The
template refuses to render when callers are listed for a service with no `http`
port, or when a peer key is not in `external`; both were tried and fail with
that message.

**Cost.** The policies live in two places, and the chart's rules are read
through `helm template`, not as applied. The namespace-wide files are applied by
hand until ArgoCD syncs `platform/` in Phase 3. For payments, fulfillment,
notifications and scheduler the template writes `ingress: []`, which the API
server drops, so `kubectl diff` reports a change on those four (only
`generation`) when nothing would change.

## 51. Every pod in `ticketdrop` is denied by default, and each service may make and take only the calls it needs

**Decision.** `default-deny` selects every pod in `ticketdrop` for Ingress and
Egress with no rules. `allow-dns` lets every pod there send to CoreDNS
(`kube-system`, `k8s-app: kube-dns`) on 53 UDP and TCP. Each service's policy
isolates both directions and opens only these, on TCP:

| Service | May be called on 8080 by | May call |
|---|---|---|
| web | Traefik | gateway |
| gateway | Traefik, web | catalog, orders, inventory |
| catalog | gateway, scheduler | Postgres, goaws |
| orders | gateway | inventory, Postgres, goaws |
| inventory | gateway, orders, scheduler | Postgres, goaws |
| payments | nobody | Postgres, goaws |
| fulfillment | nobody | Postgres, goaws |
| notifications | nobody | goaws |
| scheduler | nobody | catalog, inventory, Postgres |

Services are called on 8080, Postgres on 5432 and goaws on 4100. Postgres is the
pods labelled `cnpg.io/cluster: pg` in `data`, goaws the pods labelled
`app: goaws` there, and Traefik the pods labelled
`app.kubernetes.io/name: traefik` in `traefik`. Each outside peer is one entry
holding both a namespace selector and a pod selector, and each outside
destination is its own rule with its own port. No rule opens the admin port,
9090. `data` and `traefik` have no policies.

**Why.** The table is the calls the services make: the URLs in their values
files, which ones have a database, and which use the event bus. A rule for the
whole of `ticketdrop` to reach `data` would let any pod there, a debug pod
included, reach Postgres, which is what step 9 sets out to prevent. The cluster
label, not `role=primary`, keeps the Postgres rule valid after a failover. A
namespace and pod selector in one entry must both match; as two entries they
would admit every pod in `data`. Ports in one rule apply to every peer in it, so
Postgres and goaws are separate rules. DNS is open to every pod, not only the
services, so a test pod fails on the connection and not on the lookup. The
admin port needs no rule because Kubernetes always admits traffic from a pod's
own node, which is where the kubelet's probes come from. The policies were
applied on 2026-11-13 in this order: `allow-dns` at 03:09:26Z, the nine service
policies through `helm upgrade` at 03:18:16Z to 03:18:19Z, and `default-deny` at
03:18:32Z, so no service was ever isolated without DNS. All nine Deployments
were then restarted, because only new connections were tested (entry 49); the
15 new pods became Ready with no restarts, which shows the probes on 9090 still
reach them.

**Cost.** Every new call between services needs a values change, and a
forgotten one shows up as a timeout, not a refusal (entry 49). Anything that
later scrapes `/metrics` on 9090 from another pod, such as Prometheus, needs an
ingress rule on every service. `data` stays open to other namespaces, such as
`traefik`, where Postgres is protected only by `pg_hba` and passwords (entry 28).
On EKS, Postgres and the event bus move outside the cluster, so the `external`
peers change. That the test pod is now refused Postgres and that an order still
completes has already been checked.

## 52. KEDA 2.21.0 runs in its own restricted namespace and watches only `ticketdrop`

**Decision.** KEDA is installed from the `kedacore/keda` chart, version 2.21.0,
as release `keda` in a new namespace `keda` labelled
`pod-security.kubernetes.io/enforce: restricted` (in `platform/namespaces.yaml`),
with `platform/keda/values.yaml`: `watchNamespace: ticketdrop`, `crds.install:
true`, one replica each of the operator and the metrics server, requests of
`100m` CPU and `100Mi` for the operator, metrics server and webhooks, and
`networkPolicy.enabled: false`. It was installed on 2026-11-14 at 05:19:01Z.

**Why.** Only `fulfillment` in `ticketdrop` is scaled, so the operator has no
reason to watch the rest of the cluster; all three Deployments run with
`WATCH_NAMESPACE=ticketdrop`. Its own namespace keeps it apart from the
services, as CloudNativePG and Traefik are (entries 30 and 44). The chart's pods
already set `runAsNonRoot`, `allowPrivilegeEscalation: false`, all capabilities
dropped and a `RuntimeDefault` seccomp profile, so they were admitted under
`restricted` with no values change, and a server dry run of the label on the
namespace reported nothing to change. One replica each is enough on one node. The
chart's own NetworkPolicy is off because `keda` has no default-deny: the operator
needs to reach goaws in `data` on 4100 and the API server, and nothing blocks
either (entry 51). After the install the external metrics API
`v1beta1.external.metrics.k8s.io` was `Available` and the six `keda.sh` CRDs
existed (`docs/evidence/phase-2/10-keda-installed.txt`).

**Cost.** A ScaledObject in any other namespace is ignored by this operator, so
scaling something outside `ticketdrop` needs a values change first. The operator's
ClusterRole still lists and watches Secrets in every namespace; `watchNamespace`
narrows what it acts on, not that grant. The CRDs are templates in this release, so
`helm uninstall keda` deletes them and every ScaledObject and TriggerAuthentication
with them. The values set requests only, so the chart's default limits apply: 1 CPU
and `1000Mi` for each of the three containers, unlike the nine services, which have
no CPU limit (entries 30 and 36), and Traefik's `500m` (entry 47). With one operator
replica, scaling stops while it restarts; it restarted once in its first two minutes
on install, and the cause was not captured then (entry 80 has it). The operator in `keda` has no
NetworkPolicy of its own, so on EKS, where `data` moves outside the cluster, its
route to the queue has to be opened and proven again.

## 53. With `autoscaling.enabled`, the chart leaves `replicas` out of the Deployment

**Decision.** The service chart has an `autoscaling.enabled` value, `false` by
default. `templates/deployment.yaml` writes `replicas: {{ .Values.replicaCount }}`
only when it is false. `values-fulfillment.yaml` sets it to `true`; the other eight
services are unchanged. `replicaCount` stays in the values and still decides the
PDB, so `fulfillment`, at the default 1, still has none (entry 39). The first
ScaledObject draft, which had a fixed name, no triggers and sat in `templates/`,
was moved out of the chart before this upgrade so no release rendered it.

**Why.** Once KEDA creates an HPA for `fulfillment`, the HPA owns the replica count.
A `replicas` line in the chart would set it back to 1 on every `helm upgrade`, and
the HPA would then scale it again; in Phase 3 ArgoCD would show it as drift. The
Kubernetes HPA documentation recommends removing `spec.replicas` from the manifest
for this reason. Renders of all nine releases before and after the change differ
only in `fulfillment`, by its `replicas: 1` line, and `helm lint` passes for all
nine. `helm upgrade fulfillment` on 2026-11-14 at 12:26:34Z (revision 3) left the
release manifest with no `replicas:` line, `spec.replicas` at 1, the Deployment's
`generation` at 2 and the same pod, `fulfillment-6b77c59747-mpfbc`, running with no
restarts (`docs/evidence/phase-2/10-chart-replicas-switch.txt`).

**Cost.** The Kubernetes documentation warns that removing `spec.replicas` can drop
a Deployment to 1 once; at 1 already, nothing moved here, but a service switched
over at more replicas would briefly lose pods. The API server still lists `helm` as
the manager of `spec.replicas`, from the 2026-10-28 install. That a later upgrade
leaves the count alone is expected from Helm 3's patching; it held for the two
upgrades after this one (entries 54 and 55), but neither ran while KEDA had
fulfillment above 1. For a scaled service `replicaCount` only decides the PDB,
which the comments in the values files state.

## 54. The scaler signs in with its own placeholder Secret, not the service's environment

**Decision.** With `autoscaling.enabled`, the chart renders a TriggerAuthentication
named after the release (`templates/triggerauthentication.yaml`). How it gets
credentials is `autoscaling.auth.provider`. With `secret`, the default, the chart
also renders a Secret `<release>-keda-aws` (`templates/keda-aws-secret.yaml`) with
`AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`, and the TriggerAuthentication maps
them to the scaler's `awsAccessKeyID` and `awsSecretAccessKey` with
`secretTargetRef`. With `aws`, it renders `podIdentity.provider: aws` and no Secret,
for an IAM role on EKS. Any other value fails the render. The values are the
placeholders `local` and `local`, committed to git.

**Why.** goaws accepts any credentials, but KEDA's SQS scaler will not run without
some. A TriggerAuthentication can also read `env` from the target's container, and
the KEDA 2.21.0 source (`pkg/scaling/resolver/scale_resolvers.go`) reads that from
the Deployment's pod template, so it would work at 0 replicas. It was turned down
because resolving `env` also reads the container's `envFrom`, which for
fulfillment is the `fulfillment-db` Secret: the operator would read the database
password to find two placeholders. A separate Secret also keeps the scaler's
identity apart from the service's, which on AWS are two roles: the operator only
reads queue attributes, fulfillment receives and deletes messages. The placeholders
go in git because they are not secrets: the same `local` values are already in
every service's values file, and on EKS no Secret is rendered. Upgrade to revision 4
on 2026-11-14 at 14:10:18Z: the TriggerAuthentication listed secret
`fulfillment-keda-aws`, the operator logged `New TriggerAuthentication configured`,
the Secret showed two 5-byte keys, and the fulfillment pod was not restarted
(`docs/evidence/phase-2/10-trigger-auth.txt`). That the credentials work was shown
when the ScaledObject read the queue (entry 55).

**Cost.** The placeholders now appear twice, in fulfillment's env and in the
Secret. The line is that a real credential never goes in values; Helm also stores
each revision's values in its `sh.helm.release.v1.*` Secrets, so one put there by
mistake would stay in the release history. KEDA puts `finalizer.keda.sh` on the
TriggerAuthentication, so if KEDA is removed while it exists, deleting it may hang
until the finalizer is removed by hand; this is inferred and was not tried. The
`aws` provider has only been rendered, not run.

## 55. Fulfillment scales from 0 to 5 at 100 messages a pod, polled every 5 s, back to 0 a minute after the queue empties

**Decision.** `templates/scaledobject.yaml` renders a ScaledObject named after the
release when `autoscaling.enabled` is true, targeting its Deployment with one
`aws-sqs-queue` trigger that uses the TriggerAuthentication of entry 54. The
defaults in `values.yaml` are `minReplicaCount` 0, `maxReplicaCount` 5,
`pollingInterval` 5, `cooldownPeriod` 60, a scale-down stabilization window of 30 s,
a fallback of 1 replica after 3 failed reads, `queueLength` 5 and
`activationQueueLength` 0; `queueURL` is required and `endpoint` is set only for an
emulator. Fulfillment sets the goaws queue URL and endpoint as plain text and
`queueLength` 100. Every trigger value is quoted.

**Why.** One fulfillment pod handles about 20 orders a second (4 handlers at 200 ms),
so 100 messages is about 5 s of work per pod. Five pods at 50m CPU and 64Mi each fit
the one node easily. A single waiting order should start a pod, so activation is 0.
The 30 s default polling would add up to 30 s before the first pod; the default
300 s cooldown and HPA window would keep pods for five minutes after the work. The
queue URL is text, not `queueURLFromEnv`, for the same reason as entry 54. Upgrade to
revision 5 on 2026-11-14 at 16:11:34Z, with an empty queue: KEDA took fulfillment
from 1 to 0 in 6 s, the ScaledObject was `READY True`, and the HPA
`keda-hpa-fulfillment` read metric `s0-aws-sqs-fulfillment-events` at `0` from
goaws (`docs/evidence/phase-2/10-scaledobject.txt`). In the proof run on
2026-11-14 at 16:17Z, 1,500 orders through port 8088 started the first pod 3 s
after the orders began and had it Ready at 6 s. The backlog peaked at 243, which
gave 3 replicas. The last pod was gone 61 s after the queue emptied, and nothing was
pending or dead-lettered (`docs/PROOF.md`,
`docs/evidence/phase-2/10-fulfillment-scale-0-n-0.txt`). This settles the
workbook's open question: KEDA's SQS scaler reads queue depth correctly from goaws.

**Cost.** Each read of the queue is an SQS request on AWS, so a 5 s poll is about
17,000 requests a day for one queue, idle or not. Short windows mean more pods
started and stopped for a bursty load. The first order after a quiet minute waits
for a pod to start, about 6 s here. The maximum of 5 was never reached, because the
backlog is limited by how fast payments and inventory pass orders on, which was not
measured. The fallback has not been tested, and the KEDA documentation does not say
whether it starts a pod from 0, so if goaws cannot be read while fulfillment is at 0,
orders may wait with no pod to handle them. At 5 pods, fulfillment's connections to
the one Postgres instance (`max_connections` 100) grow with them; this was not
measured. The queue URL is written twice, in the env and in the trigger.

## 56. Inventory grants holds in batches, many in one transaction

**Decision.** Each `inventory` pod runs one batcher (`RunBatcher`, a worker).
A hold request waits for it. The batcher takes every request that queued up
while its previous transaction was committing, up to 500, and answers them all
with one transaction: it locks each tier's stock row with `SELECT ... FOR
UPDATE`, decides in arrival order which requests fit (`allocate`), inserts the
granted holds in one statement, and subtracts their total in one `UPDATE`. A
request whose caller has already given up is skipped before anything is
taken. The HTTP API is unchanged, and so is an order asked for twice: it gets
the hold it already has.

**Why.** The load test showed the cause of the failures at 1,000 customers:
each hold was its own transaction, and each one kept the tier's row locked
until its commit had been flushed to disk, so holds went through one flush at
a time (entry 16). Most customers' hold calls then passed `orders`' 2-second
timeout and they were told the box office could not be reached while tickets
were left. Batching makes one lock and one flush serve a whole batch. It keeps
Postgres as the only store and keeps the guarantee where it was, in the row
lock and the CHECK. The alternatives were Valkey in front of Postgres (a new
component to run, and code to keep two stores agreeing after a crash),
splitting each tier over several rows (a request can fail on one row while
tickets remain on another), and accepting the ceiling. On compose, with 2,000
customers, refused buys went from 1,456 to 0 and the p95 buy time from 2,013
ms to 33 ms; 4,000 customers passed with a p95 of 177 ms
(`docs/PROOF.md`, 17 November 2026).

**Cost.** One batch is one transaction, so a database error fails every
request in it, not just one. When it is quiet a batch is a single request and
nothing waits; under load a request waits for the batch before it to commit.
The batcher is one goroutine per pod, so a pod grants one batch at a time.
More code sits between a request and the row than one `UPDATE` did, and most
of it is only exercised against a real database by the checks, not by unit
tests. Measured on compose only: the Docker Desktop cluster was still running
the previous image (TROUBLESHOOTING 8).

## 57. Each service's connection pool has a fixed size, set per pod

**Decision.** `db.Connect` takes a pool size, read from `DATABASE_MAX_CONNS`
by the six services with a database; 0 or unset keeps pgx's default. Each
service's values file sets it, and compose sets the same numbers. With every
pod at its most, the pools add up to 83 of the 97 connections Postgres allows
(`max_connections` 100, 3 reserved for the superuser):

| Service | Pool per pod | Pods at most | Connections |
|---|---|---|---|
| orders | 10 | 2 | 20 |
| inventory | 8 | 2 | 16 |
| catalog | 8 | 2 | 16 |
| payments | 5 | 1 | 5 |
| fulfillment | 4 | 5 (KEDA's maximum) | 20 |
| scheduler | 2, plus the leader lock's connection | 2 | 6 |

The 14 left over are for `psql`, the checks' SQL and a pod that is starting
while the one it replaces has not yet closed its connections.

**Why.** At 2,000 customers on the cluster the pools, each free to grow to 16
on a 16-CPU node, filled the server and `orders` was refused connections after
its holds were granted (TROUBLESHOOTING 9). The sizes follow what each pod does
at once: `orders` serves the buy and runs eight consumer workers, inventory
grants one batch at a time but also serves lookups, expiry and its consumer,
catalog serves the drop page, payments and fulfillment call the provider and
render outside their transactions, and the scheduler only ticks. The size is an
env setting rather than `pool_max_conns` in the URL because the URL is in a
Secret made by `db-secrets.sh`, and the size belongs with the replica count in
the values file. Raising `max_connections` only moves the limit, since KEDA
can add pods. A pooler (CloudNativePG's PgBouncer `Pooler`, or RDS Proxy on
AWS) is the answer when the pods outgrow one server's connections, at the
price of another component in the path.

**Cost.** The budget is kept by hand. A change to a replica count, KEDA's
`maxReplicaCount` or a new database service has to be checked against the
table, and nothing fails until a load finds it. A request that finds its pool
full waits for a connection instead of being refused, so a pool set too small
shows up as slower answers: in the 1,000-customer run catalog and inventory
sat at their caps (16 each over two pods) and the p95 buy time was 183 ms,
against 110 ms with the default pools. On EKS the server and its limit will be
different, so the numbers are to be done again in Phase 4.

## 58. Both repos require one check, `ci-ok`, on a PR into `main`, and CI starts on every PR

**Decision.** Each repo has one ruleset on its default branch
(`protect-app-main` and `protect-infra-main`, made on 18 November 2026): a
change reaches `main` only through a pull request, with no approvals needed
and no bypass actors, and the status check `ci-ok` must pass with the branch
up to date with `main`. Since 19 November both also block force pushes to
`main` and its deletion
([`00-rulesets-push-delete-blocked.txt`](evidence/phase-3/00-rulesets-push-delete-blocked.txt)).
Actions is limited to read-only tokens and SHA-pinned
actions in both repos. The app repo's workflow is `.github/workflows/ci.yaml`;
it starts on every pull request and every push to `main`, with no `paths:`
filter. The gitops repo gets its own workflow and its own `ci-ok` (steps 7
and 8).

**Why.** One required name per repo means a job can be added, renamed or
split without editing the ruleset. A required check whose workflow is skipped
by a `paths:` filter never reports and stays "Expected", which blocks the
merge, so the workflow always starts and decides what to build itself (entry
59). There is one reviewer, so an approval rule would only be clicked
through. Without the last two rules, anyone with write access could rewrite
or delete `main`, including commits that had passed CI, and the required
check would never see it.

**Cost.** The rulesets required `ci-ok` before any job of that name existed,
so neither repo can merge until it does (step 5). "Up to date" means every
merge first takes `main`'s latest commit and waits for CI again. With no
bypass actors, a bad commit on `main` can only be undone by a revert through
a PR, never by a force push, and changing that means editing the ruleset
first. A PR can change the workflow that judges it: the run uses the PR's own
copy of `ci.yaml`.

## 59. Which images to build is worked out by our own script, from what each Dockerfile copies

**Decision.** `.github/scripts/changed-services.sh <base> <head>` prints the
services to build as a JSON list, and the `build` job runs a matrix over it.
A change under `services/<name>/` builds that service; a change to `pkg/`,
`go.mod`, `go.sum`, `.dockerignore` or `.github/` builds all nine; anything
else builds none. With no usable base (an all-zero `before` on a new branch,
or a commit the clone does not have) it builds all nine. The services are
read from `services/*/Dockerfile` at `head`, so a new service is picked up and
a deleted one drops out. The Go checks (vet, gofmt, golangci-lint, tests with
`-race`, govulncheck) run on every change, whatever the list says.

**Why.** Each Dockerfile copies only `go.mod`, `go.sum`, `pkg/` and its own
`services/<name>/`, so those are the only paths that change an image. A
change to CI is proven on every image. A wrong "nothing changed" would let an
unscanned image through, while a wrong "everything changed" only costs
minutes, so doubt builds all. The script can be read and tested locally,
which `dorny/paths-filter` cannot, and it is one less third-party action
holding the token. One module means a change anywhere can break any service,
so the Go checks are not filtered. The cases were run on real and throwaway
commits ([`02-changes-local.txt`](evidence/phase-3/02-changes-local.txt)).

**Cost.** About 70 lines of shell to maintain, and a new kind of build input
means editing its `case`. A CI change, a new branch or a force push takes the
longest run. A docs-only PR still spends a few minutes on the Go checks.

## 60. Go 1.27.4 everywhere, and base images pinned by tag and digest

**Decision.** `go.mod` and all nine Dockerfiles moved from Go 1.27.1 to
1.27.4, and `golang.org/x/text` from v0.40.0 to v0.41.0. The build stage is
`golang:1.27.4-alpine@sha256:70bd7dd…` and the final stage
`gcr.io/distroless/static-debian13:nonroot@sha256:aafe993…`, each by tag and
digest. CI's setup-go reads the version from `go.mod`.

**Why.** govulncheck found 15 reachable vulnerabilities on 1.27.1, the newest
fixed in 1.27.4 (TROUBLESHOOTING 12). Moving `go.mod` and the images together
keeps CI's checks and the shipped binaries on the same Go. A tag can be
repointed, as Trivy's were in March 2026; a digest is exactly what was
scanned.

**Cost.** Each Go patch release touches 10 files, by hand until something
like Dependabot opens those PRs. Security fixes in a base image arrive only
when someone bumps its digest.

## 61. golangci-lint v2.14.0 with the standard linters, and ignored errors written out

**Decision.** `.golangci.yml` turns on the `standard` set (errcheck, govet,
ineffassign, staticcheck, unused) and the `std-error-handling` exclusion
preset, and excludes pgx's `Tx.Rollback` from errcheck. Any other error the
code ignores is ignored explicitly with `_ =`. CI runs the same version as
the laptop.

**Why.** The first run found 21 issues (TROUBLESHOOTING 13). Unchecked
`Close`, `Flush` and print calls, and a `Rollback` deferred after `Commit`,
have nothing useful to do with the error, so they are excluded once instead
of at every call. Everywhere else an ignored error is visible where it
happens. The same version means a clean run locally is a clean run in CI.

**Cost.** Stricter linters (gosec, revive) are not on. Fourteen calls in
`pkg/platform` and the services' code and tests now say `_ =`, and one unused
slice was removed from `stock/batch.go`.

## 62. Every action is pinned by SHA, and every tool by an exact version a little behind the newest

**Decision.** Each `uses:` is a full commit SHA with its tag in a comment,
and each was checked against its tag
([`01-actions-pinned.txt`](evidence/phase-3/01-actions-pinned.txt)); actionlint,
which also runs shellcheck on each `run:` block, finds nothing
([`01-actionlint-clean.txt`](evidence/phase-3/01-actionlint-clean.txt)).
golangci-lint is v2.14.0, govulncheck v1.9.0, setup-go v7.0.0, and the runner
`ubuntu-24.04`, not `ubuntu-latest`. A release less than about a week old is
not taken. The workflow's token can only read the repository, checkout keeps
no credential (`persist-credentials: false`), and no job holds a cloud
credential.

**Why.** A tag can be moved to other code; a SHA cannot, and the repo setting
`sha_pinning_required` refuses anything else. govulncheck v1.1.4 panics on Go
1.27 code (TROUBLESHOOTING 11). v1.10.0 and setup-go v7.1.0 were a day old
when chosen, and waiting lets a bad release be found and pulled first. A
fixed runner image changes only when the label does.

**Cost.** Fixes in the newest releases arrive later, and every bump is a
manual edit of SHA and comment. The runner label has to be moved before
GitHub retires it. buildx is pinned too (v0.38.2, entry 65).

## 63. Trivy runs from its image by digest and fails the build only on a fixable CRITICAL

**Decision.** Each built service's linux/amd64 image is written to a tar and
scanned with `aquasec/trivy:0.76.2@sha256:8f6bb94…`, run with `docker run`
rather than `aquasecurity/trivy-action`. HIGH and CRITICAL findings are
printed; the build fails only on a CRITICAL that has a fix
(`--ignore-unfixed`). The image is then built for linux/amd64 and linux/arm64
without pushing. The vulnerability database is cached once a day, and the
build cache is scoped per service.

**Why.** In March 2026 trivy-action's tags were repointed at an infostealer,
and the v0.69.4 binary was malicious (CVE-2026-33634); an image by digest is
exactly what was chosen. A gate that fails on findings nobody can fix only
teaches people to get around it. There is no registry yet, so the scan reads
a file, and the docker exporter can hold one platform only. arm64 is built
for Graviton nodes later; the Dockerfiles cross-compile, so no emulation is
needed. The database is about 1.7 GB and nine jobs would download it at once;
without separate scopes nine builds overwrite each other's cache. The orders
image scanned clean locally
([`04-build-scan-local.txt`](evidence/phase-3/04-build-scan-local.txt)).

**Cost.** A HIGH, or a CRITICAL with no fix, can ship. The arm64 image is not
scanned, so a finding only in its base layer would be missed. The database in
CI can be a day old. The first run of a day still downloads it in every job:
on PR #4 all nine missed the cache, one saved it and eight logged "Unable to
reserve cache"; the next run restored it in every job
([`02-changes-first-pr-run.txt`](evidence/phase-3/02-changes-first-pr-run.txt),
full log in [`02-changes-first-pr-run.log.gz`](evidence/phase-3/02-changes-first-pr-run.log.gz)).
The cache takes about 1.7 GB of the repo's 10 GB. There
is no `.trivyignore` yet; when one is needed, each line gets a reason and a
review date. A CVE published after the last merge is found by the weekly run
on `main` (entry 65), so it can be up to a week late.

## 64. `ci-ok` passes only when every job it needs passed, and only GitHub Actions may report it

**Decision.** Each workflow ends with a `ci-ok` job that `needs` every other
job and runs with `if: always()`. It reads the results through `env:` as
`toJSON(needs)` and passes only when each is `success`; in the app repo,
`build` may also be `skipped` when `changes` printed `[]`. Both rulesets
require `ci-ok` with `integration_id` 15368, the GitHub Actions app that
reported it on PR #4, where it first passed and the PR became mergeable
([`05-ci-ok-green.txt`](evidence/phase-3/05-ci-ok-green.txt),
[`05-ci-ok-source-github-actions.txt`](evidence/phase-3/05-ci-ok-source-github-actions.txt)).

**Why.** The ruleset needs one name that reports on every PR, and the matrix
job names change from PR to PR. Without `if: always()`, `ci-ok` is skipped
when a job it needs fails, and a skipped required check counts as passing.
Checking each result, rather than letting `needs` decide, also fails it on
`cancelled`, and stops a skipped `build` from passing when there was
something to build. The seven combinations were run through the same `jq`
before the job was trusted. A status check can be set by any app with access
to commit statuses; tying it to GitHub Actions means only a workflow run can
satisfy it.

**Cost.** One more job and a few seconds per run. The rule for `build` is
written out by hand, so a new job has to be added to `needs` and to the `jq`
in the same change, or it is not required. If the workflows ever move to
another CI system, the rulesets have to change with them.

## 65. Runs on `main` are grouped by commit, and `main` is rebuilt and scanned every Monday

**Decision.** The concurrency group is the PR number for a PR and the commit
SHA for anything else. A schedule (`23 3 * * 1`, Mondays 03:23 UTC) and
`workflow_dispatch` run the app workflow on `main`; with no base commit, the
changes job builds and scans all nine. setup-buildx installs buildx v0.38.2,
and build-push-action no longer uploads build records
(`DOCKER_BUILD_RECORD_UPLOAD: false`). The GitOps workflow uses the same
grouping and has `workflow_dispatch`.

**Why.** A group holds one running and one pending run, and a third arrival
cancels the pending one, whatever `cancel-in-progress` says. Grouped by
`github.ref`, three quick merges to `main` would have left the middle one
untested; the old comment claimed every run on `main` finished, which was
not true. A CVE published after the last merge would otherwise be found only
when someone next changes a service. A buildx left to the action changes on
the day a new release appears. The build records were 18 artifacts on the
first run, two per service, that nothing reads.

**Cost.** Two runs on the same `main` commit (a push and the schedule) can
run side by side. The weekly run uses runner minutes on a public repo, which
are free, and opens no issue when it fails: someone has to look at the
Actions tab or the notification email. A build record is no longer there to
download when a build needs debugging.

## 66. The GitOps repo is checked without a cluster by `scripts/validate.sh`, against schemas pinned to a commit

**Decision.** `scripts/validate.sh` runs `helm lint --strict` on the service
chart with each of the nine values files, then pipes each `helm template` into
kubeconform with `-strict` and Kubernetes 1.36.4, and does the same for the
manifests under `platform/` and for the CloudNativePG, KEDA and Traefik charts
rendered with this repo's values. The Kubernetes schemas come from
`yannh/kubernetes-json-schema` and the CRD schemas from `datreeio/CRDs-catalog`,
each at a fixed commit. CustomResourceDefinitions are skipped. Every check
runs even after one fails, and the script fails at the end if any did. CI's
lint job runs it, after shellcheck on every script that is run. helm v3.20.2
(the laptop's), kubeconform v0.8.0 and shellcheck 0.11.0 are downloaded by
`.github/scripts/install-tools.sh` and checked against a fixed SHA-256.

**Why.** A misspelled field is valid YAML: `helm lint` passed a chart with
`terminationGracePeriodSecond`, and kubeconform refused it in all nine
services, along with a misspelled `parentRefs` in the HTTPRoute, in one run
([`fail-7-kubeconform-misspelled-field.txt`](evidence/phase-3/fail-7-kubeconform-misspelled-field.txt)).
The clean run checks 117 resources in about 10 seconds
([`07-validate-helm-lint-kubeconform.txt`](evidence/phase-3/07-validate-helm-lint-kubeconform.txt)).
kubeconform's own default reads the Kubernetes schemas from `master`, so the
same commit could pass one day and fail the next. The CRD kind itself has no
schema, and the CRDs are upstream's files. Keeping the checks in `scripts/`
means the same command runs at home. The runner's own helm and kubectl move
with its image each week.

**Cost.** Only rendered output is checked. The chart has no
`values.schema.json`, so a misspelled values key is ignored without a word:
`--set replicaCont=3` still lints and renders `replicas: 2`. The CRD schemas
are the catalog's, not generated from the exact CRD versions this repo
installs, so a field that exists in one and not the other is caught only by
the kind job (entry 67). The schemas are fetched at run time, so the job needs
`raw.githubusercontent.com`. shellcheck publishes no checksum, so its hash was
taken from the release file on the day it was pinned.

## 67. Every GitOps PR installs the whole stack on a kind cluster in the runner, with the scripts used at home

**Decision.** The GitOps workflow's `kind` job checks out the app repo's
`main`, builds the nine `ticketdrop/<service>:dev` images, creates a kind
cluster from `kindest/node:v1.36.4@sha256:099e049…` (kind v0.33.0), loads the
images, and runs `scripts/rebuild.sh` unchanged with
`KUBE_CONTEXT=kind-ticketdrop`; `rebuild.sh` ends with `check.sh`.
cloud-provider-kind v0.12.0 (by digest, its Gateway API controller off) gives
Traefik's LoadBalancer Service an address, and a `kubectl port-forward` loop
gives `check.sh` the `localhost:8088` it calls. A last step starts a busybox
pod in `default` and one in `ticketdrop`, each waiting 5 s before calling
goaws: the first must get through and the second must not. The job has a
30-minute limit and, on failure, prints every pod, the latest events and each
service's last log lines.

**Why.** Lint and schemas (entry 66) cannot see a service that starts and then
crashes, a Secret that is missing, or an install order that only works on a
cluster that already has something in it. This proves an empty cluster comes
up from the two repos alone, using the same scripts as Docker Desktop, so a
fix in one place is a fix in both. Kubernetes 1.36.4 is what Docker Desktop
runs. Without a load-balancer controller `helm upgrade --wait` never returns
for Traefik, and a port-forward keeps `check.sh` unchanged where a
`GATEWAY_URL` setting would have changed it. NetworkPolicy enforcement was
checked rather than assumed (DECISIONS 49), and the check found the moment a
new pod is not policed (TROUBLESHOOTING 18). The third run passed: everything
Available in 99 s, 16 of 16 checks, the job in 3 min 27 s
([`08-kind-install-test.txt`](evidence/phase-3/08-kind-install-test.txt)).

**Cost.** About three and a half minutes on every GitOps PR. The images come
from whatever the app repo's `main` is at that moment, so a GitOps run can
pass today and fail tomorrow with no GitOps change, and an app PR never runs
this install test. `localhost:8088` reaches Traefik through the API server,
not through the LoadBalancer as on Docker Desktop, so the load-balancer path
is not tested. The nine images are built from scratch on each run, with no
cache shared with the app repo. The test cluster has one node and no
persistence beyond the run, so nothing about upgrades, data surviving a
restart or more than one node is shown.

## 68. One state bucket with a fixed name, holding its own state as well as every layer's

**Decision.** `terraform/bootstrap` creates one S3 bucket,
`ticketdrop-tfstate-kahmedt`, for the state of every layer, each under its own
key (`bootstrap/`, `foundation/`, `cluster/`) with `use_lockfile` locking. The
name has no account ID in it. Bootstrap's own state was applied locally once
and then moved into the bucket with `terraform init -migrate-state`. The
bucket has `prevent_destroy`, versioning, SSE-S3, all four public-access
blocks, a TLS-only policy, and a lifecycle rule that drops old versions after
90 days and clears the delete markers each run's `.tflock` leaves.

**Why.** With no account ID in the name, each layer's `backend "s3"` block is
committed whole: no `backend.hcl` to keep out of git, and no CI variable.
State in the bucket survives the laptop, where a local `terraform.tfstate`
would not. `prevent_destroy` matters twice: losing the bucket loses track of
everything, and a deleted bucket's name can be taken by anyone, along with
whatever an old backend block then writes to it. Applied on 23 November 2026,
six resources; the plan after the move changed nothing
([`03-bootstrap-apply.txt`](evidence/phase-4/03-bootstrap-apply.txt)).

**Cost.** The name is tied to the domain and must stay unique across all of
S3. Bootstrap's state lives in the bucket it describes, so rebuilding it in a
new account means commenting out the backend block for the first apply. Under
$0.01 a month, and the bucket stays up between sessions.

## 69. CI reaches AWS through GitHub OIDC and three roles, each trusting one exact `sub`

**Decision.** `terraform/live/foundation` holds what stays up between sessions:
GitHub's OIDC provider, three CI roles, nine ECR repositories
(`ticketdrop/<service>`, immutable tags, scan on push, the newest 30 tagged
images kept), and the hosted zone and budget, which were made in the console
and are imported, along with the OIDC provider. Each role's trust policy
requires `aud = sts.amazonaws.com` and one exact `sub` (`StringEquals`):

| Role | `sub` | Can do |
|---|---|---|
| `ticketdrop-ci-plan` | `repo:kingswanzy2020@84867045/ticketdrop@1402918619:pull_request` | `ReadOnlyAccess`, minus secret values, SSM parameters and `kms:Decrypt`; write and delete only `*.tflock` in the state bucket |
| `ticketdrop-ci-apply` | `…:environment:foundation-apply` | `ReadOnlyAccess`, plus writes to what this layer manages only: the OIDC provider, `ticketdrop-ci-*` roles (attaching `ReadOnlyAccess` and nothing else), `ticketdrop/*` repositories, the zone's comment and tags, budgets, and `foundation/*` state |
| `ticketdrop-ci-push` | `…:ref:refs/heads/main` | push to and read the nine repositories; nothing that deletes |

The layer is written inline, not as `terraform/modules/`: each piece is used
once.

*Amended 25 Nov 2026.* The subjects were first written in the old
`repo:OWNER/REPO:…` form, which would have refused every role: this repository
issues GitHub's immutable subjects (`use_immutable_subject: true` from
`gh api repos/kingswanzy2020/ticketdrop/actions/oidc/customization/sub`), which
carry the owner and repository IDs. The roles now trust that form, held in
`var.github_sub_prefix`, rather than switching the repository back to the old
one: a renamed or re-created repository with the same name cannot then take
the roles. The IDs are public.

**Why.** No AWS key is ever stored in GitHub; each run gets credentials for an
hour, for one repository and one kind of event. Fork PRs get no OIDC token, so
outsiders cannot reach even the plan role. The apply role trusts a GitHub
environment, limited to `main`, rather than `main` itself, because with a
`main` subject every job on main, the Monday scheduled run included, could
take it. The three policies passed IAM Access Analyzer with no findings, and
the first plan was 3 to import, 26 to add, 3 to change (tags only), 0 to
destroy.

**Cost.** The apply role can rewrite the `ticketdrop-ci-*` roles' inline
policies, so in principle it could widen itself; what prevents that is the
environment, `main` and the ruleset that requires a PR. A PR's plan can read
every resource's configuration in the account, and the state of every layer.
The budget's `metrics` is ignored rather than managed, since the provider
accepts it only with a `filter_expression`. Nothing here bills apart from the
zone's $0.50 a month and, from Phase 6, the images stored.

## 70. The merge applies a fresh plan made on `main`, not the plan reviewed on the PR

**Decision.** A PR that changes `terraform/live/foundation/` runs
`plan-foundation` as `ticketdrop-ci-plan`: the full plan goes to the run's log
and a summary of the changed resources to its job summary. The plan file is
thrown away with the runner. After the merge, `apply-foundation` runs in the
`foundation-apply` environment as `ticketdrop-ci-apply`, plans again against
`main`, and applies that plan in the same job. Only one apply runs at a time
(`concurrency: foundation-apply`), and only after the static checks pass.

**Why.** The ruleset requires a branch to be up to date before it merges, so
the PR's plan was made against the code that lands on `main`. The fresh plan
can differ only if something changed in AWS in between, such as an edit in the
console, and the apply job's log shows what it did. Applying the reviewed plan
instead would mean carrying the plan file from the PR run to the main run as
an artifact, and in a public repository an artifact can be downloaded by
anyone: the plan file holds the budget email in plain text.

**Cost.** What is applied is not byte for byte what was reviewed. A change made
in AWS between the PR's plan and the merge is applied, or undone, without
anyone reading it first. Nothing pauses the apply for approval: the
environment limits it to `main` and has no required reviewer, since one person
both reviews and merges.

## 71. The cluster's network has one NAT gateway, not one per zone

**Decision.** `terraform/live/cluster` builds a VPC, `10.40.0.0/16`, across
`us-east-1a`, `1b` and `1c` (`use1-az2`, `az4`, `az6` in this account; never
`1e`, which EKS refuses), with the `terraform-aws-modules/vpc` module pinned to
6.8.0. Each zone has a private `/19` for nodes and pods and a public `/24` for
load balancers. There is one NAT gateway, in `us-east-1a`, shared by all three
private subnets, and a free S3 gateway endpoint on their route tables. The
subnets carry the tags the load balancer controller and Karpenter look for
(`kubernetes.io/role/elb`, `kubernetes.io/role/internal-elb`,
`karpenter.sh/discovery`). Public subnets do not give out addresses on
launch, the default security group has no rules, and flow logs are off. The
layer is applied and destroyed from a laptop, never from CI: the apply role
cannot write `cluster/*` state.

**Why.** A NAT gateway costs $0.045 an hour plus $0.005 for its address, so
two more would add about $66 a month, and $7 for their addresses, were the
cluster up all month. The cluster is up a few hours at a time, and nothing in
it needs to survive a zone failing. The S3 endpoint keeps image layers pulled
from ECR, which are served from S3, off the NAT's $0.045 per GB. Flow logs
bill per GB as well, and Trivy rates their absence MEDIUM (AWS-0178), below
the gate CI fails on.

**Cost.** If `us-east-1a` fails, every private subnet loses its way out, and
nodes in the other zones cannot reach ECR's API, AWS endpoints or the
internet until it is back. Traffic from `1b` and `1c` crosses zones to reach
the NAT, about $0.01 per GB. With no flow logs, there is no record of who
talked to what. About $0.05 an hour while the network is up, which is $1.20 a
day if it is left running.

## 72. EKS 1.36 with access entries only, an API open to one address, and Pod Identity instead of IRSA

**Decision.** `terraform/live/cluster/eks.tf` uses `terraform-aws-modules/eks`
21.30.2, ported from the sample-fastapi-react wrapper (v20), not copied.
- Kubernetes 1.36, in standard support until 2 August 2027.
- Authentication mode `API`: access entries only, no `aws-auth` ConfigMap.
  The creator entry is off; one explicit entry gives the SSO admin role
  `AmazonEKSClusterAdminPolicy`. The role is looked up by name with
  `data "aws_iam_roles"`, and its full ARN, path included, is used.
- The API endpoint is public but answers `var.admin_cidr` only, which has no
  default and refuses `0.0.0.0/0`; the private endpoint is on for the nodes.
- Secrets are encrypted with a KMS key made for this cluster, 7-day deletion
  window, administered by the same SSO role.
- `enable_irsa = false`: pods reach AWS through Pod Identity, so there is no
  per-cluster OIDC provider.
- Control-plane logs: `audit` and `authenticator`, kept 7 days.
- Add-ons pinned: vpc-cni `v1.23.3-eksbuild.2` with network policy on,
  eks-pod-identity-agent `v1.4.1-eksbuild.3` (the default for 1.36), kube-proxy
  `v1.36.0-eksbuild.65`, coredns `v1.14.7-eksbuild.35`. The providers the
  module needs (`time`, `tls`, `null`, `cloudinit`) are pinned exactly.
- Trivy's two CRITICAL findings inside the module are accepted with a reason
  above the `module` block: AWS-0040 (public endpoint) and AWS-0104 (node
  egress to `0.0.0.0/0`). CI's Terraform scan now runs only Trivy's Terraform
  scanner, because the module ships example Kubernetes YAML that is not ours.

**Why.** The creator entry, and the module's default KMS administrator, both
follow whoever runs the plan, so CI's plan role (step 9) would see them change
on every run. A role looked up by name survives the SSO suffix changing if the
permission set is reassigned. Pod Identity trust names the cluster's service
account, not a per-cluster OIDC provider, so the roles survive a rebuild.
Pinned add-ons mean a plan never upgrades one by itself. The first plan, on 27
November 2026, was 60 to add (the network's 24 with it), with nothing changed.

**Cost.** The API is still on the internet, and stops answering whenever the
laptop's address changes, until the next apply. The audit log costs a little
per session, and EKS can recreate its log group after a destroy. The KMS key
bills $1 a month prorated while it exists; after a destroy it waits 7 days
for deletion and bills nothing. Pinned add-ons and providers have to be bumped
by hand.

## 73. Two on-demand t4g.medium nodes, AL2023 arm64

**Decision.** One managed node group, `system`: two `t4g.medium` (2 vCPU,
4 GiB, Graviton), on-demand, minimum 2 and maximum 3, across the private
subnets. AL2023 arm64 image, a 20 GiB encrypted gp3 root disk, IMDSv2
required with a hop limit of 1. The node security group carries
`karpenter.sh/discovery`, for Phase 5.

**Why.** arm64 is about 20% cheaper than the same size on x86, and the images
are already built for both. Two nodes in different zones let one fail. A hop
limit of 1 stops a pod reaching the node's instance metadata and borrowing its
role; Pod Identity does not need it. Spot and anything larger come with
Karpenter in Phase 5.

**Cost.** About $0.07 an hour for the two. With the VPC CNI's default IP
allocation a t4g.medium holds at most 17 pods, so 34 across both, and the
DaemonSets take several of them; prefix delegation would raise that, and is
left to Phase 5. CI scans only the amd64 images (DECISIONS 63), so the arm64
ones that run here are not scanned.

## 74. NetworkPolicy is enforced in strict mode: every pod starts denied

**Decision.** The VPC CNI runs with `NETWORK_POLICY_ENFORCING_MODE=strict`,
the default of `var.network_policy_mode` in `terraform/live/cluster`. A new pod
is denied all traffic until its policies are applied, and a pod that no policy
allows stays denied. `standard` remains available with
`-var network_policy_mode=standard`.

**Why.** Both modes were tested on 27 November 2026, with a new pod whose
egress is denied calling a pod that accepts traffic, every half second from
the moment it started. In `standard` its first three calls, over about 1.5
seconds, got `200`; in `strict` none did
([`07-new-pod-window-standard.txt`](evidence/phase-4/07-new-pod-window-standard.txt),
[`07-new-pod-window-strict.txt`](evidence/phase-4/07-new-pod-window-strict.txt)).
Traffic that leaves before a pod's policy applies is not what the policies
are for, and the same window was already found on kind and Docker Desktop
(TROUBLESHOOTING 18). The nine services each already have default-deny,
allow-DNS and their own allow rules in the chart, and `db.Connect` retries
for a minute, so a blocked first second at startup is absorbed.

**Cost.** Everything a pod needs must be allowed by a policy, in every
namespace, not only `ticketdrop`. CoreDNS needs a policy before the cluster
can finish, or its add-on never turns ACTIVE (TROUBLESHOOTING 24), so the
cluster layer creates it, and with it the Kubernetes provider, which a plan
of a running cluster must be able to call. The Phase 5 platform (Argo CD, Traefik, Karpenter, KEDA,
cert-manager, external-dns) needs policies too, and Argo CD's must be
installed with Argo CD itself, because without DNS and egress it cannot fetch
the rest from Git. Any connection a pod makes in its first second or so
fails, and must be retried. Pods on the host network are not affected.

## 75. SNS and SQS are a copy of the goaws setup, with a 30-second visibility timeout and AWS-managed encryption

**Decision.** `terraform/live/cluster/messaging.tf` builds what goaws stood in
for: the topic `ticketdrop-events`, and for each of orders, inventory,
payments, fulfillment and notifications a queue `<svc>-events`, its
dead-letter queue `<svc>-events-dlq` (`maxReceiveCount` 3, kept 14 days, and
redriven only from its own queue), and a subscription with raw delivery and
the same `event_type` filter as `deploy/local/goaws.yaml`. The filters live
in one map in `locals`. Each queue's policy lets only `sns.amazonaws.com`
send to it, and only from this topic (`aws:SourceArn`). Visibility timeout
30 seconds. The queues use SSE-SQS and the topic the AWS-managed key
`alias/aws/sns`; Trivy's rule for a customer-managed key on the topic
(AWS-0136, HIGH) is accepted with a reason.

**Why.** Copying the local setup means the services change nothing but two
environment variables, `EVENTS_TOPIC_ARN` and `EVENTS_QUEUE_URL`. 30 seconds
stays above the services' default `CONSUMER_TIMEOUT` of 20, where goaws's 10
was only for watching redeliveries quickly. SSE-SQS needs no key policy for
SNS to deliver, and the AWS-managed SNS key needs none for publishers; a
customer-managed key would add about $1 a month and policies, and protect
nothing more here.

**Cost.** The filters exist in two places, this map and `goaws.yaml`, and a
new event type has to change both and `pkg/contracts`. A redelivery on AWS
takes 30 seconds, not 10, so the drop check's waits will be longer here. The
encryption keys are AWS's, so who may use them cannot be narrowed below "any
principal in the account through SNS or SQS".

## 76. Seven pod roles, each limited to its own queue and its own secret

**Decision.** `pod-identity.tf` gives each service that touches AWS its own
IAM role, handed to its pods by EKS Pod Identity (namespace `ticketdrop`,
service account = the service's name):

| Service | Publish to the topic | Its own queue | Its own database secret |
|---|---|---|---|
| catalog | yes | | yes |
| orders, inventory, payments, fulfillment | yes | yes | yes |
| notifications | | yes | |
| scheduler | | | yes |

The queue actions are `ReceiveMessage`, `DeleteMessage`,
`ChangeMessageVisibility` and `GetQueueAttributes` (the last for KEDA). The
secret actions are `GetSecretValue` and `DescribeSecret`. gateway and web get
no role. The roles are named `ticketdrop-pod-<service>`. Karpenter's
prerequisites come from the EKS module's `karpenter` submodule: its
controller role (Pod Identity, `kube-system/karpenter`), its node role with an
access entry, and its interruption queue, all with fixed names.

**Why.** A compromised payments pod can then read only payments' queue and
payments' password, not fulfillment's. The workbook said six roles; the
scheduler makes seven, because it has a database and so a secret to read.
Pod Identity trust names the service, not the cluster's OIDC provider, so a
rebuilt cluster needs no change to the roles.

**Cost.** Nine more roles to keep in step with the code: a service that
starts calling a new AWS API fails with AccessDenied until its policy is
widened. In strict NetworkPolicy mode (DECISIONS 74) the pods also need
egress allowed to the Pod Identity agent (`169.254.170.23`, port 80) and to
AWS on 443, or they get no credentials at all.

## 77. Database passwords are written once, never stored in state, and deleted outright at destroy

**Decision.** `secrets.tf` creates `ticketdrop/<service>/db` in Secrets
Manager for catalog, orders, inventory, payments, fulfillment and scheduler.
Each password is an `ephemeral "random_password"` (32 letters and digits)
written to the write-only `secret_string_wo`, with
`secret_string_wo_version = 1`. `recovery_window_in_days = 0`. The `random`
provider is pinned at 3.9.1.

**Why.** An ephemeral value and a write-only attribute keep the password out
of the plan and out of the state file; the plan shows `secret_string_wo` as
null. A recovery window of 0 deletes the secret at destroy, so the next
`aws-up` can create the same name at once, where the default 7 days would
block it and keep billing.

**Cost.** Terraform cannot read the password back or notice it was changed
in AWS; a new one is written only by raising `secret_string_wo_version`. A
secret destroyed with a window of 0 cannot be recovered. Each cluster gets
new passwords, so nothing that outlives the cluster may depend on them. $0.40
per secret per month, prorated: about $0.003 an hour for the six.

## 78. The cluster layer is planned on PRs without a refresh or a lock, and applied only from a laptop

**Decision.** A PR that changes `terraform/live/cluster/` runs `plan-cluster`
as `ticketdrop-ci-plan`, with `-refresh=false` and `-lock=false`, and
`ci-ok` requires it as it does `plan-foundation`. While the cluster is up,
`admin_cidr` is the cluster's own (from `eks describe-cluster`, masked in the
log); while it is down, the placeholder `192.0.2.1/32`. There is no apply
job: `make aws-up` and `make aws-down` (`scripts/aws-up.sh`, `aws-down.sh`)
apply and destroy it from the laptop. The node group's AMI is pinned
(`ami_release_version = "1.36.5-20261119"`,
`use_latest_ami_release_version = false`).

**Why.** While the cluster is up, a refresh would call its API for CoreDNS's
policy, and the API answers only the laptop's address, not a runner's. A plan
that writes nothing need not wait for the lock, and a laptop apply can hold
it for 15 minutes or more (the first timed `aws-up` took 17m05s, `aws-down`
13m42s). Using the live cluster's address keeps that one input from
showing up as a change. The AMI's latest release is looked up in SSM, which
the plan role is denied too, and left floating it would roll both nodes on
whichever apply came after a new release, like an unpinned add-on.

**Cost.** The PR's plan is worked out from the state file, not from AWS, so
drift (a change made in the console, a resource deleted by hand) does not
show in it. While the cluster is up, the plan may read a state that an apply
is still writing. A new node AMI is taken only by changing the pin. `aws-down`
drops CoreDNS's policy from state instead of deleting it, so the destroy does
not need the API; it goes with the cluster.

## 79. Terraform installs Argo CD and one root app, in a layer of its own, and nothing else inside the cluster

**Decision.** `terraform/live/gitops-bootstrap`, with its own state, installs
the `argo-cd` chart 10.20.0 (Argo CD v3.6.3) and, as a second Helm release
(`argocd-apps` 2.0.10), one Application, `root`, which follows
`ticketdrop-gitops`' `bootstrap/` folder on `main`, with prune, self-heal and
the resources finalizer. Dex and notifications are off and ApplicationSet is
scaled to 0. Argo CD's NetworkPolicies are Terraform's too, and the chart's are
off. `aws-up` applies this layer last and waits for `root` to be Synced and
Healthy; `aws-down` destroys it first. CI lints and scans it but does not plan
it.

**Why.** Argo CD is the one thing it cannot install itself, and a cluster that
is rebuilt every session needs that install to be a command, not a memory.
Everything after it is a file in the GitOps repo, so Terraform and Argo CD
never manage the same object. A separate state means it can be destroyed while
the cluster is still there, and that the cluster's plan never needs the Helm
provider. Two releases, because the Application kind does not exist until the
first has installed its CRDs. The policies come first because, in strict mode
(DECISIONS 74), the chart's `redis-secret-init` Job runs before anything the
chart would have created. They are written here with port numbers, not the
chart's port names. Nothing lets another pod in to `argocd-server`: its UI is
reached by port-forward.

Tested on 1 December 2026 on a throwaway kind cluster, with the chart, values
and policies of this layer: `root` reached Synced and Healthy, a second plan
changed nothing, probe pods were allowed and refused as intended, and the
destroy took 19 seconds and removed what `root` had made. The copy differed in
three ways: kind's providers and local state replaced the EKS lookups and S3;
`root` followed `platform/`, because `bootstrap/` was not on `main` yet; and
the API server's rule named the node's address and 6443, because kind checks
that address after kube-proxy rewrites it. kind also has no strict mode, so it
could not show that the policies have to come first: with `default-deny` alone,
the Job ran inside the new-pod window and did not fail. In a separate run, with the Helm CLI and no policies,
the API was blocked for the first 22 seconds, and the Job waited and finished.

Then on EKS, in strict mode, the same day: the Job finished 12 seconds after it
was created, all four pods were Running with no restarts, and `root` was Synced
and Healthy at the GitOps repo's `main`. The API server's rule worked as
written. Destroying the layer took `root` first (5 seconds), then Argo CD (1m58s)
([evidence](evidence/phase-5/)). Not tried on EKS: leaving a policy out.

**Cost.** Argo CD's version changes by a Terraform apply, not by Git. Plans and
destroys of this layer need the cluster's API, so if the laptop's address has
changed, `aws-up` has to be run before `aws-down`. CI cannot plan it: the API
does not answer runners. repo-server may reach any internet address on 443
(Trivy KUBE-0002, accepted), because GitHub's and the chart repositories'
addresses change and a NetworkPolicy cannot name a host.

## 80. Each add-on is one Application in `bootstrap/`, and its namespace and policies come first, from `platform/eks/`

**Decision.** In `ticketdrop-gitops`, `bootstrap/<addon>.yaml` is one
Application in the `platform` project, with a sync wave, the resources
finalizer, prune, self-heal and server-side apply. A chart's Application has two
sources: the chart at a pinned version, and the repo as `$values`, so the values
file is the one Docker Desktop uses. EKS-only namespaces and NetworkPolicies
are in `platform/eks/<addon>.yaml`, applied by one Application in wave 0. Phase
5 step 2 installs, by wave:

| Wave | Application | What |
|---|---|---|
| -1 | (`project.yaml`) | the `platform` AppProject, which allows the three chart repositories |
| 0 | `namespaces` | `platform/eks/`: the `keda`, `cnpg-system`, `traefik` and `ticketdrop` namespaces and their policies |
| 1 | `gateway-api` | `platform/gateway-api/`, the Standard CRDs (entry 42) |
| 2 | `cnpg` | the operator only, chart 0.29.1 |
| 2 | `keda` | chart 2.21.0 |
| 3 | `traefik` | chart 42.1.3, with `skipCrds` and `platform/traefik/values-eks.yaml` |

`values-eks.yaml` makes Traefik's Service `ClusterIP` until step 4's NLB.
`aws-up` waits for every app, not only `root`, and on failure prints what Argo
CD says about each one that is not Synced and Healthy. What needs AWS roles,
disks or images moves to the step or phase that makes them: Karpenter to step 3;
the load balancer controller, cert-manager and external-dns to step 4; the
Secrets Store CSI driver and the nine services to Phase 6; Prometheus to Phase 7;
Postgres after an EBS CSI driver.

**Why.** `root` reads only the top level of `bootstrap/`. In strict mode a
pod needs its policies before it starts (entry 74), and a Helm chart cannot be
made to wait for manifests beside it as surely as for an earlier wave. CRDs come
before their objects: Traefik's chart makes a GatewayClass. `rebuild.sh` and the
GitOps repo's CI use the existing `platform/` files, so those do not change. A
chart version that differs from `scripts/lib.sh`'s fails `validate.sh`. A
`LoadBalancer` Service on EKS makes AWS create a load balancer that Terraform
does not know about, so `validate.sh` also fails if Traefik's EKS render has one.
`ticketdrop` is created now because KEDA's chart puts a RoleBinding there.

Tested on a throwaway kind cluster (Kubernetes 1.37; EKS runs 1.36), with this
layer's Terraform, a copy of the GitOps repo served by a local git server, and
the API's address and port changed for kind in every `allow-api-server`:

- **KEDA**, on its own first, on 2 December 2026: all Synced and Healthy; a
  ScaledObject scaled a Deployment 0 to 2, with the HPA reading its metric; the
  admission webhook refused a second ScaledObject on the same target; without
  either half of the 9666 pair the metric call hung, and it worked again when
  the policy was back; Argo CD undid a deleted policy and a scaled-down
  Deployment. The operator's one restart on install, whose cause entry 52 did
  not have, is KEDA's own: its log ends `Secrets have been updated; exiting so
  pod can be restarted`, after it makes its certificates.
- **All of step 2**, the same day: the apply took 67 seconds, and every app
  was Synced and Healthy 85 seconds later, except Traefik. Its Service was still
  a `LoadBalancer`, so it stayed Progressing: in chart 42 the type is
  `service.spec.type`, and the `service.type` first written in `values-eks.yaml`
  was ignored without an error. (Docker Desktop's `values.yaml` sets
  `service.type` too, which also does nothing; its `LoadBalancer` is the
  chart's default.) With `service.spec.type` it was Healthy at once. `aws-up`'s
  wait gave up after its 10 minutes and named `root` and `traefik`. The Gateway
  API's ten CRDs were Established at v1.6.3 and no Traefik CRD was installed.
  Traefik's GatewayClass was Accepted. CloudNativePG's validating webhook refused
  a fixed parameter, and its mutating webhook filled in defaults.
- **A policy left out:** with Argo CD's controller stopped, CloudNativePG's
  operator was restarted without `allow-api-server`. It came up anyway, because
  kind applies a new pod's policies a moment late and the operator had connected
  in that moment. Once that connection was dropped on the node, it could not
  reconnect and went into CrashLoopBackOff. With the controller back, Argo CD
  restored the policy in 4 seconds and the operator was Ready 12 seconds later.
  A probe pod with no allow policy could reach nothing: not the API, not Traefik,
  not the internet.
- **Destroy:** `terraform destroy` of the layer took 31 seconds, 16 of them for
  `root` to delete what it made. No namespace, Application, policy or webhook
  was left; every CRD was (Argo CD's, KEDA's 6, CloudNativePG's 11, which the
  chart marks `keep`, and the Gateway API's 10). The cause for those without
  `keep` was not checked: on EKS the cluster is destroyed next.

Not shown by kind: strict mode, and the API server's rules for calls in to the
webhooks and the metrics server, which on kind come from the node and are always
allowed.

**Cost.** Any address in the private subnets, pods included, may open a
connection to KEDA's metrics server and to the webhooks, because the API
server's own addresses are not known in advance. KEDA has no way out to SQS yet,
CloudNativePG none to Postgres, and Traefik none in from a load balancer or out
to the services. With a ScaledObject left, deleting `root` hung in the KEDA test:
the operator was deleted before it could remove `finalizer.keda.sh`, so
`ticketdrop` stayed Terminating. ScaledObjects must be deleted before KEDA,
which the teardown has to do before services run on EKS. Traefik runs one
replica until step 4 makes it the way in.

## 81. Karpenter runs on the managed nodes, launches Spot or on-demand up to 16 vCPUs, and its nodes are removed before Argo CD

**Decision.** Two Applications in `ticketdrop-gitops/bootstrap/`:

| Wave | Application | What |
|---|---|---|
| 2 | `karpenter` | chart 1.15.3 from `oci://public.ecr.aws/karpenter/karpenter`, in `kube-system`, with `platform/karpenter/values.yaml` |
| 3 | `karpenter-nodes` | `platform/karpenter/nodes/`: one EC2NodeClass and one NodePool, both `default` |

- **The controller:** two replicas on the two managed nodes, never on a node it
  launched (the chart's default affinity), with 100m CPU, 512Mi memory
  requested and a 1Gi limit.
- **The EC2NodeClass:** the node role `ticketdrop-karpenter-node`; the private
  subnets and the node security group by `karpenter.sh/discovery: ticketdrop`;
  AL2023 pinned at `al2023@v20261119`, the managed node group's release.
- **The NodePool:**
  - Spot or on-demand, arm64 or amd64;
  - c, m and r families from generation 6, up to 8 vCPUs a node;
  - at most 16 vCPUs in all;
  - consolidation `WhenEmptyOrUnderutilized` after 1 minute;
  - a node lives at most 168 hours and drains for at most 5 minutes.
- **The policy:** `platform/eks/karpenter.yaml` (wave 0) lets the controller
  reach CoreDNS, the API at 172.20.0.1:443, the Pod Identity agent at
  169.254.170.23:80, and 443 anywhere outside the VPC, the service range and
  the link-local range. Nothing comes in.
- **Spot:** `terraform/live/foundation/spot.tf` creates the account's Spot
  service-linked role. The CI apply role may create and tag that one role.
- **`aws-down`:** before the gitops-bootstrap destroy, it turns off `root`'s
  automated sync, deletes `karpenter-nodes`, and waits up to 10 minutes for
  every NodeClaim to go.

**Why.**
- Karpenter must not remove the node it runs on, so it stays on the managed
  nodes, which it does not manage.
- Spot is allowed for the price, and on-demand so a launch still succeeds when
  Spot has no capacity; with both allowed, Karpenter takes Spot first.
- arm64 is allowed because the images are multi-arch (Phase 3).
- The vCPU cap bounds what a mistake or a runaway Deployment can cost: 16 vCPUs
  of Spot is well under $1 an hour.
- The AMI is pinned for the same reason as the managed nodes' (entry 78), so a
  new release never replaces nodes by itself.
- **The Spot role:** `AWSServiceRoleForEC2Spot` did not exist in the account on
  2 December 2026, and EC2 needs it before the account's first Spot launch. It
  is account-wide and free, so it belongs in `foundation`, not in the layer
  that is destroyed.
- **The teardown order:** Terraform never knew about Karpenter's instances. If
  `root` were deleted with Karpenter, the NodePool's deletion could outlive the
  controller: the instances would keep billing, and the instance profile
  Karpenter made for the node role would stop that role's destroy. `root`'s
  automated sync is turned off first because it would otherwise create
  `karpenter-nodes` again.
- **The AWS egress rule:** AWS's endpoints have no fixed addresses, so 443 is
  open to anything outside the VPC, as for Argo CD's repo-server.
- **The probes:** Argo CD's pods turned Ready on EKS with no policy that admits
  the kubelet, so its probes need no rule.

Checked only without a cluster: `validate.sh` with the chart rendered from its
registry, `terraform validate`, tflint and shellcheck. Argo CD's docs give an
OCI chart's `repoURL` without `oci://` and with no repository Secret for a
public registry; the AppProject lists it the same way. The first `make aws-up`
is the first test of that, of the policy, and of a launch.

**Cost.** Every pod on a Karpenter node has to tolerate being moved:
consolidation and Spot interruptions both evict, so the services' disruption
budgets (entry 39) matter from here. The controller's 512Mi on each 4 GiB
managed node is taken from what Argo CD and the operators can use. A NodePool
change to `limits`, families or architectures is a cost decision, not only a
scheduling one. `aws-down` takes longer by however long the nodes take to
drain, at most the 5-minute grace period plus termination. If Karpenter cannot
run at teardown, its instances are found by the orphan check and must be
terminated by hand.

## 82. The front door: an NLB to Traefik with ip targets, a wildcard certificate by DNS-01, records from external-dns, all removed before Argo CD

**Decision.** Four Applications in `ticketdrop-gitops/bootstrap/`, and a role
for each controller in `terraform/live/cluster/front-door.tf`:

| Wave | Application | What |
|---|---|---|
| 2 | `cert-manager` | chart v1.21.3 with its CRDs, in `cert-manager` |
| 2 | `external-dns` | chart 1.24.0, in `external-dns` |
| 3 | `aws-load-balancer-controller` | chart 3.6.3, in `kube-system`, after cert-manager |
| 4 | `front-door` | `platform/front-door/`: two ClusterIssuers, the Gateway, the smoke test |

- **The NLB:** Traefik's Service becomes `LoadBalancer` with
  `loadBalancerClass: service.k8s.aws/nlb`, internet-facing, with `ip` targets:
  80 to Traefik's 8000, which redirects to HTTPS, and 443 to 8443.
- **The load balancer controller:** one replica. It finds the VPC by its
  `Name` tag. Its Service webhook and its Gateway API controllers are off. Its
  IAM policy is the project's own `iam_policy.json` at v3.6.3, copied unchanged
  into `terraform/live/cluster/policies/`. Its webhook's certificate comes
  from cert-manager (`enableCertManager`), whose cainjector writes the
  matching CA into the webhook configurations; Argo CD ignores that one
  field (`ignoreDifferences` on `caBundle`, with `RespectIgnoreDifferences`).
- **TLS:** the Gateway `ticketdrop` in `traefik` has one HTTPS listener,
  `*.kahmedt.com` on 8443. cert-manager reads its
  `cert-manager.io/cluster-issuer` annotation and keeps one wildcard
  certificate in `kahmedt-com-wildcard`. The two ClusterIssuers,
  `letsencrypt-staging` and `letsencrypt`, both solve DNS-01 in Route 53;
  the Gateway names staging.
- **cert-manager's DNS check:** against CoreDNS at 172.20.0.10:53 only
  (`dns01RecursiveNameserversOnly`), not the zone's name servers.
- **Records:** external-dns reads HTTPRoutes (`gateway-httproute`) in
  `kahmedt.com`, with `policy: sync` and TXT owner records for owner
  `ticketdrop`. Traefik copies its Service's address into the Gateway's
  status, where external-dns reads it.
- **IAM:** by Pod Identity, like the services' roles:
  - `ticketdrop-aws-load-balancer-controller`: the project's policy;
  - `ticketdrop-cert-manager`: TXT records named `_acme-challenge.*` in the
    zone, and reading it;
  - `ticketdrop-external-dns`: A, AAAA and TXT records in the zone, and
    reading it.

  The zone is found by name; the cluster layer reads nothing else from
  `foundation`.
- **Policies (wave 0, `platform/eks/`):**
  - Traefik takes 8000 and 8443 in from the three public subnets, and calls
    whoami on 8080.
  - The load balancer controller's webhook takes 9443 in, and cert-manager's
    takes 10250 in, both from the private subnets, where the API calls from.
  - The three controllers reach CoreDNS, the API, the Pod Identity agent, and
    443 outside the VPC.
  - whoami takes only Traefik in, and reaches nothing.
- **The smoke test:** `traefik/whoami` v1.12.0 in namespace `smoke`, at
  `smoke.kahmedt.com`, until the services' routes arrive in Phase 6.
- **`aws-down`:** before the gitops-bootstrap destroy, with `root`'s automated
  sync off, it removes things in this order:
  1. It deletes `front-door` and waits up to 5 minutes for no TXT record owned
     by `ticketdrop`. If any are left, it warns and goes on.
  2. It deletes `traefik` and waits up to 10 minutes for Traefik's Service,
     which keeps its finalizer until the NLB is gone. If the Service is still
     there, it stops.
  3. Karpenter's nodes go, as in entry 81.

**Why.**
- **An NLB, not an ALB:** Traefik already ends TLS, routes on host and path,
  and redirects HTTP to HTTPS. An ALB would do all of that again in front of
  it, with its own certificate from ACM and its rules in AWS settings, so the
  routing would live in two places and only Traefik's half would work on
  Docker Desktop and kind. An NLB passes TCP, so the Gateway, its routes and
  cert-manager are the same everywhere, and `values-eks.yaml` is the only
  AWS-specific part. It costs about the same an hour.
- **ip targets:** the NLB sends to the pod's own address. There is no node
  port and no kube-proxy hop, and the NLB's subnets are the source the pod's
  policy can name.
- **`loadBalancerClass` instead of the controller's Service webhook:** with the
  class written in the Service, EKS's own controller leaves it alone. That
  makes no Classic Load Balancer, and leaves no webhook that every new Service
  in the cluster waits for. `validate.sh` fails if Traefik's LoadBalancer has
  no class.
- **The VPC by tag:** the VPC is new each session, so its ID cannot be in Git.
  The tag also means nothing needs the instance metadata service.
- **The Gateway API controllers off:** both default on in v3, and Traefik is
  the Gateway here.
- **The webhook's certificate from cert-manager:** left to the chart, the
  certificate is made when the chart renders, with a new CA each time. Under
  Argo CD the Secret and the webhook configurations came from different
  renders, and the API server refused the webhook, so no NLB was made. The
  `ignoreDifferences` first chosen here kept the two apart
  (TROUBLESHOOTING 28). cert-manager issues the certificate once and injects
  its own CA, so the two always match, and `validate.sh` fails if the render
  holds a Secret.
- **Staging by default:** each session is a new cluster with a new
  certificate, and production allows 5 for the same names a week.
- **A wildcard:** one certificate covers every route, so a new hostname needs
  no new issuance.
- **CoreDNS for the DNS check:** the namespace's DNS policy already allows
  it, so no port 53 opens to the internet. CoreDNS forwards to the VPC's
  resolver.
- **`policy: sync`:** it is what deletes a record when its route goes, which
  the teardown relies on.
- **The teardown order:** Terraform never knew about the NLB, its security
  groups or the records. If `root` went with the controllers, the NLB would
  outlive the load balancer controller and keep billing, and its network
  interfaces and security groups would stop the VPC's destroy. The records
  bill nothing, so a stale one is a warning; an NLB is not.

Checked only without a cluster:
- `validate.sh` with all three charts rendered at their versions, including
  the ClusterIssuers against cert-manager's schema;
- a negative run of the class check: rendered without the class, it counts 0;
- `terraform validate`, tflint, and a targeted plan that builds the three
  roles' policies and finds the zone;
- shellcheck on `aws-down`. Its zone lookup and record count were run
  read-only against Route 53: the zone is found, the count is 0, and a failed
  call gives "unknown", not 0.

All three controllers use the AWS SDK for Go v2, whose default credential
chain includes Pod Identity. The first `make aws-up` is the first test of the
policies, the certificate and the records.

**Cost.**
- **Money:** the NLB costs about $0.0225 an hour, plus its public IPv4
  addresses at $0.005 an hour each and its capacity units.
- **Memory:** the three controllers and whoami add about 370Mi of requests, which may
  push a pod onto a Karpenter node.
- **The IAM policy copy:** a new controller version needs its policy copied
  again and the two compared.
- **Certificates:** while the Gateway names staging, browsers warn. Switching
  to `letsencrypt` spends one of the week's 5 for each session.
- **Teardown time:** `aws-down` waits for external-dns's next pass, up to a
  minute, and for the NLB's deletion.
- **No ALB features:** no AWS WAF, no authentication at the load balancer,
  and no rules to change in the console. Adding WAF later would mean an ALB,
  or a CloudFront distribution in front.
- **cert-manager comes first:** the controller's pod can't start until
  cert-manager has issued its certificate, so the controller is in wave 3,
  and Traefik's Service waits for it there.
- **Client addresses:** with `ip` targets and no client IP preservation,
  Traefik sees the NLB's addresses, not the client's.

## 83. Secrets Manager reaches the cluster through External Secrets Operator, not the Secrets Store CSI driver

**Decision.** Decided on 7 December 2026, before it is built (Phase 6 step
3). External Secrets Operator runs in `external-secrets` (wave 2). One
ClusterSecretStore, `aws-secrets-manager` (wave 3), reads Secrets Manager in
us-east-1. It has no `auth` block, so it uses the controller's Pod Identity
role, `ticketdrop-external-secrets`, which may only call `GetSecretValue` and
`DescribeSecret` on the six `ticketdrop/<svc>/db` secrets (entry 77). Two sets
of ExternalSecrets read those six:

- in `data`, `pg-<svc>`, of type `kubernetes.io/basic-auth` and labelled
  `cnpg.io/reload`, for CloudNativePG's roles and its initdb;
- in `ticketdrop`, `<svc>-db` from the service chart, holding `DATABASE_URL`
  built from the secret's `username` and `password`.

The Secrets Store CSI driver, which the plan named, is not installed. Docker
Desktop keeps `db-secrets.sh`.

**Why.**
- The CSI driver mounts a secret as files into one pod, while that pod runs.
  It makes a Kubernetes Secret only as a copy of a mount, and only while some
  pod in that namespace mounts it. CloudNativePG reads each role's password
  from a Kubernetes Secret in its own namespace, and its pods cannot mount a
  CSI volume, so `data` would need a pod that exists only to hold the mount.
  ESO keeps a Kubernetes Secret up to date with no pod involved.
- The services read `DATABASE_URL` from the environment, and the secret holds
  JSON. ESO's template builds the URL. With the CSI driver it would take a
  synced copy plus a change to the code or an extra start-up step.
- Postgres and the services read the same six secrets, so their passwords
  match without anyone copying them.

**Cost.**
- One controller role reads all six secrets, so a compromised controller
  reads every password. The per-service secret permission in entry 76's roles
  goes unused.
- The passwords live in Kubernetes Secrets: in etcd, encrypted with the
  cluster's KMS key (entry 72), and readable by anything allowed to get
  Secrets in `data` or `ticketdrop`. A CSI mount without the copy would keep
  them only in the pod's memory-backed volume.
- Three more pods (controller, webhook, cert-controller), and a webhook the
  API server calls, which needs its policy (entry 80).
- A changed secret reaches the cluster at the next refresh, an hour by
  default, and a pod reads its URL only when it starts. Passwords are written
  once per cluster (entry 77), so nothing changes within a session.

## 84. Postgres on EKS is the same CloudNativePG cluster on an EBS volume, not RDS or Aurora

**Decision.** Decided on 8 December 2026, before it is built (Phase 6 step
3). On EKS, Postgres stays the CloudNativePG `Cluster` of entries 30, 31 and
33, deployed by Argo CD as the `postgres` app (wave 4). Its data goes on one
encrypted 5Gi gp3 EBS volume, made by the EBS CSI driver (wave 2, Pod Identity
role `ticketdrop-ebs-csi`) from a StorageClass with `WaitForFirstConsumer` and
reclaim `Delete`. Node affinity on `karpenter.sh/nodepool DoesNotExist` keeps
the pod on the managed nodes. `aws-down` deletes the `postgres` app and waits
for the volume to go. There are no backups yet. Amazon RDS and Aurora are not
used.

**Why.**
- The roles, databases, `pg_hba` rules and Postgres image that Docker Desktop
  runs (entries 28 to 33) go to EKS unchanged, so the services, the checks and
  the per-service isolation behave the same in both places. With RDS, the
  `DatabaseRole` and `Database` resources would not apply, and the six roles,
  their databases and the `hostssl sameuser` rule would need another tool.
- Running a database on Kubernetes is part of what the project sets out to
  learn: a volume that cannot leave its zone, a pod that must wait for it, and
  a teardown that has to remove it.
- Postgres comes and goes with Argo CD like every other add-on. RDS would add
  an instance to Terraform's `cluster` layer that takes minutes to create and
  to delete in every session.
- It uses the managed nodes already paid for. RDS or Aurora is charged by the
  hour on top of them.
- Karpenter's nodes are excluded because Spot nodes can be taken back and
  Karpenter consolidates nodes after a minute, and either would restart
  Postgres.

**Cost.**
- Everything RDS would do is ours: backups and restore, failover, minor
  version patches, storage growth, and monitoring.
- One instance on one volume in one zone. If its node fails, Postgres is down
  until a node in the same zone can run it, and all six services with it
  (entry 31).
- Postgres takes CPU and memory from the two `t4g.medium` nodes that also run
  the controllers.
- With no backups and a volume deleted at teardown, the data lasts one
  session. Every session starts empty. Backups to S3 are left for Phase 8's
  failover drill.
- To be reconsidered when data has to outlive a session or the database needs
  failover without someone running it; that is where RDS or Aurora fits.

## 85. Queue metrics come from CloudWatch through YACE, asked once a minute; dashboards are JSON in git

**Decision.** Decided on 23 December 2026 (Phase 7 step 2). The queues'
depth, in-flight count, messages sent and the age of the oldest message reach
Prometheus through YACE (prometheus-community's
`yet-another-cloudwatch-exporter` chart, Argo CD app `yace`, wave 3, in
`monitoring`). It finds the ten queues by their `Project=ticketdrop` tag and
asks CloudWatch every 60 seconds, as the Pod Identity role `ticketdrop-yace`:
`cloudwatch:GetMetricData`, `cloudwatch:ListMetrics` and `tag:GetResources`,
on `*`. The queue ARN and account ID labels are dropped before Prometheus
stores them. Grafana's dashboards are JSON files in ticketdrop-gitops
`platform/dashboards`, one ConfigMap each, loaded by the stack's sidecar into
a TicketDrop folder.

**Why.**
- The age of the oldest message, which step 3's queue-age alert needs, exists
  only in CloudWatch. KEDA reads depth for itself and exports nothing.
- SQS sends CloudWatch one data point a minute, so asking more often than 60
  seconds gets nothing newer. YACE asks in the background, whatever
  Prometheus's scrape interval.
- GetMetricData is billed by the metric asked for: ten queues, four metrics,
  once a minute is 2,400 an hour, at $0.01 per 1,000 about 2.4 cents an hour,
  and only while the cluster is up. ListMetrics adds a few requests a minute.
- The three calls can't be narrowed to a resource: CloudWatch metrics and the
  tagging API have no ARNs. They read, and change nothing.
- Dropping the ARN and account ID keeps the account out of every series, so a
  dashboard screenshot needs no masking.
- A dashboard in git comes back with the cluster. One saved in Grafana's UI
  is lost on its next restart, since Grafana has no volume, and the UI can't
  save over a provisioned one (`allowUiUpdates: false`).

**Cost.**
- The queue panels trail real time by one to three minutes, and an alert on
  them fires that much later.
- YACE is one more pod on the nodes, and one more way out to the internet
  (`yace-to-aws` in `platform/eks/monitoring.yaml`).
- The role can read every CloudWatch metric and every tag in the account, not
  only the queues'.
- Changing a dashboard means editing JSON and merging it. A panel tried out in
  the UI has to be exported and copied into the repo, with its data source
  uid set back to `prometheus`.

## 86. Prefix delegation: a node's pods are limited by its memory, not its addresses

**Decision.** Decided on 24 December 2026 (Phase 7, before step 2). The VPC
CNI add-on runs with `ENABLE_PREFIX_DELEGATION=true` and
`WARM_PREFIX_TARGET=1` (`terraform/live/cluster/eks.tf`): each address slot on
a node's network interfaces holds a /28 block of 16 addresses instead of one.
The managed `t4g.medium` nodes take the limit EKS sets for them, 110 pods.
Karpenter's nodes are set by `kubelet.maxPods: 110` and `podsPerCore: 20` in
ticketdrop-gitops `platform/karpenter/nodes/ec2nodeclass.yaml`: 20 a vCPU,
never above 110. The instance types do not change.

**Why.**
- One address a pod limited a `t4g.medium` to 17 pods and a `c6g.medium` to 8,
  5 of them DaemonSets, whatever their memory. That limit caused
  TROUBLESHOOTING 32 (node-exporter with no room), 34 (the stack waiting on a
  node) and the Postgres half of 35.
- It costs nothing. A `t4g.large`, at 35 pods, would double the managed
  nodes' price.
- A managed node group without a custom AMI always uses the limit EKS works
  out; AWS's docs say a custom `maxPods` needs a custom AMI in the launch
  template, which would undo the pinned release of entry 78. So the managed
  nodes take EKS's 110.
- Karpenter does not detect prefix delegation and would keep the limit of one
  address a pod, so its nodes need theirs set. `podsPerCore` keeps a small
  node's reserve in proportion to its memory.

**Cost.**
- The reserve does not follow the limit. EKS's formula reserves 11Mi of a
  node's memory for the kubelet for each pod it allows, plus 255Mi, plus
  100Mi before eviction: 542Mi at 17 pods, which was expected to become
  about 1.5 GiB at 110. The first nodes built with it, on 25 December 2026,
  allow 110 pods but still reserve 542Mi: allocatable 3366756Ki of
  3921764Ki, as at 17 (`docs/evidence/phase-7/prefix-delegation-nodes-after.txt`).
  Their kubelet's config (`/configz`) has `maxPods: 110` and
  `kubeReserved.memory: 442Mi`, which is 11 × 17 + 255.
- So each pod beyond 17 runs on about 11Mi the kubelet was meant to keep:
  about 110Mi on 25 December, with 26 and 27 pods a node; about 1 GiB if a
  node ever ran 110.
- What protects the managed nodes is then the pods' memory requests. On 25
  December they were 84% and 85% of each node's allocatable, so the
  scheduler stops placing pods with requests long before 110. It does not
  cover memory used above a request, which limits allow: they added up to
  162% and 214% of the two nodes, so a burst can take a node into
  MemoryPressure with less margin than the formula meant. Since 25 December
  every pod has a memory request, sized from the most it used: External
  Secrets, Argo CD's ApplicationSet controller, the config-reloader sidecar,
  and the EKS add-ons, which set CPU only (`terraform/live/cluster/eks.tf`).
  Seen on the 26 December build: no running container without one, and the
  managed nodes 97% and 99% full by requests
  (`docs/evidence/phase-7/memory-requests-after.txt`).
  A second build the same day had the same 442Mi
  (`docs/evidence/phase-7/prefix-delegation-kubelet-reserve.txt`).
- A `kubeReserved` of our own in a nodeadm `NodeConfig` might restore the
  margin. AWS's docs say only that a managed node group overrides
  `maxPods`; whether it keeps a `kubeReserved` is untested.
- Karpenter's nodes are not yet seen with it: none was needed on 25
  December, so their 20 pods a vCPU and their reserve are still to be
  confirmed.
- Each node holds a spare block of 16 addresses, and a block needs 16 free
  addresses in a row in its subnet. The /19 subnets hold 512 blocks each.
- It applies only to nodes built after the add-on has it: on a running
  cluster the managed nodes would have to be replaced.
- To be reconsidered if a managed node goes into MemoryPressure (then set
  `kubeReserved`, and memory requests on every pod), or if the subnets
  fill.

## 87. Alerts on the queues: any dead letter, and a consumer queue's oldest message past two minutes

**Decision.** Decided on 27 December 2026 (Phase 7 step 3). A PrometheusRule
`ticketdrop-queues` in `monitoring` (ticketdrop-gitops
`platform/alerts/ticketdrop-queues.yaml`, Argo CD app `alerts`, wave 4) holds
three alerts on YACE's queue series:
- `TicketDropDeadLetter`, critical: any `-dlq` queue with a visible message,
  with no `for`.
- `TicketDropQueueBacklog`, warning: a consumer queue whose oldest message is
  older than 120 seconds, for 2 minutes.
- `TicketDropSQSMetricMissing`, warning: no queue-age series at all for 10
  minutes, which means YACE has stopped.

Each queue alert carries a `queue` label. In the stack's values
(`platform/kube-prometheus-stack/values.yaml`):
- Prometheus loads every PrometheusRule (`ruleSelectorNilUsesHelmValues:
  false`).
- The chart's `KubeCPUOvercommit` and `KubeMemoryOvercommit` are turned off.
- Alertmanager groups by `alertname` and `queue` and sends to a receiver
  `ticketdrop` that has no integration yet. Watchdog still goes to `"null"`,
  and the chart's four `inhibit_rules` are kept.

**Why.**
- A message in a dead-letter queue doesn't leave by itself and is an order a
  person has to deal with, a refund for example (entry 21). So the alert
  fires on the first one, and waiting would only delay it.
- An old message in a consumer queue is customers waiting. Under about 7
  requests a second on 26 December the oldest reached about 30 seconds, while
  KEDA started a pod from zero, so 120 is about four times normal. `for: 2m`
  keeps one slow minute from firing it.
- The queue-age alert can't see a queue whose series is gone, so the
  `absent()` alert covers YACE itself.
- The two Overcommit alerts fire when the requests wouldn't fit on the nodes
  left after one is lost. Here the managed nodes run at 97–99% by requests
  on purpose, and Karpenter adds a node for any pod left Pending. On 26
  December `KubeMemoryOvercommit` fired all session, and `KubeCPUOvercommit`
  under load: noise that would hide a real alert.
- Setting `alertmanager.config` replaces the chart's whole default, so its
  receiver, Watchdog route and inhibit rules have to be written out again.

**Cost.**
- CloudWatch's numbers reach Prometheus one to three minutes late (entry 85),
  so the queue-age alert fires five or more minutes after a queue starts to
  stall.
- Nothing is sent anywhere yet: an alert is only listed in Alertmanager's UI.
  Email or a Slack webhook needs a secret through External Secrets and an
  egress policy out of `monitoring` (`platform/eks/monitoring.yaml`), as its
  own change.
- With the Overcommit alerts off, nothing warns that losing a node would
  leave pods Pending until Karpenter's node arrives.
- The thresholds come from one session's traffic, under 7 requests a second.
  A real drop's crowd would make 120 seconds normal for fulfillment, which
  is throttled on purpose. To be reconsidered after a load run
  (`make demo-drop TARGET=cluster`).

## 88. One order is one trace: OpenTelemetry in the platform library, with the trace carried inside the event

**Decision.** Decided on 28 December 2026 (Phase 7 step 4). The services
record OpenTelemetry spans through `pkg/platform/tracing` and send them over
OTLP gRPC to an OpenTelemetry Collector, which passes them to Tempo for
Grafana to read (ticketdrop-gitops `platform/otel-collector` and
`platform/tempo`).
- Tracing is on only where `OTEL_EXPORTER_OTLP_ENDPOINT` is set.
- Over HTTP the trace travels in the W3C `traceparent` header.
- Between services it travels in the event, as a new optional field
  `traceparent`, stored in the outbox with the rest of the event.
- Each event has two spans, `publish <type>` and `handle <type>`.
- Every trace is kept. Log lines carry `trace_id` beside `correlation_id`.

**Why.**
- The relay publishes an event after the request that wrote it has ended, so
  a trace that isn't saved with the event is lost there. The outbox holds the
  whole event as JSON, so the field needed no migration, and adding a field is
  what `pkg/contracts` allows.
- A span for publishing separates two waits: the gap before it is the outbox,
  the gap after it is SQS. With only a consumer span they would be one gap.
- In the platform library, no service's own code changes, apart from one line
  in the gateway, which has its own proxy.
- With one switch, compose and Docker Desktop, which have no collector, run as
  before. With it off, no event carried the field and no log line a `trace_id`.
- Orders matter more than spans. They are sent in the background and dropped
  when the queue is full, and shutdown waits for the last ones 3 seconds at
  most, inside `SHUTDOWN_TIMEOUT`.

**Checked** on the compose stack, with the same collector and Tempo versions
beside it:
- One order through the shopfront gave one trace: 17 spans, 7 services.
- `make drop-check` passed with tracing off (`KILL=payments`), on
  (`KILL=inventory`), and on with the collector stopped (`KILL=fulfillment`).
- With no collector, all the services stopped cleanly within 6 seconds.
- `make outage-check` passed with tracing off.

**Checked** in the EKS cluster on 31 December 2026
(`docs/evidence/phase-7/04-*`):
- An order that found payments, fulfillment and notifications at zero pods took
  58.87 s from the click to the notification. 57.4 s of it was the wait for
  those three, 18 to 21 s each. The shopfront had answered in 31 ms.
- With the three already running, the same 17 spans took 1.35 s, and those
  waits were 49 to 84 ms.
- A declined order gave 14 spans and 6 services, without fulfillment.

**Cost.**
- Each binary now carries the OpenTelemetry SDK and gRPC.
- Spans still in memory are lost when a pod is killed, and all of them while
  the collector is away. Each service then logs a warning about every ten
  seconds.
- Keeping every trace suits a handful of orders. A real drop would need
  sampling, through OpenTelemetry's own `OTEL_TRACES_SAMPLER`.
- The scheduler's timer calls and the shopfront's status requests each make
  small traces of their own, so an order is found by its POST.
- A `traceparent` sent by a customer is accepted as it is, so an outside
  caller can choose their own trace ID or ask not to be traced. Nothing
  depends on it but the traces.

## 89. The check scripts have a third target, `eks`, and read its metrics from Prometheus

**Decision.** Decided on 1 January 2027 (Phase 8). `make demo-drop` and
`make drop-check` take `TARGET=eks` beside `compose` and `cluster`
(`scripts/lib.sh`). On EKS they use:
- the public shop, and port-forwards to catalog and the gateway;
- the real topic and queues, with the account number looked up at run time;
- the Postgres primary, found by its label before every query;
- Prometheus for the services' counters and the scheduler's leader;
- waits five times longer than on a laptop.

`TARGET=cluster` still means Docker Desktop.

**Why.**
- The services' NetworkPolicies admit only Prometheus to the admin port, and
  KEDA removes payments, fulfillment and notifications when they are idle. A
  removed pod's counters are gone from the pod but not from Prometheus.
- After a failover the primary is a different pod, so its name can't be fixed.
- The context is named in every call, so the scripts can't reach another
  cluster by mistake.

**Checked** with stand-ins for kubectl, aws and k6 only. Not yet run against
the EKS cluster.

**Changed** on 2 January 2027, after two runs on EKS failed with nothing wrong:
the customers told are counted from SQS, not Prometheus, and the kill comes
while orders are still being placed
([TROUBLESHOOTING 40](TROUBLESHOOTING.md#40-drop-check-failed-twice-on-eks-with-nothing-wrong-the-services-start-from-zero)).

**Cost.**
- Prometheus scrapes every 30 seconds, so a counter can be that old. The
  checks wait for it.
- The Gateway's certificate is normally a staging one. The scripts then skip
  checking it, for the shop only, and print a note.
- The crowd comes from a laptop, so `demo-drop`'s times include the distance
  to us-east-1. The p95 on the dashboards does not.
- `drop-check`'s poison message stays in the real dead-letter queue and fires
  `TicketDropDeadLetter` until the queue is purged.

## 90. Postgres on EKS has a second instance, with synchronous replication

**Decision.** Decided on 1 January 2027, before it has run on EKS (Phase 8).
It changes entry 84, which had one instance. In ticketdrop-gitops:
- `platform/postgres/eks/cluster.yaml`: `instances: 2`, one primary and one
  replica, each on its own managed node (`podAntiAffinityType: required`).
- Synchronous replication: a commit waits for the replica (`method: any`,
  `number: 1`), with `dataDurability: preferred`.
- `platform/eks/data.yaml`: the two pods may reach each other on 5432 and 8000.

Docker Desktop keeps one instance.

**Why.**
- With one instance there is nothing to fail over to: deleting the pod is only
  a restart. Phase 8's drill needs a replica.
- It is one CloudNativePG `Cluster` with two pods, not a second `Cluster`. A
  second `Cluster` would be a separate, empty database. Here the replica
  copies the primary once, then follows it.
- The services connect to `pg-rw`, which the operator points at whichever
  instance is primary, so none of them changes.
- Replication in CloudNativePG is asynchronous unless asked. Then a failover
  could lose the last orders a customer was told were accepted.
- `preferred`, not `required`: with two instances, `required` would stop every
  write whenever the replica is down.
- The anti-affinity is required because two instances on one node would be
  lost together. Docker Desktop and CI's kind cluster have one node, so there
  the second pod would never start.
- `data` denies by default, so without the new rules the replica could not
  copy the primary.

**Checked** against the Kubernetes and CRD schemas, and in CI. Not yet run on
EKS.

**Run on EKS** on 2 January 2027: with the primary deleted during a drop, the
replica was answering 31 seconds later and no accepted order was lost
([PROOF](PROOF.md#results)).

**Cost.**
- Another 250m CPU, 512Mi and 5Gi of gp3. The managed nodes were 97–99% full
  by memory requests, so its priority class has to move other pods onto
  Karpenter's nodes.
- Every commit waits for a round trip to another zone.
- While the replica is down, `preferred` lets writes carry on without it. A
  primary lost in that time loses what only it had.
- A replica is not a backup: a deleted row is deleted on both. There are still
  no backups, and the data still goes at teardown.
