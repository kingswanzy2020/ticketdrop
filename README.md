# TicketDrop - Event-Driven Ticketing Platform

[![ci](https://github.com/kingswanzy2020/ticketdrop/actions/workflows/ci.yaml/badge.svg?branch=main)](https://github.com/kingswanzy2020/ticketdrop/actions/workflows/ci.yaml)

A DevOps project that runs 9 Go services as a ticket-drop platform. It runs locally on Docker Compose and on AWS EKS, where Terraform creates the cluster and Argo CD deploys everything in it from a second repository, [ticketdrop-gitops](https://github.com/kingswanzy2020/ticketdrop-gitops).

**[Architecture](docs/ARCHITECTURE.md)** · **[Decisions](docs/DECISIONS.md)** · **[Proof](docs/PROOF.md)** · **[Security](docs/SECURITY-MEASURES.md)** · **[Screenshots](docs/SCREENSHOTS.md)** · **[Video](docs/video/ticketdrop-explainer.mp4)**

## Project Objective

The objective of the project was to build a platform that stays correct under the worst conditions a ticket sale can produce: far more buyers than tickets, all arriving at once, while services crash and restart. I prioritised correctness and recoverability over everything else, so the architectural decisions reflect this. The platform must never oversell, never lose an order, never charge a customer twice, and never leave an order stuck.

## Architecture

![TicketDrop architecture](docs/diagrams/ticketdrop-architecture.png)

An organiser announces a drop, and customers buy tickets through a web shopfront once it opens. The application holds the tickets, takes the payment, issues the tickets and notifies the customer in the background, and each order ends as `ticketed` or `failed` with a reason.

| Service | Role |
|---|---|
| web | Server-rendered shopfront (Go templates + htmx) |
| gateway | Public API reverse proxy with an explicit route allowlist |
| catalog | Owns drops, tiers, prices and capacities; announces when a drop opens |
| orders | Accepts orders and tracks each one to `ticketed` or `failed` |
| inventory | Owns stock; holds, confirms and releases tickets |
| payments | Charges the customer through a simulated payment provider |
| fulfillment | Issues the tickets |
| notifications | Tells the customer how the order ended |
| scheduler | A clock that opens drops on time and expires unpaid holds |

The choices that shape it:

- **Events, not calls:** apart from the ticket hold and the scheduler's timer, services talk through SNS and SQS, and none reads another's database.
- **No lost events:** each event is saved in the same transaction as the change it describes, and a repeated event changes nothing.
- **No overselling:** PostgreSQL locks the stock row, so two buyers can never both take the last ticket.
- **No stuck orders:** unpaid holds expire and the tickets go back on sale.
- **Scaling on demand:** KEDA follows the queues, down to zero pods, and Karpenter adds Spot nodes.

[More on each choice, and the project structure](docs/ARCHITECTURE.md)

## Results

`make drop-check` sells out a drop while killing a service, and `make outage-check` takes the payment provider down. Both then check that no order was lost or left stuck, and that nobody was charged who shouldn't have been. On EKS I also broke the platform during live drops:

| What I broke | What happened |
|---|---|
| A Spot node interrupted, with AWS's two-minute notice | No buyer was refused and every accepted order finished |
| A node killed without notice | No order was lost and nothing was oversold, but no scheduler led for 19 minutes. After a fix, the same kill recovered by itself in 66 seconds, with 4 of 1,000 buys refused |
| The primary database deleted | The replica was answering 31 seconds later, and every accepted order finished |
| A message that no service can read | It reached the dead-letter queue, the alert fired, and the other orders carried on |
| A bad release | The old pods kept serving, and a `git revert` took it back in about 4 minutes |

The whole platform comes back from Git in 31 minutes. [Every run, and what is not proven yet](docs/PROOF.md)

## Screenshots

An order that went through:

<img src="docs/evidence/phase-2/07-order-ticketed-shopfront.png" alt="An order page saying one general ticket is confirmed" width="600">

One order as one trace, across seven services:

<img src="docs/evidence/phase-7/04-warm-order-trace.png" alt="A trace in Tempo with 17 spans, from the shopfront to the notification" width="800">

[Dashboards, the pipeline and Argo CD](docs/SCREENSHOTS.md)

There is no permanent live link, because the cluster bills by the hour and is destroyed after each session. The [narrated explainer](docs/video/ticketdrop-explainer.mp4) (5 min 33 s) follows one order from start to finish. It was made in October 2026, before the project ran on Kubernetes, so its ending is out of date.

<!-- TODO: add demo link -->

## Technologies Used

| Area | Tools |
|---|---|
| Application | Go, PostgreSQL, htmx |
| Messaging | AWS SNS and SQS, emulated locally with goaws |
| Infrastructure | AWS EKS, Terraform, Karpenter, CloudNativePG, Traefik, cert-manager, external-dns, External Secrets |
| Delivery | Docker, GitHub Actions, Trivy, Cosign, Helm, Argo CD |
| Scaling and observability | KEDA, Prometheus, Alertmanager, Grafana, YACE, OpenTelemetry, Tempo |
| Testing | k6, golangci-lint, govulncheck, Bash |

## Running it

Locally, with Go, Docker with Compose, and for the checks `curl`, `jq` and the `aws` CLI:

```bash
make up            # build and start the stack; shopfront on http://localhost:8092
make test          # unit tests
make drop-check    # sell out a drop while killing a service, then prove nothing was oversold or lost
make outage-check  # take the payment provider down, then prove no order or ticket is left stuck
make demo-drop     # send a crowd of 1,000 customers at a drop with k6
make down          # stop the stack and delete its data
```

On AWS, `make aws-up` creates the cluster and deploys everything, and `make aws-down` destroys it. It bills by the hour in between, and it needs an AWS account and a domain prepared first. The [runbook](docs/guide/runbook.html) has every step; download it and open it in a browser.

## Security

Containers run without root or a shell, every application pod on Kubernetes is denied all traffic by default, each service has only the AWS access it needs, and no AWS keys are stored in CI or in the cluster. [All the security measures](docs/SECURITY-MEASURES.md)

## Future Improvements

- **Database backups:** the second PostgreSQL instance is not a backup, so the next step is scheduled backups to S3 and a tested restore.
- **Alerts that reach a person:** they are only listed in Alertmanager now, and should go to email or Slack.
- **Larger crowds on EKS:** the largest tested is 1,000 customers.
- **Trace sampling:** every trace is kept, which would be too many in a large sale.
- **Automatic refunds:** a payment that succeeds after its hold was released waits in the dead-letter queue for a person.
- **Real notifications:** an email or SMS sender in place of the log line, with a record of what was sent.

## Documentation

The project is documented as it is built. [docs/README.md](docs/README.md) explains how the record is kept.

| Document | What it answers |
|---|---|
| [Architecture](docs/ARCHITECTURE.md) | The main design choices and the project structure |
| [Decisions](docs/DECISIONS.md) | Every choice, why it was made, and what it costs |
| [Proof](docs/PROOF.md) | Each promise the system makes, how it was broken on purpose, and the results of real runs |
| [Troubleshooting](docs/TROUBLESHOOTING.md) | Failures that actually happened, their cause and their fix |
| [Security measures](docs/SECURITY-MEASURES.md) | What protects the platform, from the images to the cluster |
| [Screenshots](docs/SCREENSHOTS.md) | The shop, the dashboards and the pipeline |
| [Journal](docs/JOURNAL.md) | Each phase in my own words: the problem, the approach, what broke, what I changed |
