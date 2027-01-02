# Screenshots

Taken while the platform was running. Every other capture, including the terminal output behind each result, is in [evidence/](evidence).

## The shop

The shopfront:

![The shopfront listing two drops on sale](evidence/phase-1/ticketdrop-shopfront-test.png)

An order that went through:

![An order page saying one general ticket is confirmed](evidence/phase-2/07-order-ticketed-shopfront.png)

A declined order on EKS:

![An order page saying the card was declined, nothing was charged and the tickets are back on sale](evidence/phase-6/05-order-declined.png)

## Monitoring

The queues during two drops of 1,000 customers each:

![Grafana dashboard of the five consumer queues and their dead-letter queues](evidence/phase-8/01-dashboard-queues.png)

Pods and nodes over the same hour:

![Grafana dashboard of KEDA's pods and Karpenter's nodes](evidence/phase-8/01-dashboard-scaling.png)

One order as one trace, across seven services:

![A trace in Tempo with 17 spans, from the shopfront to the notification](evidence/phase-7/04-warm-order-trace.png)

The services during the same hour:

![Grafana dashboard of the services](evidence/phase-8/01-dashboard-services.png)

## Pipeline

CI building all nine services:

![A GitHub Actions run with every job passed](evidence/phase-3/05-ci-ok-green.png)

Argo CD after the timed rebuild, with all 31 applications Synced and Healthy:

![The first page of Argo CD's applications](evidence/phase-9/01-argocd-apps-page-1.png)
