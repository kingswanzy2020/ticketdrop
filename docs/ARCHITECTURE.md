# Architecture

The main design choices, and how the repository is laid out. The [README](../README.md) has the overview. Every choice made, with its reason and its cost, is in [DECISIONS.md](DECISIONS.md), and all the diagrams are in [diagrams/](diagrams/README.md).

![TicketDrop architecture](diagrams/ticketdrop-architecture.png)

## Microservices with a Database per Service
I decided to separate the application into nine services and give each one its own PostgreSQL database. No service can read or write another service's tables, so each can be changed, deployed and scaled independently, and a slow or failed service cannot lock another's data. The cost is that there are no cross-service transactions: every workflow that spans services has to be built from events and has to tolerate being interrupted halfway.

## Event Fan-out through SNS and SQS
Services talk through events rather than calling each other. Every event goes to one SNS topic, and each consumer has its own SQS queue that is filtered to the event types it cares about. This means a new consumer can be added without touching the publisher, a consumer that is down simply finds its messages waiting when it comes back, and a backlog in one service does not slow down the others. The only synchronous calls are the ticket hold from orders to inventory and the scheduler's timer calls.

## Transactional Outbox and Idempotent Consumers
A service cannot atomically write to its database and publish to SNS, so a crash between the two would either lose an event or publish one for a change that never happened. I solved this by writing each event to an outbox table in the same transaction as the change, and having a relay publish from that table. This gives at-least-once delivery, so events can arrive twice. Each consumer therefore records the IDs of the events it has handled in the same transaction as its work, and a redelivered event changes nothing. A message that cannot be handled after three attempts goes to a dead-letter queue for a person to look at.

## Preventing Overselling with a Row Lock
Stock is one counter per tier in PostgreSQL. Inventory locks that row, decides which of the waiting requests fit in the order they arrived, and writes the holds and the new count in one transaction, so two buyers can never both take the last ticket. A `CHECK (available >= 0)` constraint stands behind it. At first each hold was its own `UPDATE`, but a load test showed that buyers were queueing on the row, so many holds are now granted in one transaction. I chose this over putting a cache in front of PostgreSQL, which would be a second store to keep in agreement with the first. An order is only accepted after inventory has held its tickets, so a sold-out drop is refused immediately rather than failing later.

## Holds That Expire
A hold has an expiry, and unpaid holds are released back to stock after a grace period. This means a payment provider outage cannot leave tickets locked forever. Payments never charges an order whose hold has already expired. A declined payment is treated as an outcome and fails the order, whereas a provider error is retried and then dead-lettered, because one is the customer's answer and the other is our problem.

## A Scheduler That Only Keeps Time
The scheduler does no work itself. It calls catalog every second to open drops that are due and inventory every five seconds to expire holds, and those services do the work. It runs as two replicas and the one holding a PostgreSQL advisory lock leads, so if the leader dies the standby takes over. Everything it calls is safe to call twice at once, so a brief overlap between leaders does no harm.

## Graceful Shutdown in a Fixed Order
Every service shuts down in the same order: readiness goes false, it waits for traffic to drain, finishes in-flight HTTP requests, stops its consumer, and stops the outbox relay last so that the events written by the final handlers still get published. This is what allows a service to be restarted or killed during a sale without losing an order.

## Scaling on Queue Depth
On EKS, KEDA scales the consumers on the messages waiting in their queue rather than on CPU, since the queue is what represents demand during a drop. Payments, fulfillment and notifications go down to zero pods when there is nothing to do, and Karpenter adds Spot nodes when the pods do not fit. The cost is a slow first order: one that found all three at zero took 59 seconds, against 1.35 seconds with them already running.

## Deploying from Git with Argo CD
Terraform creates the AWS resources and installs Argo CD, and Argo CD deploys everything else from the GitOps repository. A merge to `main` builds, scans and signs the changed images, pushes them to ECR, and updates the image tags in that repository. A rollback is a `git revert`. This also means the cluster can be destroyed after every session and rebuilt from Git, which took 31 minutes when I timed it.

## Proving It Rather Than Assuming It
Two scripts test the claims above against the real running stack. `make drop-check` places more orders than there are tickets, SIGKILLs a service mid-run, and then asserts that nothing was oversold, every order reached a final state, stock adds up and each customer was notified once. `make outage-check` takes the payment provider down, kills the scheduler's leader, and asserts that the standby took over, the unpaid orders failed, the tickets returned to stock and nobody was charged afterwards. The results, and what happened when I broke the platform on EKS, are in [PROOF.md](PROOF.md).

## Project structure

```text
.
|-- .github
|   |-- scripts
|   `-- workflows
|       |-- ci.yaml
|       `-- release.yaml
|-- CLAUDE.md
|-- Makefile
|-- README.md
|-- go.mod
|-- go.sum
|-- deploy
|   `-- local
|       |-- compose.yaml
|       |-- goaws.yaml
|       `-- postgres-init.sql
|-- docs
|   |-- README.md
|   |-- ARCHITECTURE.md
|   |-- DECISIONS.md
|   |-- TROUBLESHOOTING.md
|   |-- PROOF.md
|   |-- JOURNAL.md
|   |-- SCREENSHOTS.md
|   |-- SECURITY-MEASURES.md
|   |-- diagrams
|   |-- evidence
|   |-- guide
|   `-- video
|-- loadtest
|   `-- drop.js
|-- pkg
|   |-- contracts
|   |   `-- contracts.go
|   `-- platform
|       |-- config
|       |-- correlation
|       |-- db
|       |-- events
|       |-- httpx
|       |-- logging
|       |-- service
|       `-- tracing
|-- scripts
|   |-- aws-down.sh
|   |-- aws-up.sh
|   |-- demo-drop.sh
|   |-- drop-check.sh
|   |-- lib.sh
|   |-- orphan-check.sh
|   `-- outage-check.sh
|-- services
|   |-- catalog
|   |   |-- Dockerfile
|   |   |-- cmd
|   |   |-- internal
|   |   `-- migrations
|   |-- fulfillment
|   |   |-- Dockerfile
|   |   |-- cmd
|   |   |-- internal
|   |   `-- migrations
|   |-- gateway
|   |   |-- Dockerfile
|   |   |-- cmd
|   |   `-- internal
|   |-- inventory
|   |   |-- Dockerfile
|   |   |-- cmd
|   |   |-- internal
|   |   `-- migrations
|   |-- notifications
|   |   |-- Dockerfile
|   |   |-- cmd
|   |   `-- internal
|   |-- orders
|   |   |-- Dockerfile
|   |   |-- cmd
|   |   |-- internal
|   |   `-- migrations
|   |-- payments
|   |   |-- Dockerfile
|   |   |-- cmd
|   |   |-- internal
|   |   `-- migrations
|   |-- scheduler
|   |   |-- Dockerfile
|   |   |-- cmd
|   |   `-- internal
|   `-- web
|       |-- Dockerfile
|       |-- cmd
|       `-- internal
`-- terraform
    |-- bootstrap
    `-- live
        |-- foundation
        |-- cluster
        `-- gitops-bootstrap
```

The Helm chart, the Argo CD applications and the cluster add-ons are in [ticketdrop-gitops](https://github.com/kingswanzy2020/ticketdrop-gitops).
