#!/usr/bin/env python3
"""Builds the project's architecture diagrams.

Each diagram is written twice: as an .excalidraw file, to open and edit in
Excalidraw, and as an .svg, which the guide pages embed.

    python3 docs/diagrams/build.py

Colours mean the same thing in every diagram:
    blue    our Go services          orange  messaging (SNS, SQS)
    green   data stores              violet  cluster controllers
    cyan    network edge             teal    Git and CI
    gray    people                   red     failure paths
    yellow  a state to notice
"""
import html
import json
import os
import sys

sys.path.insert(0, os.path.expanduser("~/.claude/skills/excalidraw-diagrams/scripts"))
from excalidraw_generator import BoxStyle, Diagram, DiagramStyle  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))


def new():
    return Diagram(
        diagram_style=DiagramStyle(roughness=0, stroke_width=2),
        box_style=BoxStyle(font_family="normal", font_size=16),
    )


def zone(d, x, y, w, h, title, color="gray"):
    """A dashed region that groups the boxes drawn on top of it."""
    el = d.box(x, y, "", width=w, height=h, color=color)
    d.elements.pop()  # the empty label
    el._data["boundElements"] = []
    el._data["backgroundColor"] = "transparent"
    el._data["strokeStyle"] = "dashed"
    el._data["strokeWidth"] = 1
    if title:
        d.text_box(x + 12, y + 8, title, font_size=14, color=color)
    return el


# --------------------------------------------------------------------------
# 1. The journey of one order (what is built today)
# --------------------------------------------------------------------------
def order_journey():
    d = Diagram.house()
    d.title("The journey of one order",
            "web  ->  gateway  ->  orders  ->  inventory hold   |   then events:  payments  ->  inventory  ->  fulfillment  ->  orders  ->  notifications")

    d.zone(40, 110, 800, 140, "Before any order: the drop opens by itself", "gray")
    scheduler = d.card(60, 155, "scheduler", "keeps the time  -  2 pods, 1 leads", icon="go", color="gray", width=320)
    catalog = d.card(500, 155, "catalog", "opens the drop on time", icon="go", color="gray", width=320)

    d.zone(40, 280, 1640, 150, "While the customer waits: plain HTTP calls", "blue")
    customer = d.card(60, 325, "Customer", "presses Buy", color="gray", width=170)
    web = d.card(310, 325, "web", "the shopfront", icon="go", color="blue", width=230, port=":8080")
    gateway = d.card(620, 325, "gateway", "listed routes only", icon="go", color="blue", width=260, port=":8080")
    orders = d.card(970, 325, "orders", "accepts the order", icon="go", color="blue", width=260, port=":8080")
    hold = d.card(1330, 325, "inventory", "holds the tickets", icon="go", color="blue", width=330, port=":8080")

    d.zone(40, 460, 1640, 350,
           "After that nobody waits: every arrow here is an event   (outbox  ->  SNS topic  ->  the consumer's own SQS queue)",
           "orange")
    payments = d.card(970, 510, "payments", "charges the card", icon="go", color="blue", width=260)
    confirm = d.card(520, 510, "inventory", "confirms the hold", icon="go", color="blue", width=260)
    fulfil = d.card(60, 510, "fulfillment", "issues the tickets", icon="go", color="teal", width=270)
    done = d.card(60, 690, "orders", "marks it ticketed", icon="go", color="green", width=270)
    told = d.card(650, 690, "notifications", "tells the customer how it ended", icon="go", color="blue", width=330)
    declined = d.note(1340, 505, "Card declined:\ninventory releases the tickets,\norders marks the order failed", color="red", width=320)
    expired = d.note(1010, 690, "No payment answer in 10 minutes:\ninventory releases the tickets,\norders marks the order failed", color="red", width=310)
    d.note(1350, 690, "A message that fails 3 times\nmoves to its queue's\ndead-letter queue", color="yellow", width=310)

    d.flow(scheduler, catalog, "it is time", "black", from_side="right", to_side="left")
    d.flow(catalog, hold, "drop.opened", "orange", from_side="right", to_side="top")
    d.flow(customer, web, "buys", "black", step=1, from_side="right", to_side="left")
    d.flow(web, gateway, "API", "black", step=2, from_side="right", to_side="left")
    d.flow(gateway, orders, "forwards", "black", step=3, from_side="right", to_side="left")
    d.flow(orders, hold, "hold", "black", step=4, from_side="right", to_side="left")
    d.flow(orders, payments, "order.created", "orange", step=5, from_side="bottom", to_side="top")
    d.flow(payments, confirm, "payment.succeeded", "orange", step=6, from_side="left", to_side="right")
    d.flow(confirm, fulfil, "order.confirmed", "orange", step=7, from_side="left", to_side="right")
    d.flow(fulfil, done, "ticket.issued", "orange", step=8, from_side="bottom", to_side="top")
    d.flow(done, told, "order.ticketed / failed", "orange", step=9, from_side="right", to_side="left")
    d.flow(payments, declined, "payment.failed", "red", from_side="right", to_side="left")
    d.flow(confirm, expired, "hold.expired", "red", from_side="bottom", to_side="top")

    d.legend(1000, 105, [
        ("HTTP call: someone is waiting", "black", False),
        ("Event: nobody is waiting", "orange", False),
        ("Failure path", "red", False),
    ])
    return d


# --------------------------------------------------------------------------
# 2. Phase 2: the same system on Docker Desktop's Kubernetes (house style)
# --------------------------------------------------------------------------
def phase2_cluster():
    d = Diagram.house()
    d.title("TicketDrop on Docker Desktop Kubernetes",
            "Phase 2   |   Helm chart  ->  Traefik Gateway  ->  9 Go services  ->  KEDA scaling on queue depth")

    d.note(40, 120, "You write every manifest in\nticketdrop-gitops/ and install it\nwith helm. No AWS yet.", width=330)

    d.zone(640, 110, 760, 190, "", "gray")
    d.icon(660, 128, "github", size=40)
    d.text(712, 126, "ticketdrop-gitops", size=22)
    d.text(712, 156, "your repo  -  everything Kubernetes lives here", size=13, hex_color="#495057")
    chart = d.card(660, 200, "charts/service/", "one chart, used by every service", icon="helm", color="gray", width=350)
    d.card(1030, 200, "apps/<service>/values.yaml", "ports, env, replicas, probes", color="gray", width=350)

    d.zone(20, 340, 1900, 860, "Local Developer Machine  (host OS)", "gray", fill=False)

    d.zone(50, 400, 340, 770, "Developer Space", "gray")
    term = d.card(70, 450, "Terminal", "helm install, kubectl get,\nkubectl describe", icon="gnubash", color="gray", width=300, height=92)
    check = d.card(70, 570, "curl / drop-check.sh", "places orders through\nthe front door", color="yellow", width=300, height=92)
    d.note(70, 690, "localhost:<port>  ->  Traefik Gateway\n(8080 is taken on this machine)", width=300)
    d.card(70, 780, "Docker Desktop", "runs the single-node cluster\ncontext: docker-desktop", icon="docker", color="blue", width=300, height=92)
    d.note(70, 900, "Images are built locally and\nused straight from Docker's\nimage store. No registry yet.", width=300, color="gray")

    cluster = d.zone(420, 400, 1470, 770, "", "blue", fill=False)
    k8s = d.icon(444, 414, "kubernetes", size=40)
    d.text(496, 416, "Docker Desktop Cluster   -   context: docker-desktop", size=20, color="blue")
    d.text(496, 444, "single node  -  the same manifests later run on Amazon EKS", size=13, hex_color="#495057")

    d.zone(450, 490, 300, 370, "namespace:  traefik", "cyan")
    d.icon(470, 530, "traefikproxy", size=46)
    d.text(528, 534, "Traefik", size=20)
    d.text(528, 560, "the front door", size=13, hex_color="#495057")
    gateway_obj = d.card(470, 600, "Gateway", "listens on localhost", color="cyan", width=260, port=":<port>")
    route_api = d.card(470, 700, "HTTPRoute  /v1", color="cyan", width=260)
    route_web = d.card(470, 780, "HTTPRoute  /", color="cyan", width=260)

    d.zone(780, 490, 620, 450, "namespace:  ticketdrop   -   one Helm chart, nine releases", "blue")
    col = [790, 994, 1198]
    row = [540, 624, 708]
    svc = {}
    grid = [
        ("gateway", "listed routes only", "blue"), ("catalog", "drops and tiers", "blue"), ("orders", "accepts orders", "blue"),
        ("web", "the shopfront", "blue"), ("inventory", "holds tickets", "blue"), ("payments", "charges cards", "blue"),
        ("scheduler", "2 pods, 1 leads", "blue"), ("notifications", "tells customers", "blue"), ("fulfillment", "0 to N pods", "teal"),
    ]
    for i, (name, what, colour) in enumerate(grid):
        svc[name] = d.card(col[i % 3], row[i // 3], name, what, icon="go", color=colour, width=196, height=70)
    d.text(790, 800, "Every pod:  probes and metrics on :9090  -  non-root, read-only filesystem\n"
           "web, gateway, catalog, orders and inventory also serve on :8080\n"
           "Pod Security: restricted  -  NetworkPolicy: deny by default", size=13, color="blue")

    d.zone(1430, 490, 430, 300, "namespace:  data", "green")
    pg = d.card(1450, 540, "PostgreSQL", "CloudNativePG operator\none database per service", icon="postgresql", color="green", width=390, height=96)
    bus = d.card(1450, 660, "goaws", "SNS + SQS emulator\n5 queues + 5 dead-letter queues", color="orange", width=390, height=96, port=":4100")

    d.zone(1430, 820, 430, 160, "namespace:  keda", "violet")
    keda = d.card(1450, 870, "KEDA", "ScaledObject: fulfillment", color="violet", width=390)

    d.flow(term, k8s, "helm install", "green", step=1, from_side="right", to_side="left")
    d.flow(check, gateway_obj, "HTTP", "black", step=2, from_side="right", to_side="left")
    d.flow(gateway_obj, route_api, color="black", from_side="bottom", to_side="top")
    d.flow(route_api, svc["gateway"], "API", "black", step=3, from_side="right", to_side="left")
    d.flow(route_web, svc["web"], "pages", "black", from_side="right", to_side="left")
    d.flow(svc["web"], svc["gateway"], color="black", from_side="top", to_side="bottom")
    d.flow(svc["gateway"], svc["catalog"], color="black", from_side="right", to_side="left")
    d.flow(svc["orders"], pg, "SQL", "green", from_side="right", to_side="left")
    d.flow(svc["payments"], bus, "events", "orange", step=4, from_side="right", to_side="left")
    d.flow(keda, bus, "queue depth", "violet", dashed=True, step=5, from_side="top", to_side="bottom")
    d.flow(keda, svc["fulfillment"], "scales", "violet", step=6, from_side="left", to_side="right")

    d.legend(450, 990, [
        ("Customer request", "black", False),
        ("helm install / SQL", "green", False),
        ("Events through SNS and SQS", "orange", False),
        ("KEDA watching and scaling", "violet", True),
    ])
    return d


# --------------------------------------------------------------------------
# 3. The platform on AWS, as built
# --------------------------------------------------------------------------
def aws_target():
    d = Diagram.house()
    d.title("TicketDrop on Amazon EKS",
            "Route 53  ->  NLB  ->  Traefik  ->  9 Go services  ->  SNS + SQS   |   scaled by KEDA and Karpenter   |   delivered by Argo CD")

    customer = d.card(40, 120, "Customers", color="gray", width=180)
    r53 = d.card(330, 120, "Route 53", "records written by external-dns", icon="amazonroute53", color="violet", width=330)
    d.card(760, 120, "Let's Encrypt", "certificates, proven by DNS-01", icon="letsencrypt", color="gray", width=330)

    d.zone(20, 230, 1880, 985, "", "black", fill=False)
    d.icon(40, 244, "amazonwebservices", size=34)
    d.text(86, 248, "AWS Cloud   -   us-east-1", size=18)

    d.zone(50, 300, 1280, 895, "VPC   -   public and private subnets across 3 availability zones", "violet", fill=False)
    nlb = d.card(80, 345, "Network Load Balancer", "public subnets", color="cyan", width=300)
    d.card(430, 345, "NAT gateway", "one, to save cost", color="cyan", width=250)

    d.zone(80, 445, 1220, 730, "", "orange", fill=False)
    d.icon(100, 458, "amazoneks", size=32)
    d.text(142, 462, "Amazon EKS cluster   -   private subnets   -   system nodes on-demand, workload nodes Spot", size=16, color="orange")

    d.zone(110, 505, 290, 150, "namespace:  traefik", "cyan")
    traefik = d.card(125, 550, "Traefik", "TLS + Gateway API", icon="traefikproxy", color="cyan", width=260)
    d.zone(420, 505, 430, 150, "namespace:  ticketdrop", "blue")
    svc = d.card(435, 550, "9 Go services", "KEDA scales the queue consumers", icon="go", color="blue", width=400)
    metrics = d.badge(770, 631, ":9090")
    d.zone(870, 505, 400, 150, "namespace:  data", "green")
    pg = d.card(885, 550, "PostgreSQL", "CloudNativePG, 2 instances, EBS volumes", icon="postgresql", color="green", width=370)

    d.zone(110, 715, 1160, 170, "namespace:  monitoring", "gray")
    grafana = d.card(125, 770, "Grafana", "dashboards, traces", icon="grafana", color="gray", width=206)
    tempo = d.card(360, 770, "Tempo", "keeps the traces", color="gray", width=180)
    otel = d.card(590, 770, "OTel Collector", "takes in traces", icon="opentelemetry", color="gray", width=210)
    prom = d.card(830, 770, "Prometheus", "metrics, alerts", icon="prometheus", color="gray", width=206)
    yace = d.card(1085, 770, "YACE", "CloudWatch numbers", color="gray", width=170)

    d.zone(110, 905, 1160, 250, "Platform controllers   -   every one installed from the GitOps repo by Argo CD, which Terraform installs", "violet")
    d.card(125, 950, "external-dns", "writes DNS records", color="violet", width=270)
    d.card(410, 950, "Karpenter", "adds and removes Spot nodes", color="violet", width=270)
    d.card(695, 950, "KEDA", "scales on SQS queue depth", color="violet", width=270)
    d.card(980, 950, "cert-manager", "TLS certificates", color="violet", width=270)
    argo = d.card(125, 1050, "Argo CD", "cluster matches Git", icon="argo", color="violet", width=270)
    d.card(410, 1050, "External Secrets", "copies secrets from AWS", color="violet", width=270)
    d.card(695, 1050, "AWS load balancer controller", "makes the NLB", color="violet", width=270)
    d.card(980, 1050, "EBS CSI driver", "makes Postgres's volumes", color="violet", width=270)

    bus = d.card(1380, 330, "SNS topic + SQS queues", "one queue per consumer,\neach with a dead-letter queue", icon="amazonsqs", color="orange", width=490, height=96)
    d.card(1380, 455, "Secrets Manager", "database credentials", icon="awssecretsmanager", color="red", width=490)
    d.card(1380, 560, "ECR", "signed images, tagged by commit SHA", color="orange", width=490)
    d.card(1380, 665, "IAM + EKS Pod Identity", "one role per service account, no stored keys", color="red", width=490)
    cw = d.card(1380, 770, "CloudWatch", "queue depth and age, from SQS", color="orange", width=490)

    gitops = d.card(60, 1255, "GitOps repo", "charts + values", icon="github", color="teal", width=300)
    gha = d.card(500, 1255, "GitHub Actions", "test, scan, build, sign, push to ECR", icon="githubactions", color="teal", width=380)
    repo = d.card(990, 1255, "App repo", "services + Terraform", icon="github", color="teal", width=300)
    you = d.card(1400, 1255, "You", color="gray", width=140)
    d.card(1610, 1255, "Terraform", "provisions all of AWS", icon="terraform", color="gray", width=290)

    d.flow(customer, r53, "HTTPS", "black", step=1, from_side="right", to_side="left")
    d.flow(r53, nlb, "alias", "black", step=2, from_side="bottom", to_side="top")
    d.flow(nlb, traefik, color="black", step=3, from_side="bottom", to_side="top")
    d.flow(traefik, svc, color="black", step=4, from_side="right", to_side="left")
    d.flow(svc, pg, "SQL", "black", from_side="right", to_side="left")
    d.flow(svc, bus, "events", "orange", step=5, from_side="top", to_side="left")
    d.flow(svc, otel, "traces", "cyan", from_side="bottom", to_side="top")
    d.flow(otel, tempo, color="cyan", from_side="left", to_side="right")
    d.flow(grafana, tempo, color="violet", dashed=True, from_side="right", to_side="left")
    d.flow(prom, metrics, "scrapes", "violet", dashed=True, from_side="top", to_side="bottom")
    d.flow(prom, yace, color="violet", dashed=True, from_side="right", to_side="left")
    d.flow(yace, cw, "reads", "violet", dashed=True, from_side="right", to_side="left")
    d.flow(you, repo, "git push", "green", from_side="left", to_side="right")
    d.flow(repo, gha, color="green", from_side="left", to_side="right")
    d.flow(gha, gitops, "PR: new tag", "green", from_side="left", to_side="right")
    d.flow(argo, gitops, "pulls + syncs", "green", from_side="bottom", to_side="top")

    d.legend(1380, 900, [
        ("Customer traffic", "black", False),
        ("Events through SNS and SQS", "orange", False),
        ("Traces, sent by the services", "cyan", False),
        ("Metrics and traces, read by the arrow's start", "violet", True),
        ("Delivery: Git, CI, Argo CD", "green", False),
    ])
    return d


# --------------------------------------------------------------------------
# 4. How a change reaches the cluster
# --------------------------------------------------------------------------
def delivery():
    d = Diagram.house()
    d.title("How a change reaches the cluster",
            "pull request  ->  CI  ->  merge  ->  ECR  ->  GitOps repo  ->  Argo CD  ->  rolling update")

    you = d.card(40, 140, "You", color="gray", width=140)
    pr = d.card(290, 140, "Pull request", "to the app repo", icon="github", color="teal", width=280)
    ci = d.card(660, 140, "CI checks", "lint, test, Trivy scan", icon="githubactions", color="teal", width=300)
    merge = d.card(1060, 140, "Merge to main", "only when CI is green", icon="git", color="teal", width=300)
    build = d.card(1470, 140, "Build + push", "signed image to ECR,\ntagged with the commit SHA", icon="docker", color="teal", width=350, height=96)

    d.zone(40, 320, 1320, 170, "Inside the cluster", "blue")
    bump = d.card(1470, 365, "GitOps repo", "CI opens a PR with the new tag;\nit merges itself once checks pass", icon="github", color="teal", width=350, height=96)
    argo = d.card(990, 365, "Argo CD", "sees the commit, syncs", icon="argo", color="violet", width=340)
    roll = d.card(540, 365, "Rolling update", "pods move to the new image", icon="kubernetes", color="blue", width=340)
    ok = d.card(70, 365, "Readiness gate", "passes, or the rollout stops", color="green", width=340)

    d.flow(you, pr, "git push", "green", step=1, from_side="right", to_side="left")
    d.flow(pr, ci, color="green", step=2, from_side="right", to_side="left")
    d.flow(ci, merge, "green", "green", step=3, from_side="right", to_side="left")
    d.flow(merge, build, color="green", step=4, from_side="right", to_side="left")
    d.flow(build, bump, color="green", step=5, from_side="bottom", to_side="top")
    d.flow(argo, bump, "pulls", "violet", step=6, from_side="right", to_side="left")
    d.flow(argo, roll, "sync", "violet", step=7, from_side="left", to_side="right")
    d.flow(roll, ok, color="violet", step=8, from_side="left", to_side="right")

    d.note(40, 530, "The pipeline never talks to the cluster. Argo CD, running inside it, pulls from Git,\nso no cluster credential ever lives in GitHub.", width=760)
    d.legend(1100, 520, [("The pipeline (GitHub)", "green", False), ("Argo CD (in the cluster)", "violet", False)])
    return d


# --------------------------------------------------------------------------
# 5. The scaling loop a drop sets off
# --------------------------------------------------------------------------
def scaling_loop():
    d = Diagram.house()
    d.title("What happens when a drop opens",
            "queue backlog  ->  KEDA adds pods  ->  Karpenter adds nodes  ->  backlog drains  ->  both scale back")

    drop = d.card(40, 140, "A drop opens", "orders flood in", color="gray", width=300)
    backlog = d.card(470, 140, "fulfillment queue", "messages pile up", icon="amazonsqs", color="orange", width=300)
    keda = d.card(900, 140, "KEDA", "adds fulfillment pods", color="violet", width=300)
    pending = d.card(1330, 140, "Pods are Pending", "the nodes are full", icon="kubernetes", color="yellow", width=320)

    karp = d.card(1330, 340, "Karpenter", "launches Spot nodes", color="violet", width=320)
    drain = d.card(900, 340, "Pods start", "the backlog drains", icon="go", color="blue", width=300)
    zero = d.card(470, 340, "KEDA", "queue empty: back to zero", color="violet", width=300)
    gone = d.card(40, 340, "Karpenter", "removes the empty nodes", color="green", width=300)

    d.flow(drop, backlog, color="orange", step=1, from_side="right", to_side="left")
    d.flow(backlog, keda, "over target", "orange", step=2, from_side="right", to_side="left")
    d.flow(keda, pending, color="violet", step=3, from_side="right", to_side="left")
    d.flow(pending, karp, color="violet", step=4, from_side="bottom", to_side="top")
    d.flow(karp, drain, "~1 minute", "violet", step=5, from_side="left", to_side="right")
    d.flow(drain, zero, color="orange", step=6, from_side="left", to_side="right")
    d.flow(zero, gone, color="violet", step=7, from_side="left", to_side="right")

    d.note(40, 470, "KEDA decides how many pods. Karpenter decides how many machines.\nPhase 2 proves the KEDA half on your laptop; Karpenter needs AWS (Phase 5).", width=640)
    d.legend(900, 460, [("Load: orders and queue depth", "orange", False), ("A controller acting", "violet", False)])
    return d


# --------------------------------------------------------------------------
# 6. Which services call which, by the URL in their env
# --------------------------------------------------------------------------
def service_calls():
    d = Diagram.house()
    d.title("Services that call each other",
            "each arrow is a URL in the caller's values file; every target serves on :8080")

    d.zone(20, 110, 1920, 560, "namespace ticketdrop: the short Service name resolves", "blue")
    web = d.card(60, 330, "web", "the shopfront", icon="go", color="blue", width=280, port=":8080")
    gateway = d.card(500, 330, "gateway", "the public API", icon="go", color="blue", width=300, port=":8080")
    catalog = d.card(1060, 160, "catalog", "drops and prices", icon="go", color="blue", width=300, port=":8080")
    orders = d.card(1060, 330, "orders", "takes the order", icon="go", color="blue", width=300, port=":8080")
    inventory = d.card(1060, 500, "inventory", "guards the stock", icon="go", color="blue", width=300, port=":8080")
    scheduler = d.card(1600, 330, "scheduler", "2 pods, 1 leads", icon="go", color="gray", width=300, port=":9090 only")

    d.flow(web, gateway, "API_URL", "black", from_side="right", to_side="left")
    d.flow(gateway, catalog, "CATALOG_URL", "black", from_side="right", to_side="left")
    d.flow(gateway, orders, "ORDERS_URL", "black", from_side="right", to_side="left")
    d.flow(gateway, inventory, "INVENTORY_URL", "black", from_side="right", to_side="left")
    d.flow(orders, inventory, "INVENTORY_URL  (hold)", "black", from_side="bottom", to_side="top")
    d.flow(scheduler, catalog, "CATALOG_URL  (every 1s)", "violet", from_side="left", to_side="right")
    d.flow(scheduler, inventory, "INVENTORY_URL  (every 5s)", "violet", from_side="left", to_side="right")

    d.note(20, 700, "payments, fulfillment and notifications are called by nobody: their work arrives on their\n"
                    "queues. Postgres and goaws are reached in namespace data by their full names.", width=820)
    d.legend(1300, 700, [("A request: the caller waits", "black", False),
                         ("A timer call from the leading scheduler", "violet", False)])
    return d


# --------------------------------------------------------------------------
# 7. Phase 4: the network, zone by zone
# --------------------------------------------------------------------------
def aws_network():
    d = Diagram.house()
    d.title("TicketDrop on AWS: the network",
            "VPC 10.40.0.0/16   |   3 zones, a public /24 and a private /19 in each   |   one NAT gateway   |   a free S3 gateway endpoint")

    r53 = d.card(220, 120, "Route 53", "kahmedt.com, Phase 5", icon="amazonroute53", color="violet", width=300)
    customer = d.card(640, 120, "Customers", "from Phase 5", color="gray", width=240)

    d.zone(20, 230, 1880, 940, "", "black", fill=False)
    d.icon(40, 244, "amazonwebservices", size=34)
    d.text(86, 248, "AWS Cloud   -   us-east-1", size=18)

    d.zone(50, 290, 1320, 860, "VPC  10.40.0.0/16", "violet", fill=False)
    igw = d.card(220, 340, "Internet gateway", "the VPC's door to the internet", color="cyan", width=300)

    zones = [("us-east-1a", "use1-az2"), ("us-east-1b", "use1-az4"), ("us-east-1c", "use1-az6")]
    nodes, nlb = [], []
    nat = None
    for i, (az, zid) in enumerate(zones):
        x = 80 + i * 430
        d.zone(x, 440, 400, 470, f"{az}   -   {zid}", "gray")
        d.zone(x + 15, 490, 370, 160, f"public  10.40.{96 + i}.0/24", "cyan")
        nlb.append(d.card(x + 30, 540, "NLB node", "Phase 5", color="cyan", width=160, height=80))
        if i == 0:
            nat = d.card(x + 210, 540, "NAT gateway", "+ its Elastic IP", color="yellow", width=160, height=80)
        else:
            d.text(x + 216, 560, "no NAT here\n(DECISIONS 71)", size=13, hex_color="#868e96")
        d.zone(x + 15, 670, 370, 225, f"private  10.40.{i * 32}.0/19", "blue")
        nodes.append(d.card(x + 30, 730, "EKS nodes + pods", "step 7: two arm64 nodes\nPhase 5: Spot via Karpenter\nevery pod takes an IP here",
                            icon="amazoneks", color="blue", width=340, height=110))

    d.note(80, 935, "Route tables   (DNS hostnames and resolution on, which EKS needs)\n"
           "public:   0.0.0.0/0  ->  internet gateway\n"
           "private, one per zone:   0.0.0.0/0  ->  the NAT in 1a, so 1b and 1c cross zones;   S3  ->  the endpoint\n"
           "Usable addresses:  251 in each public /24,  8,187 in each private /19\n"
           "Free for later:  10.40.99.0 - 10.40.255.255,  about 61% of the VPC", color="gray", width=830)
    s3ep = d.card(970, 1040, "S3 gateway endpoint", "free; on the 3 private route tables", color="green", width=340)

    d.zone(1400, 290, 470, 860, "AWS services, outside the VPC", "gray")
    eks = d.card(1420, 340, "EKS control plane", "step 7; run by AWS, API open\nto admin_cidr only", icon="amazoneks", color="orange", width=430, height=78)
    d.card(1420, 440, "ECR", "image manifests; the layers come from S3", color="orange", width=430)
    d.card(1420, 540, "SNS + SQS", "step 8: the event bus", icon="amazonsqs", color="orange", width=430)
    d.card(1420, 640, "Secrets Manager", "step 8: database credentials", icon="awssecretsmanager", color="red", width=430)
    d.card(1420, 740, "STS", "Pod Identity: short-lived credentials", color="red", width=430)
    s3 = d.card(1420, 1040, "S3", "ECR's image layers", icon="amazons3", color="green", width=430)

    d.flow(customer, r53, "HTTPS", "black", step=1, from_side="left", to_side="right")
    d.flow(r53, igw, "alias to the NLB", "black", step=2, from_side="bottom", to_side="top")
    d.flow(igw, nlb[1], color="black", step=3, from_side="bottom", to_side="top")
    d.flow(nlb[1], nodes[1], color="black", step=4, from_side="bottom", to_side="top")
    d.flow(nodes[0], nat, "out", "cyan", from_side="top", to_side="bottom")
    d.flow(nodes[1], nat, "cross-zone", "cyan", dashed=True, from_side="left", to_side="right")
    d.flow(nat, igw, color="cyan", from_side="top", to_side="bottom")
    d.flow(igw, eks, "AWS APIs, ECR, ghcr.io, the internet", "cyan", from_side="right", to_side="left")
    d.flow(nodes[2], s3ep, "image layers", "green", from_side="bottom", to_side="top")
    d.flow(s3ep, s3, "free", "green", from_side="right", to_side="left")

    d.legend(40, 1200, [
        ("Customer traffic, from Phase 5", "black", False),
        ("Out through the one NAT", "cyan", False),
        ("Crossing zones to reach it, $0.01/GB", "cyan", True),
        ("S3, through the free endpoint", "green", False),
    ])
    return d


# --------------------------------------------------------------------------
# 8. Argo CD builds the platform, a sync wave at a time (Phases 5 to 7)
# --------------------------------------------------------------------------
def argocd_waves():
    d = Diagram.house()
    d.title("How Argo CD builds the platform",
            "make aws-up  ->  Terraform installs Argo CD and root  ->  root reads bootstrap/  ->  one wave at a time, each after the last is Healthy")

    you = d.card(40, 140, "You", "make aws-up", color="gray", width=200)
    tf = d.card(330, 140, "Terraform", "live/gitops-bootstrap", icon="terraform", color="teal", width=330)
    repo = d.card(1000, 140, "ticketdrop-gitops", "main: bootstrap/ and platform/", icon="github", color="teal", width=400)
    charts = d.card(1580, 140, "Helm chart repos", "12, one or two charts from each:\ncnpg, keda, traefik, karpenter, ...", icon="helm", color="teal", width=520, height=96)

    d.zone(20, 280, 2110, 480, "EKS cluster", "blue")
    ns = d.zone(50, 330, 680, 190, "argocd namespace", "violet")
    argo = d.card(80, 390, "Argo CD", "chart 10.20.0, 7 policies", icon="argo", color="violet", width=290)
    root = d.card(410, 390, "root", "the app that reads bootstrap/", icon="argo", color="violet", width=290)

    waves = [
        ("-1   two projects", "which repos and namespaces\nthe apps may use: platform\n+ ticketdrop (6)", "violet"),
        ("0   namespaces", "10 namespaces and\nevery NetworkPolicy", "blue"),
        ("1   gateway-api", "the 10 Gateway\nAPI CRDs", "blue"),
        ("2   seven apps", "cnpg, keda, karpenter,\ncert-manager, external-dns\n+ external-secrets (6)\n+ EBS CSI driver (6)", "blue"),
        ("3   five apps", "traefik, karpenter-nodes,\nload balancer controller\n+ secret store (6)\n+ Prometheus stack (7)", "blue"),
        ("4   seven apps", "front-door\n+ postgres (6)\n+ Tempo, OTel Collector,\nYACE, dashboards, alerts (7)", "blue"),
        ("5   services", "+ the nine Go services,\none app each, from one\nApplicationSet (6)", "blue"),
    ]
    cards = []
    for i, (title, sub, color) in enumerate(waves):
        cards.append(d.card(45 + i * 301, 590, title, sub, color=color, width=230, height=140))

    d.flow(you, tf, "runs", "teal", step=1, from_side="right", to_side="left")
    d.flow(tf, ns, "Helm: Argo CD, then root", "teal", step=2, from_side="bottom", to_side="top")
    d.flow(root, repo, "pulls bootstrap/", "violet", dashed=True, step=3, from_side="right", to_side="bottom")
    d.flow(root, cards[0], "creates, wave by wave", "violet", step=4, from_side="bottom", to_side="top")
    for a, b in zip(cards, cards[1:]):
        d.flow(a, b, "Healthy", "violet", from_side="right", to_side="left")
    d.flow(cards[5], charts, "pulls charts", "violet", dashed=True, from_side="top", to_side="bottom")

    d.note(40, 800, "A wave starts only when every app in the one before is Healthy (values-argocd.yaml's health check).\n"
           "Strict mode starts every pod denied, so the policies (0) come before the operators (2),\n"
           "and the CRDs (1, 2) before what uses them (3, 4). Everything the services need is up before them (5).\n"
           "(6) and (7) mark what Phases 6 and 7 added; the rest is Phase 5. 31 apps in all, root included.", width=880)
    d.note(960, 800, "Nothing pushes into the cluster: Argo CD pulls from GitHub and the chart repos.\n"
           "Merging to main changes what it reads; only make aws-up makes the cluster.\n"
           "make aws-down deletes the services, postgres, front-door, traefik, the Prometheus stack\n"
           "and karpenter-nodes in that order, waiting for each, then root and every other app.", color="gray", width=1000)
    d.legend(40, 930, [
        ("Terraform, from your laptop", "teal", False),
        ("Argo CD pulling from Git or a chart repo", "violet", True),
        ("Next wave, once this one is Healthy", "violet", False),
    ])
    return d


# --------------------------------------------------------------------------
# 9. Phase 5: a request through the front door on EKS
# --------------------------------------------------------------------------
def front_door():
    d = Diagram.house()
    d.title("Phase 5: a request through the front door",
            "https://smoke.kahmedt.com  ->  Route 53  ->  NLB (TCP only)  ->  Traefik (TLS ends, routes)  ->  whoami   |   "
            "http:// gets a 308 from Traefik")

    customer = d.card(40, 130, "Customer", "a browser or curl", color="gray", width=280)
    r53 = d.card(1440, 130, "Route 53   kahmedt.com", "smoke.kahmedt.com: alias A to the NLB,\nplus a TXT record, owner=ticketdrop",
                 icon="amazonroute53", color="cyan", width=480, height=96)
    le = d.card(2020, 660, "Let's Encrypt", "staging: checks the TXT,\nsigns *.kahmedt.com", icon="letsencrypt",
                color="gray", width=300, height=96)

    d.zone(20, 280, 1960, 940, "AWS us-east-1   -   VPC 10.40.0.0/16", "black", fill=False)

    d.zone(50, 330, 1330, 230, "public subnets   10.40.96.0/24, .97.0/24, .98.0/24", "cyan")
    nlb = d.zone(70, 375, 1290, 170, "NLB   internet-facing, ip targets", "cyan", fill=False)
    d.text(90, 430, "TCP only: it passes bytes on,\nnever decrypts and never sees\na URL, so it can't redirect", size=14, hex_color="#495057")
    l80 = d.card(620, 430, "listener TCP 80", "to the Traefik pod's 8000", color="yellow", width=340, height=90)
    l443 = d.card(980, 430, "listener TCP 443", "to the Traefik pod's 8443,\nstill encrypted", color="cyan", width=340, height=90)

    d.zone(50, 580, 1330, 610, "EKS cluster   -   private subnets 10.40.0.0/19, .32.0/19, .64.0/19", "blue")

    d.zone(80, 630, 470, 530, "namespace smoke", "gray")
    d.card(110, 740, "Service whoami :8080", "Traefik reads its endpoints\nand sends to the pod's IP", color="gray", width=410, height=84)
    pod = d.card(110, 880, "whoami pod :8080", "replies with the request it got", color="blue", width=410, height=80)
    d.text(110, 1010, "Phase 6: namespace ticketdrop,\nthe shopfront and the public API,\nrouted the same way through\nthis Gateway", size=14, hex_color="#868e96")

    d.zone(580, 630, 780, 530, "namespace traefik", "gray")
    d.zone(600, 680, 740, 300, "Traefik pod   (the Gateway API implementation)", "blue")
    web = d.card(620, 730, "web  :8000", "answers 308 to https://\n(values-eks.yaml); the browser\ncomes back as 2", color="yellow", width=340, height=100)
    websecure = d.card(980, 730, "websecure  :8443", "the Gateway's https listener:\nTLS Terminate, decrypts here", color="blue", width=340, height=96)
    router = d.card(980, 870, "Router", "HTTPRoute whoami:\nHost smoke.kahmedt.com -> whoami", color="blue", width=340, height=96)
    d.card(600, 1010, "Gateway ticketdrop", "listener https :8443, *.kahmedt.com\nTLS Terminate, cert kahmedt-com-wildcard\nroutes from smoke and ticketdrop",
           color="gray", width=370, height=110)
    secret = d.card(990, 1010, "Secret kahmedt-com-wildcard", "the *.kahmedt.com certificate,\nwritten by cert-manager", color="green", width=350, height=96)

    d.zone(1410, 330, 560, 860, "controllers: build it, never on the request path", "violet")
    xdns = d.card(1440, 390, "external-dns", "HTTPRoute hostname + Gateway address\n-> A and TXT records", color="violet", width=500, height=96)
    lbc = d.card(1440, 520, "AWS Load Balancer Controller", "kube-system: Traefik's Service\n-> the NLB, its targets, its SGs", color="violet", width=500, height=96)
    cm = d.card(1440, 660, "cert-manager", "Gateway's annotation -> TXT in Route 53,\nLet's Encrypt's answer -> the Secret", color="violet", width=500, height=96)

    d.flow(customer, r53, "DNS: smoke.kahmedt.com?", "black", step=1, from_side="right", to_side="left")
    d.flow(customer, l443, "https://", "black", step=2, from_side="bottom", to_side="top")
    d.flow(l443, websecure, "443 -> 8443", "black", step=3, from_side="bottom", to_side="top")
    d.flow(websecure, router, "plain HTTP", "black", step=4, from_side="bottom", to_side="top")
    d.flow(router, pod, "to the pod's IP, 8080", "black", step=5, from_side="left", to_side="right")
    d.flow(customer, l80, "http://", "yellow", from_side="bottom", to_side="top")
    d.flow(l80, web, "80 -> 8000", "yellow", from_side="bottom", to_side="top")
    d.flow(xdns, r53, "writes", "violet", dashed=True, from_side="top", to_side="bottom")
    d.flow(lbc, nlb, "makes", "violet", dashed=True, from_side="left", to_side="right")
    d.flow(cm, le, "DNS-01 order", "violet", dashed=True, from_side="right", to_side="left")
    d.flow(cm, secret, "writes", "violet", dashed=True, from_side="left", to_side="right")

    d.legend(40, 1250, [
        ("The request, HTTPS", "black", False),
        ("Plain HTTP, redirected", "yellow", False),
        ("A controller making something", "violet", True),
    ])
    d.note(520, 1250, "Port 80: Traefik's web entrypoint answers every request with a 308 to https://.\n"
           "The redirect is in values-eks.yaml, before any route; nothing is set in AWS.\n"
           "Port 443: Traefik's websecure entrypoint is the Gateway's https listener.\n"
           "TLS Terminate: Traefik decrypts here, and whoami gets plain HTTP on 8080.", width=700)
    d.note(1260, 1250, "NetworkPolicies on the way (strict mode)\n"
           "traefik   from-nlb: 8000 and 8443 in, from the public /24s\n"
           "traefik   to-backends: out to whoami on 8080\n"
           "smoke     from-traefik: 8080 in, from Traefik", color="gray", width=620)
    return d


# --------------------------------------------------------------------------
# Excalidraw JSON -> SVG
# --------------------------------------------------------------------------
FONT = "ui-sans-serif, system-ui, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif"


def to_svg(elements, title, files=None, background="#ffffff"):
    files = files or {}
    xs, ys, xe, ye = [], [], [], []
    for e in elements:
        if e["type"] in ("arrow", "line"):
            for px, py in e["points"]:
                xs.append(e["x"] + px); xe.append(e["x"] + px)
                ys.append(e["y"] + py); ye.append(e["y"] + py)
        else:
            xs.append(e["x"]); ys.append(e["y"])
            xe.append(e["x"] + e["width"]); ye.append(e["y"] + e["height"])
    pad = 24
    x0, y0 = min(xs) - pad, min(ys) - pad
    w, h = max(xe) - x0 + pad, max(ye) - y0 + pad

    out = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{x0:.0f} {y0:.0f} {w:.0f} {h:.0f}" '
        f'role="img" aria-label="{html.escape(title)}" font-family="{FONT}">',
        f'<rect x="{x0:.0f}" y="{y0:.0f}" width="{w:.0f}" height="{h:.0f}" fill="{background}"/>',
    ]
    markers = {}
    body = []
    for e in elements:
        stroke, fill = e["strokeColor"], e.get("backgroundColor", "transparent")
        fill = "none" if fill == "transparent" else fill
        dash = ' stroke-dasharray="7 6"' if e.get("strokeStyle") == "dashed" else ""
        sw = e.get("strokeWidth", 2)
        t = e["type"]
        if t == "image":
            body.append(f'<image x="{e["x"]:.1f}" y="{e["y"]:.1f}" width="{e["width"]:.1f}" height="{e["height"]:.1f}" '
                        f'href="{files[e["fileId"]]["dataURL"]}"/>')
        elif t == "rectangle":
            body.append(f'<rect x="{e["x"]:.1f}" y="{e["y"]:.1f}" width="{e["width"]:.1f}" height="{e["height"]:.1f}" '
                        f'rx="10" fill="{fill}" stroke="{stroke}" stroke-width="{sw}"{dash}/>')
        elif t == "ellipse":
            body.append(f'<ellipse cx="{e["x"] + e["width"] / 2:.1f}" cy="{e["y"] + e["height"] / 2:.1f}" '
                        f'rx="{e["width"] / 2:.1f}" ry="{e["height"] / 2:.1f}" fill="{fill}" stroke="{stroke}" stroke-width="{sw}"/>')
        elif t in ("arrow", "line"):
            pts = " ".join(f'{e["x"] + px:.1f},{e["y"] + py:.1f}' for px, py in e["points"])
            mid = "m" + stroke.lstrip("#")
            markers[mid] = stroke
            end = f' marker-end="url(#{mid})"' if t == "arrow" else ""
            body.append(f'<polyline points="{pts}" fill="none" stroke="{stroke}" stroke-width="{sw}"{dash}{end}/>')
        elif t == "text":
            lines = e["text"].split("\n")
            size = e["fontSize"]
            lh = size * 1.25
            centred = e.get("textAlign") == "center"
            tx = e["x"] + e["width"] / 2 if centred else e["x"]
            anchor = "middle" if centred else "start"
            if fill != "none":  # an arrow label: clear the line behind it
                longest = max(len(line) for line in lines) * size * 0.56 + 10
                body.append(f'<rect x="{tx - longest / 2:.1f}" y="{e["y"] - 2:.1f}" width="{longest:.1f}" '
                            f'height="{lh * len(lines) + 4:.1f}" rx="4" fill="#ffffff"/>')
            weight = ' font-weight="600"' if e.get("containerId") and fill == "none" else ""
            spans = "".join(
                f'<tspan x="{tx:.1f}" y="{e["y"] + lh * i + size:.1f}">{html.escape(line)}</tspan>'
                for i, line in enumerate(lines))
            body.append(f'<text font-size="{size}" text-anchor="{anchor}" fill="{stroke}"{weight}>{spans}</text>')
    out.append("<defs>")
    for mid, colour in markers.items():
        out.append(f'<marker id="{mid}" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" '
                   f'orient="auto-start-reverse"><path d="M0 0L10 5L0 10z" fill="{colour}"/></marker>')
    out.append("</defs>")
    # Shapes first, then connectors, then text, so labels are never covered.
    order = {"<rect": 0, "<elli": 0, "<imag": 0, "<poly": 1, "<text": 2}
    labels = [b for b in body if b.startswith("<rect") and 'rx="4"' in b]
    rest = [b for b in body if b not in labels]
    rest.sort(key=lambda b: order[b[:5]])
    texts = [b for b in rest if b.startswith("<text")]
    out += [b for b in rest if not b.startswith("<text")] + labels + texts
    out.append("</svg>")
    return "\n".join(out)


DIAGRAMS = {
    "order-journey": ("The journey of one order through the services", order_journey),
    "phase2-cluster": ("The system on Docker Desktop Kubernetes in Phase 2", phase2_cluster),
    "aws-target": ("The finished platform on AWS", aws_target),
    "delivery": ("How a code change reaches the cluster", delivery),
    "scaling-loop": ("The scaling loop a ticket drop sets off", scaling_loop),
    "service-calls": ("Which services call which, by URL", service_calls),
    "aws-network": ("The AWS network: three zones, their subnets, one NAT and the S3 endpoint", aws_network),
    "argocd-waves": ("Terraform installs Argo CD and root, and root creates each app a sync wave at a time, from -1 to 5", argocd_waves),
    "front-door": ("Phase 5: a request through Route 53, the NLB and Traefik to whoami, and the controllers that build each part", front_door),
}

if __name__ == "__main__":
    for name, (title, build) in DIAGRAMS.items():
        d = build()
        path = os.path.join(HERE, name)
        d.save(path)
        with open(path + ".excalidraw") as f:
            saved = json.load(f)
        elements = saved["elements"]
        with open(path + ".svg", "w") as f:
            f.write(to_svg(elements, title, saved["files"], saved["appState"]["viewBackgroundColor"]))
        print(f"{name}: {len(elements)} elements")
