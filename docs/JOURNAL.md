# Journal

One entry per phase, written by me when the phase ends and before the next one
starts. The facts live in [DECISIONS.md](DECISIONS.md),
[TROUBLESHOOTING.md](TROUBLESHOOTING.md) and [PROOF.md](PROOF.md); this page
is what I make of them.

Each entry answers the same six questions, so that at the end I can say of any
part of the system: I built this, this was the problem, this is why I chose
this approach, this is what broke, this is what I changed, and this is what I
would do differently at a different scale.

While a phase is under way, add a dated line to its **Notes** as things happen.
A surprise, a wrong assumption, a number, a dead end. One line is enough; the
entry is written from these.

---

## Entry template

```markdown
## Phase N: <name>

Dates: <start> to <end>. Exit check: <the check from the plan, and whether it passed>.

### Notes
- <date>: <what happened>

### 1. The problem
What this phase had to solve, and what would have gone wrong without it.

### 2. What I built
In a few lines. What I wrote myself and what I was given.

### 3. Why this approach
The two or three decisions that mattered most, the alternatives I turned down,
and what each choice cost. Link the DECISIONS entries.

### 4. What broke
What failed, on purpose or not, and how I found the cause. Link the
TROUBLESHOOTING entries and the evidence.

### 5. What I changed
What the failures or the measurements made me do differently.

### 6. At a different scale
What I would do for a tenth of the load, and for a hundred times it, and what
signal would tell me it was time to change.

### Evidence
Links to check runs in PROOF.md and files in `evidence/phase-N/`.
```

---

## Phase 1: Services, local

Dates: 3 October 2026 to 6 October 2026. Exit check: a simulated drop finishes with every
order ticketed or failed and tickets issued within capacity; killing a service
mid-run causes redelivery without duplicates; a poison message lands in the
dead-letter queue. It passed, and I reran it on my machine on 13 October.
The load test was added on 17 November, after Phase 2: `make demo-drop` must
pass with nothing oversold. It passes at 1,000, 2,000 and 4,000 customers on
compose.

The service code in this phase was written for me. My part was to read it, run
it, break it and understand why it is built this way.

The record for this phase: DECISIONS 1 to 24 and 56, TROUBLESHOOTING 1 to 3
and 8, and the runs in PROOF.md. The runs dated 6 October were made in a cloud
container, not on my machine. I ran the checks myself on 13 October. The load
test runs on 17 November were made for me on my machine.

### Notes
October 13, 2026: Explored all the built services, trying to understand how they all connect and work together.
November 17, 2026: First k6 run on the cluster, 200 customers for 200 tickets. Passed.
November 17, 2026: 1,000 customers on the cluster failed twice: 433 and then 679 customers were told the box office could not be reached while tickets were still left. Nothing was oversold.
November 17, 2026: The cause was the one stock row per tier. Every hold waited for the previous one to commit, so about 120 holds a second at most, and orders gave up on inventory after 2s.
November 17, 2026: Some of those holds still went through after orders had given up, so tickets were held with no order until the hold expired.
November 17, 2026: Chose batching holds over moving stock to Valkey. On compose, 2,000 customers went from 1,456 refused to 0, and p95 buy time from 2,013 ms to 33 ms.
November 17, 2026: 4,000 customers passed on compose. Orders now took up to 75s to finish, because fulfillment is throttled on purpose.
November 17, 2026: Restarted inventory on the cluster to measure batching there, but the pod still ran the old image. The node keeps its own copy of `dev`.
November 17, 2026: Loaded the new inventory image into the node by hand and restarted it. 1,000 customers on the cluster passed: 0 refused, p95 buy time 110 ms.
November 17, 2026: 2,000 customers on the cluster failed. Postgres ran out of connections, so orders could not write 115 orders after their holds were granted.
November 17, 2026: The same run lost most of its drop-page polls to port 8088, which closes connections above about 1,024 before they reach Traefik.
November 17, 2026: Gave each service's database pool a fixed size, 83 connections at most out of 97. 1,000 customers passed again on the cluster and Postgres peaked at 65.

### 1. The problem
1. Needed to understand how the services work together, and prove they survive failures, before packaging them for Kubernetes.
2. Needed to know what happens when a real crowd hits a drop at once, not just 600 orders placed one after another.

### 2. What I built
1. The service code was written for me. I read through it, then ran the local stack.
2. The load test was written for me: a k6 crowd in `loadtest/drop.js` that waits on the shopfront for the drop to open, buys once each and watches its order, and `make demo-drop`, which then checks the databases for overselling, unfinished orders and tickets held with no order. It runs on compose or on the cluster.
3. Inventory now grants holds in batches: every request that queued while the last batch committed goes into one transaction.

### 3. Why this approach
1. The choices are in DECISIONS 1 to 24.
2. Batching instead of Valkey, because the row lock and the `CHECK (available >= 0)` still decide who gets a ticket, and there is no second store to keep in step. The cost is that a batch fails together, and one goroutine per pod does all the granting (DECISIONS 56).
3. DECISIONS 16 had predicted this bottleneck. It now has a superseded note saying the prediction held.

### 4. What broke
1. Broke it on purpose with `make drop-check`: 600 orders for 1000 tickets, with payments killed mid-run. Every accepted order finished (370 ticketed, 40 failed), replayed events changed nothing, and the poison message reached the dead-letter queue.
2. Broke it again with `make outage-check`: the payment provider down and the scheduler's leader killed. The standby took over 2s later, all 5 orders failed when their holds expired, the tickets went back to stock, and retrying the dead-lettered payments charged nobody.
3. The load test broke it for real at 1,000 customers on the cluster. Sampling `pg_stat_activity` showed almost every session waiting on the stock row's lock, and the one holding it was flushing its commit to disk. Customers were turned away while tickets were left, and up to 32 tickets were held with no order.
4. A rebuilt `inventory:dev` image never reached the cluster, even after a rollout restart. I found it because the new batch metric was missing and the pod's image digest did not match the one I built (TROUBLESHOOTING 8). So the before and after comparison was done on compose.

### 5. What I changed
1. Nothing after the first two checks. Both passed.
2. Inventory grants holds in batches. At 2,000 customers on compose, refused buys went from 1,456 to 0 and the p95 buy time from 2,013 ms to 33 ms. drop-check for every kill, outage-check and the 400-for-100 race still pass.
3. On the cluster, 1,000 customers now pass with batching. The Postgres connections ran out at 2,000, so every pool now has a fixed size (TROUBLESHOOTING 9, DECISIONS 57). 2,000 has not been rerun, because port 8088 cannot carry more than about 1,024 customers from my machine (TROUBLESHOOTING 10).

### 6. At a different scale

### Evidence
1. The screenshots in [evidence/phase-1/](evidence/phase-1/).
2. The load test runs, before and after batching, in [PROOF.md](PROOF.md).
3. The lock waits in [4-hot-row-lock-waits.txt](evidence/phase-1/4-hot-row-lock-waits.txt), the failed cluster run in [5-demo-drop-1000-second-run.txt](evidence/phase-1/5-demo-drop-1000-second-run.txt), and the k6 summaries in [3](evidence/phase-1/3-k6-1000-customers-summary.json), [6](evidence/phase-1/6-k6-2000-one-hold-per-transaction.json), [7](evidence/phase-1/7-k6-2000-batched-holds.json) and [8](evidence/phase-1/8-k6-4000-batched-holds.json).

---

## Phase 2: Kubernetes packaging on Docker Desktop

Dates: to . Exit check: the drop passes through the Gateway; KEDA scales
`fulfillment` 0 → N → 0 on queue depth.

### Notes
October,13 2026: Run the application locally on my docker desktop kind cluster
November 13, 2026: Proved the cluster enforces NetworkPolicy. A blocked call times out after 3s, it is not refused.
November 13, 2026: Applied DNS first, then the nine service policies, then default-deny, and restarted everything. All 15 pods came back Ready.
November 14, 2026: Installed KEDA 2.21.0. The kubectl dry run failed on one CRD, but helm install was fine.
November 14, 2026: Took `replicas` out of fulfillment's Deployment. Same pod, no restart, still 1 replica.
November 14, 2026: Gave KEDA its own placeholder Secret for goaws, so it never reads fulfillment's database password.
November 15, 2026: Applied the ScaledObject on an empty queue and fulfillment went from 1 to 0 in 6s.
November 15, 2026: 1500 orders through 8088. First pod Ready in 6s, 3 pods at the peak, back to 0 pods 61s after the queue emptied. Nothing pending, nothing in the DLQs.
November 17, 2026: First drop-check against the cluster, with 60 orders. One check failed: payments had already finished every order when its pod was deleted. Too few orders, not a bug.
November 17, 2026: Exit drop through the Gateway: 600 orders for 1000 tickets, 418 accepted, 182 sold out, 918 tickets issued. Deleted the payments pod mid-run and every order still finished 12s later. Fulfillment went 0 to 3 to 0 by itself. drop check passed.

### 1. The problem
1. No kubernetes cluster to run the application.
2. No SNS/SQS services, database, single charts
### 2. What I built
1. Created the cluster on Docker Desktop's kind provisioner: one node, Kubernetes 1.36.4.
2. Created ticketdrop with enforce: restricted, and data unenforced.
3. One cluster with six databases (Scheduler, Inventory, Fulfillment, Catalog, Payments, Orders).
4. Applied the pg_hba.conf method to isolate each user to their database.
5. Images are now tagged ticketdrop/<svc>:dev, not latest, after Always and latest were ruled out.
6. The ticketdrop/gateway:dev test pod was refused until the four security settings were in the pod spec. The first manifest had them at the wrong level and written as dotted keys.
7. Deployed goaws in data with a ConfigMap, a Deployment with probes and requests, and a Service.
8. Created ticketdrop-gitops infrastructure GitHub repo.
9. Installed CloudNativePG with Helm into cnpg-system, labelled restricted.
10. Wrote one shared Helm chart, with a values file for each of the nine services, and installed them as nine releases.
11. Added the PDB and topology spread to the chart. Six services run two replicas, so 15 pods in total.
12. Installed the Gateway API CRDs and Traefik, then wrote the Gateway and the HTTPRoute. The shop now answers on localhost:8088 with no port-forward.
13. Wrote a NetworkPolicy template in the chart, with each service's callers and calls in its values file, plus default-deny and DNS as plain manifests in platform/network-policies/.
14. Installed KEDA with Helm into its own keda namespace, labelled restricted, watching only ticketdrop.
15. Added an autoscaling switch to the chart. With it on, the Deployment has no replicas line, so KEDA's HPA can own the count. Only fulfillment has it on.
16. Added a TriggerAuthentication and a placeholder Secret to the chart, so KEDA can sign its calls to goaws. On EKS one value switches it to an IAM role.
17. Added a ScaledObject to the chart: fulfillment scales from 0 to 5 on its queue, 100 messages per pod.
18. drop-check now runs against the cluster with `TARGET=cluster`: orders through 8088, catalog and goaws through port-forwards, SQL through kubectl exec, and the kill is a pod delete. The script change was written for me.

### 3. Why this approach
1. I put `enforce: restricted` on the ticketdrop namespace, so a pod has to be locked down before it can land there: `runAsNonRoot` and a `RuntimeDefault` seccomp profile on the pod, `allowPrivilegeEscalation: false` and all capabilities dropped on the container. A pod that breaks the rule is refused when it is created, not found later. The service images already run as non-root (UID 65532), so the rule costs them nothing, but Pod Security reads only the pod spec, so the four settings have to be written there even when the image is fine. The cost is that every pod in the namespace has to carry them, including throwaway test pods. data stays unenforced because the goaws image runs as root. See DECISIONS 27 and 34, and [the refused pod](evidence/phase-2/02-restricted-rejects-root-pod.txt).
2. Normally, Postgres grants each user access to all other databases, but we using the pg_hba.conf when setting up the cluster allows proper isolation of each user to their own database.
3. Remember, a databaseRole and RBAC role are slightly different. The databaseRole creates a database user, while a normal RBAC role creates a role with permissions. Also, the database role exists and applies only within the database server.
4. catalog comes from the bootstrap, and the other five have DatabaseRole and Database objects. 
5. pg_hba was chosen over REVOKE. orders reached its own database and was refused on catalog.
6. Objects use reclaim policy retain. 
7. Passwords are kept in ignored files, with Secrets created by hand and a backup script.
8. One release per service, so each one upgrades and rolls back alone (DECISIONS 35).
9. The PDB only renders above one replica, and the three queue consumers stay at one because their messages can wait in the queue (DECISIONS 39 to 41).
10. Only the Gateway API, not Traefik's own CRDs, so the routes should carry over to EKS (DECISIONS 42 to 48).
11. Tested NetworkPolicy on this cluster before writing any, so the rules are proven here and not left for EKS (DECISIONS 49).
12. Each service names the exact pods it may call and be called by, instead of one rule for the whole namespace, which would let a test pod reach Postgres. A test pod is now refused Postgres and goaws, and an order still ends ticketed (DECISIONS 50 and 51).
13. Default-deny and DNS cover the whole namespace, so they are plain manifests: nine releases cannot own one object (DECISIONS 50).
14. KEDA watches only ticketdrop, so a ScaledObject anywhere else is ignored. Its CRDs belong to the release, so uninstalling it deletes every ScaledObject (DECISIONS 52).
15. Left replicas out of the scaled Deployment, so a helm upgrade does not reset what the HPA set (DECISIONS 53).
16. KEDA gets its own Secret instead of reading fulfillment's env, because reading the env would also hand it the database password (DECISIONS 54).
17. Polling every 5s and a 60s cooldown, so a drop gets a pod in seconds and the pods go a minute after it, not five. On AWS that is a paid request every 5s (DECISIONS 55).
18. The kill in the cluster is `kubectl delete pod --grace-period=0 --force`, the closest thing to a node dying. The Deployment brings a new pod, so nothing has to be restarted by hand.

### 4. What broke
1. After restricting label to the ticketdrop namespace, the test pod with the nginx image was restricted from being scheduled on the node because the image run as a root user. So, only pods that run as nonroot are allowed to be placed within that namespace, as enforced by the Pod Security Admission Controller
2. The first helm upgrade --install failed on a relative -f path.
3. The roles and databases files were first missing namespace: data.
4. helm lint could not load my values.yaml, because of a note written as plain text (TROUBLESHOOTING 4).
5. My first PDB had no end to its if, and my first topology spread was a map with topologyKey twice. It also used zone with DoNotSchedule, which would have left every pod Pending on a node with no zone label.
6. The Traefik chart rejected my values: redirectTo does not exist, and I typed fault for false (TROUBLESHOOTING 5).
7. My HTTPRoute had an uppercase name, no namespace on the parentRef, and sent /v1 to catalog when it should go to the gateway.
8. `kubectl apply --dry-run=server` on the KEDA chart failed: the scaledjobs CRD is too big for kubectl's last-applied annotation. `--server-side` passed, and helm install never had the problem.
9. On install, the KEDA metrics server's image pull failed with a short read, so my wait timed out. It pulled on the retry and came up.
10. My first ScaledObject sat in the chart's templates with a fixed name and no triggers, so every release would have tried to create it. I also put autoscaling in KEDA's values, where it does nothing. Both were caught before any upgrade.
11. A pod watch I left running in the background kept my capture script from finishing, until I killed it.
12. A port-forward started in the background was not ready when the next curl ran, so it failed to connect. Waiting a few seconds fixed it.
13. The 60-order drop-check failed one check because payments had no work left when it was deleted. 600 orders fixed it.
14. My first rebuild left ticketdrop stuck in Terminating. KEDA's rights over the ScaledObject come from a RoleBinding inside ticketdrop, so deleting the namespace took them away and KEDA could not drop its finalizer. Everything I installed into ticketdrop after that was refused, and db-secrets.sh stopped after catalog (TROUBLESHOOTING 6 and 7).
### 5. What I changed
1. The ConfigMap's Host was fixed to goaws.data.svc.cluster.local, and the ConfigMap needed a pod restart because of subPath.
2. Ten queues listed.
3. Made the http port optional with `http: null`, because only five of the nine services serve 8080.
4. Moved the public port to 8088, because 8080 is taken on my machine and I cannot bind below 1024.
5. The autoscaler in the values for a microservice is inverted, meaning that the replicas block in deployment template only runs when the final boolean value is true, and skipped when its false. 
6. Dry runs of charts with big CRDs now use `kubectl apply --server-side --dry-run=server`.
7. Every new call between services is now a values change, or it times out (DECISIONS 51).
8. Check a port-forward is listening before using it.
9. The exit run uses enough orders that the kill always lands mid-run.
10. Teardown now uninstalls the services before deleting their namespace, and deletes data before CloudNativePG. The order and the reasons are in the Phase 2 workbook. The rebuild commands stop at the first failure.
### 6. At a different scale

### Evidence
1. The screenshots and evidence texts in [evidence/phase-2/](evidence/phase-2/).
2. The KEDA run, 0 to 3 to 0, in [PROOF.md](PROOF.md), [10-fulfillment-scale-0-n-0.txt](evidence/phase-2/10-fulfillment-scale-0-n-0.txt) and [10-fulfillment-scaled-up.png](evidence/phase-2/10-fulfillment-scaled-up.png).
3. The exit drop in [exit-drop-through-gateway.txt](evidence/phase-2/exit-drop-through-gateway.txt), [exit-pod-deleted-mid-drop.txt](evidence/phase-2/exit-pod-deleted-mid-drop.txt) and [exit-fulfillment-scale-0-n-0.txt](evidence/phase-2/exit-fulfillment-scale-0-n-0.txt).

---

## Phase 3: CI

Dates: November 18 to November 19, 2026. Exit check: a PR touching one service builds only that service; a
failing test or a critical CVE blocks the merge; in the GitOps repo a chart
that fails lint, kubeconform or the kind install blocks the merge.

I set up the settings and the rulesets and merged the PRs. The workflows, the
scripts and the proof PRs were written for me on 19 November, and I read them
and asked why.

### Notes
November 18, 2026: Turned on SHA pinning and read-only tokens in both repos, and made the two rulesets require `ci-ok` before it existed.
November 19, 2026: The first local checks found 15 reachable vulnerabilities on Go 1.27.1 and 21 lint issues. Moved to Go 1.27.4 everywhere.
November 19, 2026: Docker Desktop was killed for memory and my build-and-scan capture ran against nothing. Reran it after starting Docker again.
November 19, 2026: `gh run list --workflow ci` found no workflow, because nothing had run it yet. Opening the PR fixed that.
November 19, 2026: Added block force pushes and restrict deletions to both rulesets, then tied `ci-ok` to GitHub Actions.
November 19, 2026: First PR run built all nine images, because `.github/` changed. 1m22s to 1m54s per image. All nine missed the Trivy cache on the first run of the day.
November 19, 2026: Merged PR #4. Proof PRs: orders comment built only orders, docs built nothing, a failing test and an old alpine base were both blocked.
November 19, 2026: The GitOps kind test failed twice before it passed: cloud-provider-kind had its own Gateway API CRDs, and shellcheck checked lib.sh alone.
November 19, 2026: The NetworkPolicy probe got through from `ticketdrop`. A new pod is not policed for its first second, on kind and on Docker Desktop.
November 19, 2026: Third kind run passed: everything Available in 99s, 16 of 16 checks, 3m27s for the job.
November 19, 2026: GitOps proof PR set orders' pool size to "10x". Lint passed, orders crashed on start, the kind test failed and the PR was blocked. rebuild.sh also blamed three services that were fine.

### 1. The problem
1. "It works" meant I ran the checks on my laptop. Nothing stopped a broken commit reaching `main`.
2. The GitOps repo had nothing checking that the manifests are valid or that the stack comes up from them.

### 2. What I built
1. The repo settings and the two rulesets, by hand.
2. The app CI was written for me: `changes` works out which images to build, `go` runs vet, lint, `-race` tests and govulncheck, `build` builds and scans each changed image for both CPUs, and `ci-ok` is the one required check.
3. The GitOps CI was written for me: `lint` runs shellcheck and `scripts/validate.sh`, and `kind` installs the whole stack on a kind cluster with my own `rebuild.sh` and `check.sh`.

### 3. Why this approach
1. Our own change-detection script, because each Dockerfile copies only `go.mod`, `go.sum`, `pkg/` and its own service, and doubt builds all nine (DECISIONS 59).
2. One required `ci-ok` per repo that checks each job's result, and only GitHub Actions may report it (DECISIONS 58, 64).
3. Trivy from its image by digest, failing only on a fixable CRITICAL, after its action's tags were hijacked in March (DECISIONS 63).
4. The kind test runs my scripts unchanged, so a fix at home is a fix in CI (DECISIONS 67).

### 4. What broke
1. Go 1.27.1 had 15 reachable vulnerabilities and the first lint run found 21 issues (TROUBLESHOOTING 12, 13).
2. Docker Desktop was killed for memory while I captured evidence (TROUBLESHOOTING 14).
3. cloud-provider-kind installed Gateway API CRDs of its own, and `rebuild.sh` could not apply ours over them (TROUBLESHOOTING 16).
4. The NetworkPolicy probe was let through. A new pod has about a second before its policies apply, which DECISIONS 49 had missed (TROUBLESHOOTING 18).
5. My one-service proof PR failed `make vet` on its own comment. The check worked (TROUBLESHOOTING 19).
6. With only orders crashing, `rebuild.sh` said four services had timed out. The pod list showed the real one (TROUBLESHOOTING 20).

### 5. What I changed
1. Go 1.27.4 and `x/text` v0.41.0 in `go.mod` and all nine Dockerfiles, base images pinned by digest.
2. Runs on `main` are grouped by commit so none is cancelled, and `main` is rebuilt and scanned every Monday (DECISIONS 65).
3. cloud-provider-kind runs with `--gateway-channel disabled`, and the probe waits 5s before it calls.

### 6. At a different scale

### Evidence
1. Phase 2 merged before this phase started, in [00-phase-2-merged.txt](evidence/phase-3/00-phase-2-merged.txt), and the repo settings in [00-actions-settings.txt](evidence/phase-3/00-actions-settings.txt).
2. The local checks, the first PR run and the proof PRs in [evidence/phase-3/](evidence/phase-3/).
3. The exit check in [PROOF.md](PROOF.md).
4. The kind install test in [08-kind-install-test.txt](evidence/phase-3/08-kind-install-test.txt) and the new-pod window in [fail-8-networkpolicy-new-pod-window.txt](evidence/phase-3/fail-8-networkpolicy-new-pod-window.txt).

## Phase 4: AWS with Terraform

Dates: November 23 to November 28, 2026. Exit check: `make aws-up` gives Ready nodes, and
`make aws-down` leaves nothing billing. Both are timed.

I did step 1 by hand, wrote the step 5 jobs, and ran the applies and destroys
from my laptop, except step 6's second destroy, which was run for me. Steps 2,
3, 4, 6, 7, 8 and 9, and the fixes to my step 5 jobs, were written for me.

### Notes
November 22, 2026: The account check found a dangling delegation on `kahmedt.com`: Porkbun still named the name servers of a deleted Route 53 zone. Made a new zone and pointed Porkbun at it the same day.
November 22, 2026: Set up IAM Identity Center and the `ticketdrop` SSO profile, so the CLI no longer needs a stored key.
November 23, 2026: The first orphan check found a multi-Region KMS key that Identity Center's setup had left unused, with a replica in us-west-2. Scheduled both for deletion (TROUBLESHOOTING 21).
November 23, 2026: Applied the state bucket, 6 resources, then moved its own state into it. The plan after the move changed nothing (DECISIONS 68).
November 24, 2026: Applied `live/foundation`: imported the zone, the budget and the OIDC provider, and added the three CI roles and nine ECR repositories (DECISIONS 69).
November 25, 2026: The CI roles trusted the wrong `sub` format. This repo issues GitHub's immutable subjects, which carry the owner and repo IDs, so every role would have refused CI. Fixed and applied before the first run.
November 26, 2026: My step 5 jobs had five bugs, all found before the first run: an empty `AWS_REGION`, the budget email missing from the plan, tflint not finding its config, Trivy failing on the state bucket's key, and a summary full of no-op resources.
November 26, 2026: PR #17's plan ran as the plan role, the merge applied as the apply role with no changes, and a throwaway PR #18 showed a PR cannot take the apply role (DECISIONS 70).
November 27, 2026: Applied the network: 24 resources, the NAT took 1m57s. Plan clean afterwards, and every subnet tagged (DECISIONS 71).
November 27, 2026: My destroy sat at a confirmation prompt the pipe was hiding, for almost two hours, and left the state lock behind when it died. Released the lock, destroyed with `-auto-approve`, orphan check exit 0. About $0.10 (TROUBLESHOOTING 22).
November 27, 2026: Step 7's EKS plan is 60 to add. Trivy raised two CRITICALs inside the EKS module, the public endpoint and the nodes' open egress, both accepted with a reason (DECISIONS 72, 73).
November 27, 2026: Applied EKS: 60 resources in 848s, both nodes Ready and arm64. Then the NetworkPolicy check failed before the policy: pods on different nodes could not reach each other on port 80. The module's node security group only opens 53 and 1025-65535 between nodes (TROUBLESHOOTING 23).
November 27, 2026: After the fix: default-deny blocked the probe. The new-pod window is on EKS too: in standard mode a new pod's first three calls, about 1.5s, got through; in strict mode none did (TROUBLESHOOTING 18). Keeping standard.
November 27, 2026: Changed my mind and made strict the default. A pod getting traffic out before its policy applies is not what I want, and our services retry their startup connections anyway.
November 28, 2026: Step 8's apply waited 20 minutes for CoreDNS and timed out. Strict mode starts every pod denied and nothing allowed CoreDNS. A policy made with the cluster fixed it: 2 added, 1 destroyed (TROUBLESHOOTING 24).
November 28, 2026: Published one of each event type to SNS. Each arrived only in the queues whose filter names it. Destroyed 142, nothing billable found.
November 30, 2026: First timed run of my two commands. `make aws-up` from nothing: 142 added, two Ready nodes, 17m05s. `make aws-down`: 141 destroyed, nothing billable found, 13m42s.
November 30, 2026: CloudTrail showed the CoreDNS timeout I saved was a retry, not the first attempt, and the DNS-in rule had only been tried from a host-network pod. Corrected the record (TROUBLESHOOTING 24).
November 30, 2026: PR #24's `plan-cluster` ran as the CI plan role for the first time and passed: 142 to add (DECISIONS 78).

### 1. The problem
1. Everything ran on my laptop. There was no network, cluster, queue or secret on AWS, and CI had no way in without a stored key.
2. The cluster bills by the hour, so it has to come up and go away completely, and I need to see that nothing is left.

### 2. What I built
1. The account, by hand: Identity Center, the budget and the `kahmedt.com` zone.
2. The state bucket and `live/foundation`, which stay up: GitHub's OIDC provider, three CI roles and nine ECR repositories.
3. Plan on PR and apply on merge for `foundation`. I wrote the jobs, and five bugs in them were fixed before the first run.
4. `live/cluster`, which goes up and down: the VPC, EKS 1.36 with two arm64 nodes, the topic with five queues and five DLQs, six database secrets, seven pod roles, and what Karpenter needs.
5. `make aws-up`, `make aws-down` and the orphan check, and a plan of the cluster layer on PRs.

### 3. Why this approach
1. CI gets an hour of credentials through OIDC, and each role trusts one exact subject, so there is no AWS key in GitHub (DECISIONS 69).
2. One NAT gateway, not one per zone, because the cluster is only up for a session (DECISIONS 71).
3. The EKS API answers one address, access is by access entries, and pods get AWS access through Pod Identity (DECISIONS 72, 76).
4. NetworkPolicy in strict mode. I kept standard at first, then changed my mind, because a pod should not get traffic out before its policy applies (DECISIONS 74).
5. SNS and SQS copy the goaws setup, so the services only change two environment variables (DECISIONS 75).
6. Database passwords are never in state, and the secrets are deleted outright at destroy (DECISIONS 77).
7. CI plans the cluster layer but never applies it. It goes up and down from my laptop (DECISIONS 78).

### 4. What broke
1. Porkbun still pointed `kahmedt.com` at a Route 53 zone that no longer existed.
2. Identity Center's setup left an unused KMS key in two regions (TROUBLESHOOTING 21).
3. The CI roles trusted the old subject format, and would have refused every run (DECISIONS 69).
4. My destroy sat at a hidden prompt for almost two hours and left the state lock behind (TROUBLESHOOTING 22).
5. Pods on different nodes could not reach each other on port 80 (TROUBLESHOOTING 23).
6. Under strict mode CoreDNS never turned Ready, and the apply timed out (TROUBLESHOOTING 24).

### 5. What I changed
1. Every capture that applies or destroys passes `-auto-approve` or applies a saved plan, so no prompt can hide in a pipe.
2. The node security group lets nodes reach each other on every port, and NetworkPolicy decides what a pod may reach.
3. CoreDNS's policy is created with the cluster, before its add-on has to be ready.
4. The node AMI is pinned like the add-ons, so a plan never rolls the nodes by itself.
5. The roles trust GitHub's immutable subjects, which carry the owner and repository IDs.

### 6. At a different scale

### Evidence
1. The exit check: [09-aws-up-timed.txt](evidence/phase-4/09-aws-up-timed.txt) and [09-aws-down-timed.txt](evidence/phase-4/09-aws-down-timed.txt), with the orphan check at its end.
2. Plan on PR and apply on merge in [05-plan-on-pr.png](evidence/phase-4/05-plan-on-pr.png) and [05-apply-on-merge.txt](evidence/phase-4/05-apply-on-merge.txt), and the cluster's plan in [09-plan-cluster-ci.txt](evidence/phase-4/09-plan-cluster-ci.txt).
3. A new pod's first seconds in [standard](evidence/phase-4/07-new-pod-window-standard.txt) and [strict](evidence/phase-4/07-new-pod-window-strict.txt) mode.
4. The event fan-out in [08-fanout-by-event-type.txt](evidence/phase-4/08-fanout-by-event-type.txt).
5. What failed: the four `fail-` files in [evidence/phase-4/](evidence/phase-4/).

## Phase 5: GitOps platform

Dates: December 1 to December 6, 2026. Exit check: every app Synced and Healthy
from `make aws-up` alone, a trusted certificate on `smoke.kahmedt.com`, a
Karpenter node up and down, and `make aws-down` leaving nothing billing. Passed
on December 6 (PROOF.md).

Steps 1 to 5 were written for me. I ran every apply, destroy and capture.

### Notes
December 2, 2026: Step 2 gives each add-on its own Application in `bootstrap/`, ordered by sync wave: the project at -1, the namespaces and their policies at 0, the Gateway API CRDs at 1, CloudNativePG and KEDA at 2, Traefik at 3 (DECISIONS 80).
December 2, 2026: A wave waits for the one before it to be Healthy. Policies come before pods because strict mode starts every pod denied, and CRDs come before the objects that use them. CloudNativePG and KEDA share a wave because neither needs the other.
December 2, 2026: `root` and `platform` are not the same thing. `root` is an Application that reads `bootstrap/` and makes the other apps. `platform` is the AppProject that says which repos and clusters they may use. `root` creates it at wave -1.
December 2, 2026: Merging the GitOps repo starts nothing and bills nothing. It only changes what Argo CD reads. Only `make aws-up` makes the cluster, so the GitOps PR has to merge first.
December 2, 2026: On the kind test, Traefik stayed Progressing because its Service was a LoadBalancer. Chart 42 ignores `service.type` without an error; the key is `service.spec.type`. `validate.sh` now fails if the EKS render has a LoadBalancer.
December 2, 2026: Also on kind: deleting CloudNativePG's API policy broke the operator only once its open connection dropped. Self-heal put the policy back within seconds.
December 3, 2026: Strict mode applies to every namespace. A new pod starts denied both ways until its policies apply, and a pod no policy selects stays denied. Pods on the node's own network (`aws-node`, `kube-proxy`, the Pod Identity agent) are not affected, and the kubelet's probes still get through (DECISIONS 74).
December 3, 2026: Default-deny still matters under strict mode. Once any policy selects a pod, normal Kubernetes rules apply, and a direction no policy isolates is open. It also keeps the same manifests closed on Docker Desktop and kind, which run in standard mode.
December 3, 2026: A pod I want to talk to needs an ingress rule, an egress rule for what it calls, and DNS if it looks up names. The pod on the other end needs its own matching rule too.
December 3, 2026: In `kube-system` only CoreDNS and now Karpenter are ordinary pods, so they are the ones that need policies. CoreDNS's comes with the cluster (TROUBLESHOOTING 24), Karpenter's from `platform/eks/karpenter.yaml`.
December 3, 2026: Different enforcers. On EKS it is the VPC CNI: a controller in the control plane turns policies into `PolicyEndpoint` objects, and the agent in `aws-node` enforces them with eBPF. Locally it is kindnet's `kube-network-policies`, with nftables, in what is in effect standard mode (DECISIONS 49, TROUBLESHOOTING 18). That is why the policies have to be proven again on EKS.
December 3, 2026: Karpenter comes in two halves. Terraform's `cluster/karpenter.tf` makes the AWS side: the controller's IAM role (Pod Identity), the node role `ticketdrop-karpenter-node` with its access entry, and the `ticketdrop-karpenter` interruption queue. Argo CD installs the Kubernetes side: the controller and the NodePool and EC2NodeClass, which name those AWS parts. Argo CD can't make IAM roles, so the names are fixed.
December 3, 2026: Merging the app repo doesn't need a cluster. `apply-foundation` applies only `foundation`, which stays up between sessions, so it makes the Spot role with nothing else running. CI never applies `cluster`; it only plans it on PRs. `make aws-up` applies it.
December 3, 2026: `foundation` does manage GitHub's OIDC provider (`github-oidc.tf`). Its first apply had to come from my machine, since CI can't assume a role that doesn't exist yet. Every apply since then is CI's.
December 3, 2026: GitHub holds no AWS key. With `id-token: write`, the job gets a token signed by GitHub, and `configure-aws-credentials` trades it with STS for `ticketdrop-ci-apply`. AWS checks the signature through the OIDC provider and the token's `sub` against the role's trust policy (only the `foundation-apply` environment on `main`). The credentials last about an hour and are never saved.
December 3, 2026: `AWS_ACCOUNT_ID` is a secret only to keep it out of the repo and the logs; knowing it lets nobody in. `BUDGET_EMAIL` is the other secret, the budget alert address.
December 3, 2026: A NodeClaim is Karpenter's record of one node it launched: first the request, then the EC2 instance. The two managed nodes come from the EKS node group, so they never have one.
December 3, 2026: Karpenter only acts on a Pending pod that fits nowhere. With `inflate` at 2 replicas of 1 CPU, each pod found room on a managed node, so `get nodeclaims` said "No resources found", which was right. A t4g.medium has 2 vCPUs, less what the system pods use, so only about one fits per node. At 5 replicas three stay Pending, and Karpenter launches a node for them.
December 3, 2026: There are two ClusterIssuers, `letsencrypt-staging` and `letsencrypt`, but a ClusterIssuer is only settings: which Let's Encrypt server to ask and how to pass the DNS check. Nothing is issued until something names it. The Gateway's annotation names staging, so the production one sits idle and uses none of the 5 certificates a week. Switching to a trusted certificate is a one-line change to that annotation.
December 3, 2026: The front door's controllers never call each other. Each one watches Kubernetes objects and writes its result into an object the next one watches, and the Gateway API objects are where they meet.
December 3, 2026: The chain: the load balancer controller makes the NLB from Traefik's Service and writes its name into the Service's status. Traefik copies that name into the Gateway's status. cert-manager reads the Gateway's annotation, hostname and Secret name, proves the domain with a TXT record, and writes the certificate into that Secret for Traefik to use. external-dns follows each HTTPRoute to its Gateway and points the route's hostname at the Gateway's address, the NLB (DECISIONS 82).
December 3, 2026: Coming up, order doesn't matter: each controller retries until what it needs exists. Going down, it does. The NLB and the records exist only in AWS, and only a running controller deletes them, so `aws-down` deletes the route, then the Service, while the controllers are still up.
December 3, 2026: Traefik is the Gateway API implementation (GatewayClass `traefik`). It runs inside the cluster, reads the Gateway and the HTTPRoutes, ends TLS, and sends each request to the right Service. The load balancer controller does no routing. It only builds the NLB in front of Traefik, which passes TCP on 80 and 443 to the Traefik pod and never looks at a route or a hostname.
December 3, 2026: That's why they are separate Applications. Traefik runs everywhere (Docker Desktop, kind, EKS); the controller exists only on EKS, where something has to make the AWS load balancer. The controller is in wave 2 so it is already running when Traefik's Service arrives in wave 3 and asks for an NLB.
December 3, 2026: A request to `https://smoke.kahmedt.com`: Route 53 answers with the NLB's address, the NLB passes 443 to Traefik's `websecure` entrypoint on 8443, Traefik ends TLS and matches the HTTPRoute on the host, and sends plain HTTP to the whoami pod's IP on 8080. `http://` goes in on 80 to Traefik's `web` entrypoint on 8000, which answers with a 308 to `https://`.
December 3, 2026: `tls.mode: Terminate` on the Gateway's listener means TLS ends at Traefik. It decrypts so it can read the host and pick a route; the backend gets plain HTTP. `Passthrough` would send the encrypted bytes on, and the pod would need the certificate itself.
December 3, 2026: The redirect isn't in the Gateway or in AWS. It's in `platform/traefik/values-eks.yaml` (`ports.web.http.redirections.entryPoint`), and happens before any route, so the Gateway needs only an HTTPS listener. The NLB couldn't do it anyway: it works on TCP, never decrypts and never sees a URL. Only an ALB does HTTP redirects. Nothing is set in the console; all of it comes from Git.
December 3, 2026: An NLB, not an ALB, because Traefik already does what an ALB would: it ends TLS, routes on host and path, and redirects. An ALB would do it all twice, with a certificate from ACM and rules in AWS settings, so routing would live in two places and only half of it would work locally. The NLB only passes TCP, so Traefik stays the one place routing happens, and only `values-eks.yaml` is AWS-specific. I give up the ALB's own features (WAF, auth, console rules), which I don't use. The price is about the same.
December 3, 2026: From v3, the load balancer controller can be a Gateway API implementation itself: `ALBGatewayAPI` builds ALBs from Gateways and HTTPRoutes, `NLBGatewayAPI` builds NLBs from TCP and UDP routes. Both default to on. Traefik is the implementation here, so both are off, and the controller only turns Traefik's Service into an NLB. It would ignore my Gateway anyway, since it only takes Gateways whose GatewayClass names it, but off means it doesn't watch Gateway API objects at all.
December 3, 2026: Traefik has two entrypoints, and each has a port inside the pod (`port`) and a port outside (`exposedPort`, the NLB's listener). `web` is 8000 inside, 80 outside: plain HTTP, answered with a 308. `websecure` is 8443 inside, 443 outside: HTTPS, where TLS ends and routes match. `values-eks.yaml` only changes web's outside port from Docker Desktop's 8088 to 80; the 8000 and 8443 come from `values.yaml`.
December 3, 2026: The Gateway's `port: 8443` is the inside port. Traefik matches a listener to the entrypoint with that port, so 8443 means `websecure`. Nothing conflicts: the NLB sends 80 to 8000 and 443 to 8443, and a redirected browser comes back in through 443.
December 4, 2026: The 308 comes from the redirect in `values-eks.yaml`, not from having no listener on 8000. Without the redirect, `http://` would still reach Traefik's `web` entrypoint, find no route there and get a 404. With it, Traefik answers every request on 8000 with a 308 before looking for a route, which is also why the Gateway needs no listener on 8000.
December 4, 2026: Traefik doesn't move the request to `websecure` itself. The 308 goes back to the browser, which makes a new request to `https://`: through the NLB's 443 to Traefik's 8443, where TLS ends, the HTTPRoute matches, and it goes on to whoami.
December 4, 2026: There are two kinds of listener. The Gateway's listener is Traefik's: what it serves on an entrypoint, set in `gateway.yaml`, on the pod's port 8443. The NLB's listeners are AWS's: ports open on the NLB (443 and 80), set by Traefik's Service.
December 4, 2026: The NLB's listeners come from the `exposedPort` values. The chart turns each into a port on Traefik's Service (443 to 8443, 80 to 8000), and the load balancer controller makes one NLB listener per Service port. It never reads the Gateway.
December 4, 2026: The Gateway's listener says 8443, not 443, because Traefik matches it to the entrypoint it listens on inside the pod. 443 exists only on the Service and the NLB; Traefik never sees it, so a listener on 443 would match nothing.
December 4, 2026: The load balancer controller is now in wave 3, not 2. On the first run it never made the NLB: its chart makes its webhook's certificate when it renders, with a new CA each time, and Argo CD applied the Secret from one render and the webhooks from another, so the API server refused the webhook (TROUBLESHOOTING 28). Now cert-manager issues the certificate and writes the matching CA, so the controller has to come after cert-manager. Traefik's Service is in the same wave and just waits for it.
December 4, 2026: Self-heal only puts back what's in Git and what Argo CD compares. My hand fixes stayed: the `caBundle` patch is in `ignoreDifferences`, and pods aren't in Git (the Deployment is; its ReplicaSet made the new pod). A change to something Git defines, like Traefik's Service ports or a NetworkPolicy, is put back within seconds.
December 4, 2026: The browser says not secure because the Gateway names `letsencrypt-staging`, whose certificates are signed by a fake root no browser trusts. `http://` warns too, since the 308 sends it to `https://` and the same certificate. Changing the annotation to `letsencrypt` in Git gets a trusted one in a minute or two, and uses one of the week's 5.
December 4, 2026: The NLB's name is a public DNS name under `elb.amazonaws.com`, and AWS's DNS answers it with the NLB's public IPs, one per zone. `smoke.kahmedt.com` is an alias A record, so Route 53 answers with the same IPs directly, not a CNAME.
December 4, 2026: The `X-Forwarded-*` headers aren't from my request. Traefik adds them as it proxies, to tell whoami what it saw: `-Proto: https`, `-Port: 443`, `-Host`, `-Server` (the Traefik pod) and `-For` (the address that connected to Traefik). `User-Agent` and `Accept` are what my browser or curl sent.
December 4, 2026: whoami's `RemoteAddr: 10.40.95.254` is the Traefik pod's own IP, in the private subnet 10.40.64.0/19. Traefik opens its own connection to whoami for each request. The same IP is the NLB's target because of `ip` targets. My public IP appears nowhere: without client IP preservation, Traefik sees the NLB's private address in the public subnets (10.40.96-98.x), and that's what goes in `X-Forwarded-For`.
December 6, 2026: An Issuer is what signs certificates, and its spec says how (`selfSigned`, `ca` with a key from a Secret, or `acme` for Let's Encrypt). It works only in its own namespace; a ClusterIssuer works in all of them. A Certificate is a request: the names, the lifetime, the issuer to use and the Secret to write. cert-manager has the issuer sign it, stores the cert and key in that Secret, and renews it before it expires.

### 1. The problem
1. The cluster came up empty. Anything installed by hand would be gone at the next `aws-down`, and nothing would say what had been there.
2. There was no way in from the internet: no load balancer, no DNS record and no certificate.
3. Two managed nodes can't take a burst, and keeping bigger ones up costs money all session.

### 2. What I built
1. A Terraform layer, `gitops-bootstrap`, that installs Argo CD and one `root` app, and nothing else in the cluster (DECISIONS 79).
2. One Application per add-on in `bootstrap/`, ordered by sync wave, with each namespace's policies first, from `platform/eks/` (DECISIONS 80).
3. Karpenter on the managed nodes, launching Spot or on-demand up to 16 vCPUs (DECISIONS 81).
4. The front door: an NLB to Traefik, a wildcard certificate by DNS-01, and records from external-dns (DECISIONS 82).
5. `aws-down` removes the records, the NLB and Karpenter's nodes while their controllers still run, then the cluster.

### 3. Why this approach
1. Terraform stops at Argo CD, so everything inside the cluster comes from Git and is put back if it drifts (DECISIONS 79).
2. Waves give a fixed order: policies before pods, CRDs before what uses them (DECISIONS 80).
3. Karpenter adds a node only when a pod can't fit, and the cap keeps the bill bounded (DECISIONS 81).
4. An NLB, not an ALB, so Traefik stays the one place routing happens and only `values-eks.yaml` is AWS-specific (DECISIONS 82).
5. The staging issuer by default, so a new cluster each session doesn't use up production's 5 certificates a week.

### 4. What broke
1. An apply stopped on a security group rule it had just created itself (TROUBLESHOOTING 25).
2. `aws-down` sometimes didn't drop CoreDNS's policy from state before the destroy (TROUBLESHOOTING 26).
3. Run as the IAM user, the apply built the cluster but its API answered Unauthorized (TROUBLESHOOTING 27).
4. The NLB was never made: the load balancer controller's webhook and its CA came from two renders (TROUBLESHOOTING 28).
5. On kind, Traefik stayed Progressing: chart 42 ignores `service.type` without an error.

### 5. What I changed
1. cert-manager issues the load balancer controller's webhook certificate, so the controller moved to wave 3.
2. `aws-up` and `aws-down` default to the SSO profile, not the IAM user.
3. `aws-down` reads the whole state before dropping CoreDNS's policy, and stops if it can't.
4. `validate.sh` checks that Traefik's EKS render has exactly one LoadBalancer, with the NLB class.
5. Still open after the exit run: `aws-down`'s wait for a running Karpenter node had not run.

### 6. At a different scale

### Evidence
1. The exit check: [05-all-synced.txt](evidence/phase-5/05-all-synced.txt), [05-browser-valid-cert.jpg](evidence/phase-5/05-browser-valid-cert.jpg), [05-karpenter-up-and-down.txt](evidence/phase-5/05-karpenter-up-and-down.txt), [05-down.txt](evidence/phase-5/05-down.txt) and [05-down-orphan-check-empty.txt](evidence/phase-5/05-down-orphan-check-empty.txt).
2. Argo CD and the root app in [01-argocd-root-synced.txt](evidence/phase-5/01-argocd-root-synced.txt), and every app healthy in [02-all-apps-healthy.png](evidence/phase-5/02-all-apps-healthy.png).
3. Karpenter in [03-karpenter-node-up-and-down.txt](evidence/phase-5/03-karpenter-node-up-and-down.txt), and the front door in [04-front-door-ready.txt](evidence/phase-5/04-front-door-ready.txt) and [04-test-route-https.txt](evidence/phase-5/04-test-route-https.txt).
4. What failed: the four `fail-` files in [evidence/phase-5/](evidence/phase-5/).

## Phase 6: CD and going live

Dates: December 7 to December 19, 2026. Exit check: a one-line change reaches
EKS with nobody running `kubectl`, the shop is live over HTTPS on my domain,
and no static AWS keys exist in GitHub or the cluster. Passed on December 19.

Steps 1 and 3 were written for me, and so were step 2's job and values files.
I made the GitHub App and its secret. In step 4 I wrote the Terraform, the EKS
values, the AppProject and the ApplicationSet; my chart changes were fixed for
me, and KEDA's and Traefik's policies, the `validate.sh` check, web's route,
gateway's values and `aws-down`'s first step were written for me. The shop's
footer was too. I ran every apply, destroy and capture.

### Notes
December 9, 2026: The first release run built all nine images for amd64 and arm64, scanned them with Trivy, signed them with cosign and pushed them to ECR. `cosign verify` checked an image's signature against the release workflow on `main`.
December 10, 2026: The bump job couldn't open its PR at first: the GitHub App had no Pull requests permission. Once added, `app/gitops-release-app` opened a PR in the GitOps repo and merged it itself.
December 10, 2026: Postgres on EKS: the operator and the Cluster are separate apps. The passwords go one way, from Secrets Manager to the `pg-<svc>` Secrets in `data` (DECISIONS 83, 84).
December 11, 2026: The `psql` capture saved catalog's password in plain text, because "Copy + save" traces every variable. It was pushed before I noticed (TROUBLESHOOTING 30).
December 15, 2026: My chart changes for step 4 had six bugs, all found in review before anything ran: a variable used outside its loop, placeholder text, the env loop twice, a template inside a comment, `awsRegion` removed, and a folder Argo CD never read.
December 17, 2026: The managed nodes run out of pod slots before CPU: a t4g.medium takes 17 pods. When the services arrived only one gateway pod fitted, and Karpenter launched Spot nodes for the rest.
December 18, 2026: The first order on EKS looked stuck, but both checks were wrong: the page says "You're in", and KEDA had already removed the notifications pod (TROUBLESHOOTING 29).
December 18, 2026: Step 4's teardown worked, but I hadn't saved its output, and `inflate` had been removed before it, so the wait for a Karpenter node still wasn't seen.
December 19, 2026: Merge to live took 9 minutes 21 seconds, and nobody ran `kubectl`. PR #51, one footer line in web, merged at 09:56:14 UTC. Both new web pods were Ready at 10:05:35, and the line was on `https://shop.kahmedt.com` with a trusted certificate.
December 19, 2026: Where those minutes went:
1. The release run started 8 seconds after the merge, and `changes` picked only web.
2. web was built for amd64 and arm64, scanned, signed and pushed by 09:58:18, in under 2 minutes.
3. The GitHub App opened bump PR #19 at 09:58:32. It merged itself at 10:02:51, once the GitOps repo's CI passed. Its `kind` job took 4 minutes of that.
4. Argo CD started the sync at 10:05:28, about 2 and a half minutes after the bump merged. It checks Git about every 3 minutes, so this part depends on when the merge lands.
5. The new pods were Ready 2 to 5 seconds after they started.
December 19, 2026: So the slowest parts are the GitOps CI on the bump and Argo CD's wait for its next look at Git. The build itself is the quickest part.
December 19, 2026: The capture of this broke at the Argo CD step: my `alias k=kubectl` turned the block's `k()` helper into a `kubectl` function that called itself (TROUBLESHOOTING 31). The times after the bump were read back from the cluster afterwards: Argo CD keeps when its last sync ran, and each pod when it became Ready.
December 19, 2026: My first order in the exit run said "did not go through". It wasn't the cluster: payments declines 1 order in 10 on purpose, and inventory released the hold. The next one was ticketed.
December 19, 2026: The static-keys check flagged the EBS CSI driver's controller. Its chart always lists `AWS_ACCESS_KEY_ID` from an optional Secret that never exists, so the variable was empty. The check now looks at values, not names.
December 19, 2026: The exit run's teardown took 21m21s and left nothing billing, and the zone only NS and SOA. The services' Karpenter node was gone by the time it reached Karpenter's step, so the NodeClaim wait was skipped again.

### 1. The problem
1. Images were built only on my laptop, and nothing put a new version on the cluster without me running something.
2. The services had never run on EKS: no database there, no passwords, and no way for them to reach SNS and SQS without keys.
3. Nothing was public. The shop had to be live on my domain with a certificate browsers trust.

### 2. What I built
1. A release workflow: on a merge to `main` it builds only what changed, for amd64 and arm64, scans it, signs it keylessly and pushes it to ECR.
2. A bump job that opens a PR in the GitOps repo as a GitHub App and merges it once that repo's CI passes.
3. Postgres on EKS: the EBS CSI driver with gp3, External Secrets reading Secrets Manager, and the same CloudNativePG cluster as on Docker Desktop (DECISIONS 83, 84).
4. The services on EKS: a service account each with its own role, database URLs from External Secrets, KEDA reading SQS through Pod Identity, and an ApplicationSet that makes one Application per service.
5. The shop's route on `shop.kahmedt.com`, and `aws-down` deleting the services first, while KEDA and Postgres still run.

### 3. Why this approach
1. The cluster pulls; CI never touches it. A merge only changes Git, and Argo CD does the rest.
2. A GitHub App, not a personal token: it reaches only the GitOps repo, and its token lasts an hour.
3. External Secrets, not the CSI driver, because CloudNativePG needs a Kubernetes Secret (DECISIONS 83).
4. CloudNativePG on EBS, not RDS, so Postgres is the same on both clusters and goes away with the session (DECISIONS 84).
5. Pod Identity in the cluster and OIDC in CI, so no pod and no GitHub secret holds an AWS key.

### 4. What broke
1. The GitHub App was missing its Pull requests permission.
2. A capture saved a database password, and it was pushed (TROUBLESHOOTING 30).
3. A confirmed order looked stuck, and the notification log was gone (TROUBLESHOOTING 29).
4. My `alias k=kubectl` made the capture helper a `kubectl` that called itself, and the change capture stopped halfway (TROUBLESHOOTING 31).
5. The static-keys check flagged a variable with no value in it.
6. Step 4's teardown output was never saved, and the NodeClaim wait was skipped in both teardowns.

### 5. What I changed
1. The password goes into a file in memory, never a variable, in any block that gets saved.
2. The order check looks for the page's own words, and the log is read by label while the pod runs.
3. The capture helper is `kt`, which calls `command kubectl`.
4. The static-keys check flags only a variable with a value, or a Secret that exists.
5. `validate.sh` renders each service as the ApplicationSet does and fails on emulator keys or the KEDA key Secret.

### 6. At a different scale

### Evidence
1. The exit check: [05-aws-up.txt](evidence/phase-6/05-aws-up.txt), [05-all-synced.txt](evidence/phase-6/05-all-synced.txt), [05-shop-valid-cert.txt](evidence/phase-6/05-shop-valid-cert.txt), [05-change-to-pods.txt](evidence/phase-6/05-change-to-pods.txt), [05-browser-shop.jpg](evidence/phase-6/05-browser-shop.jpg), [05-no-static-keys.txt](evidence/phase-6/05-no-static-keys.txt) and [05-down.txt](evidence/phase-6/05-down.txt).
2. A declined order in [05-order-declined.png](evidence/phase-6/05-order-declined.png).
3. The release and its signature in [01-release-run.txt](evidence/phase-6/01-release-run.txt) and [01-cosign-verify.txt](evidence/phase-6/01-cosign-verify.txt), and the bump in [02-tag-bump-pr.txt](evidence/phase-6/02-tag-bump-pr.txt).
4. Postgres in [03-data-on-eks.txt](evidence/phase-6/03-data-on-eks.txt) and [03-psql-own-db.txt](evidence/phase-6/03-psql-own-db.txt).
5. The services and the first orders in [04-services-synced.txt](evidence/phase-6/04-services-synced.txt), [04-first-order.txt](evidence/phase-6/04-first-order.txt) and [04-order-outcome.txt](evidence/phase-6/04-order-outcome.txt).


## Phase 7: Observability

Dates: 20th December to 31st December. Exit check: each alert fired once on purpose and seen firing. Passed.

### Notes
- On 20th December: I chose to deploy the kube-prometheus stack in a monitoring namespace with 'privileged' pod security, which relaxes the pod security rules there, as the node-exporter uses the host's network and PID namespace (host-level access). It doesn't open any traffic: the NetworkPolicies still apply.
- On 20th December: The first `aws-up` with the stack timed out. node-exporter's third pod was Pending on a managed node that already had its 17 pods, and root never got past that wave (TROUBLESHOOTING 32). node-exporter now has the same priority as EKS's own DaemonSets.
- On 22nd December: Step 1 passed: every service's target was up in Prometheus. Two orders had to wake payments, fulfillment and notifications first, because KEDA keeps them at 0 pods.
- On 22nd December: The first `aws-down` with the stack left the `argocd` namespace stuck. Prometheus and Alertmanager carry a finalizer only their operator removes, and the operator was deleted at the same time (TROUBLESHOOTING 33). `aws-down` now deletes them first, while the operator still runs.
- On 24th December: Step 2's dashboards are four JSON files in the GitOps repo, one ConfigMap each, so a rebuild keeps them. The queue panels come from CloudWatch through YACE, asked once a minute, about 2.4 cents an hour (DECISIONS 85).
- On 24th December: `aws-up` timed out again. The stack was in wave 2, waiting for a node, and the NodePool that makes Karpenter's nodes is in wave 3 (TROUBLESHOOTING 34). The stack moved to wave 3, and `aws-down` deletes Prometheus before Karpenter's nodes.
- On 24th December: Grafana had no requests, so Karpenter put it on a 1 GiB Spot node, and the kubelet evicted it there again and again. Postgres's first pod was Pending on the full managed nodes (TROUBLESHOOTING 35). Every pod in the stack got requests and limits, and Postgres its own priority.
- On 24th December: The 17-pod limit was behind 32, 34 and half of 35, so I turned on prefix delegation instead of moving to t4g.large, which would have doubled the managed nodes' price (DECISIONS 86).
- On 24th December: The teardown with Karpenter's nodes still running finally captured the NodeClaim wait. It took 19m59s and left nothing billable.
- On 25th December: After the change both managed nodes allowed 110 pods instead of 17 and ran 26 and 27. But the memory kept for the kubelet stayed at the 17-pod value, 442Mi, so allocatable didn't change. A second build the same day showed the same.
- On 25th December: With the reserve not growing, the pods' memory requests are the only cap. Four pods had none (External Secrets' three and Argo CD's ApplicationSet controller), and the EKS add-ons requested CPU only. Each got a memory request from the most it used over six hours.
- On 26th December: `aws-down` failed at Terraform's backend with `InvalidGrantException`: my SSO refresh token had expired, though `aws sts get-caller-identity` still worked. `aws sso login --profile ticketdrop` fixed it.
- On 26th December: On the next build every running container had a memory request, and the managed nodes were 97% and 99% full by requests. Nothing was Pending, so Karpenter still hasn't added a node. That should come with step 2's orders.
- On 26th December: Under about 7 requests a second the dashboards showed 0% 5xx, and p50 7.4 ms, p95 22 ms and p99 25 ms. Latency follows the call chain: catalog is fastest and web slowest, as each service's time includes what it waits on.
- On 26th December: The managed nodes used about 50–60% of their memory while their requests were at 97–99%. That gap is the margin the requests keep. KEDA's pods were Pending for about a minute, up to 5 at once, and Karpenter added a c6g.medium Spot node for them. It removed the node when the first drop sold out and the services went back to zero.
- On 26th December: The queues sat mostly at 0. Their oldest message was at most about 30 s old, while KEDA started a pod from zero, and the dead-letter queues stayed empty. The 5xx share showed "No data" when there were no errors, so I made it show 0.
- On 27th December: Step 3's alerts watch the queues. One fires on the first message in any dead-letter queue, one when a queue's oldest message is over 2 minutes old for 2 minutes, and one when the queue metrics stop coming (DECISIONS 87). I turned off the chart's two Overcommit alerts, as they fire on nodes I keep full on purpose.
- On 28th December: I fired both queue alerts on purpose. A message that isn't an event, sent to payments' queue, fired the dead-letter alert about 4 minutes later. Ten orders with fulfillment held at 0 pods fired the queue-age alert about 6 minutes after the last one. Both cleared once I removed the cause. They reach Alertmanager's page only: nothing is sent to me yet.
- On 28th December: `aws-down` failed uninstalling `argocd-apps`. Helm gave up after 10 minutes, while one cert-manager Deployment took about that long to go. Nothing was stuck, and running `aws-down` again finished it (TROUBLESHOOTING 37).
- On 28th December: For the optional step 4, an order can be followed as one trace. The services send their spans to an OpenTelemetry Collector, the collector passes them to Tempo, and Grafana reads them from there. The trace is carried inside the event, because the relay publishes the event after the request that wrote it has ended (DECISIONS 88).
- On 30th December: All nine services were pointed at the collector, with one setting and one network policy peer in their EKS values. Compose and Docker Desktop don't have the setting, so tracing stays off there.
- On 31st December: The first order's trace had 17 spans across 7 services and took 58.87 s. The shopfront had answered the customer in 31 ms. Almost all the rest, 57.4 s, was waiting for payments, fulfillment and notifications to start from zero, 18 to 21 s each.
- On 31st December: With those three already running, the same path took 1.35 s, and the waits before them were 49 to 84 ms. The dashboards showed that the queues waited; the trace showed where one order spent its time.
- On 31st December: A declined order's trace had 14 spans and no fulfillment, as there was no ticket to issue. After `payment.failed` it splits in two: inventory puts the ticket back, and orders marks the order failed and tells notifications.
- On 31st December: I fired the third alert, the one for missing queue metrics, by stopping YACE. I had to tell Argo CD to skip the `yace` app first, or it would have started it again. The alert fired about 12 minutes after YACE stopped, 10 of them the rule's own wait, and cleared within a minute of starting it again. All three alerts have now been seen firing.

### 1. The problem
- My services could look fine from outside while something was wrong inside, and I had no way to see it. I needed metrics to watch them and fix problems as they came up, which is what the kube-prometheus stack is for.
- Prometheus, Grafana and YACE need to reach things outside their own namespace, and the network policies block that by default. Each path to and from `monitoring` had to be allowed.
- I needed to follow one request through all the services, to see which part was slowest and where it went wrong.
- The queues are on AWS, outside the cluster, so Prometheus can't scrape them. How long a message has been waiting is only in CloudWatch.
- Nobody would tell me when something went wrong. An order in a dead-letter queue would sit there until I happened to look.
- The cluster goes away after every session, so a dashboard or an alert made by hand would go with it.
- The managed nodes only take 17 pods each, and one was already full, so there wasn't room for all of the monitoring.

### 2. What I built
- Built a kube-prometheus stack via Argocd manifests to scrape metrics of the services in the ticketdrop namespace
- Four Grafana dashboards as code (overview, services, queues, scaling), and YACE for the SQS queues' metrics.
- Prefix delegation in the VPC CNI, so a node's pods are limited by its memory, not its addresses.
- A memory request on every pod, so the scheduler and Karpenter count them all.
- Three alerts on the queues, as code in the GitOps repo, and an Alertmanager route for them.
- An OpenTelemetry Collector and Tempo in the monitoring namespace, and tracing in the shared platform library, so one order is one trace from web to notifications.

### 3. Why this approach
- I don't need to persist any data from the monitoring, so, maybe just the short term retention(emptyDir) is enough. A dedicated Prometheus volume would be one more EBS disk for aws-down to wait on, and since this is just short term observability, I don't need it for this case.
- Queue metrics from CloudWatch through YACE, once a minute, not every 30 seconds: half the cost, and a minute is fine for a dashboard (DECISIONS 85).
- Prefix delegation, not bigger managed nodes: it costs nothing, where t4g.large doubles the price. The cost is that memory is now the limit, and the reserve didn't grow with it (DECISIONS 86).
- My own alerts are on the queues: a dead letter is an order a person has to deal with, and an old message is a customer waiting (DECISIONS 87).
- A collector between the services and Tempo, so the services know one address, and where the traces go can change without touching them.
- Tempo keeps traces for an hour on an emptyDir, for the same reason as the metrics: I only need them in the session I'm working in.

### 4. What broke
1. node-exporter had no pod slot on a full managed node, and `aws-up` timed out (TROUBLESHOOTING 32).
2. `aws-down` left the `argocd` namespace stuck on Prometheus's finalizer (TROUBLESHOOTING 33).
3. `aws-up` timed out with the stack waiting for a node from a later wave (TROUBLESHOOTING 34).
4. Grafana was evicted from a small Spot node, and Postgres waited on the full managed nodes (TROUBLESHOOTING 35).
5. After prefix delegation the kubelet's memory reserve stayed at its 17-pod value (DECISIONS 86).
6. My SSO refresh token expired, and `aws-down` couldn't reach Terraform's state.
7. `aws-down` ran out of time uninstalling `argocd-apps` (TROUBLESHOOTING 37). Why that Deployment took ten minutes I don't know.
8. The dashboards capture finished but my terminal never came back, because `kill` didn't stop the port-forwards (TROUBLESHOOTING 36).

### 5. What I changed
1. node-exporter runs at `system-node-critical`, and Postgres at its own `ticketdrop-data` priority.
2. `aws-down` deletes Prometheus and Alertmanager while the operator runs, and before Karpenter's nodes.
3. The stack is in wave 3, with the NodePool, and YACE and the dashboards in wave 4.
4. Prefix delegation, so pod slots stopped being the limit.
5. Every pod has a memory request, sized from what it used, because requests are what the scheduler and Karpenter go by.
6. Helm waits 20 minutes for `argocd-apps` to uninstall, not 10. That allows for a slow delete, it does not cure one.

### 6. At a different scale
What I would do for a tenth of the load, and for a hundred times it, and what
signal would tell me it was time to change.

### Evidence
1. The three alerts firing: [03-dlq-alert-firing.txt](evidence/phase-7/03-dlq-alert-firing.txt), [03-queue-age-alert-firing.txt](evidence/phase-7/03-queue-age-alert-firing.txt), [03-metric-missing-alert-firing.txt](evidence/phase-7/03-metric-missing-alert-firing.txt), [03-fired-alerts.png](evidence/phase-7/03-fired-alerts.png) and [03-metric-missing-alert.png](evidence/phase-7/03-metric-missing-alert.png). Their rules are in [03-alert-rules.txt](evidence/phase-7/03-alert-rules.txt) and the alerts clearing in [03-alerts-resolved.txt](evidence/phase-7/03-alerts-resolved.txt) and [03-metric-missing-alert-resolved.txt](evidence/phase-7/03-metric-missing-alert-resolved.txt).
2. Every service's target up in [01-targets-up.txt](evidence/phase-7/01-targets-up.txt) and [01-targets-up.png](evidence/phase-7/01-targets-up.png).
3. The dashboards: [02-dashboard-overview.jpg](evidence/phase-7/02-dashboard-overview.jpg), [02-dashboard-services.jpg](evidence/phase-7/02-dashboard-services.jpg), [02-dashboard-queues.png](evidence/phase-7/02-dashboard-queues.png) and [02-dashboard-scaling.jpg](evidence/phase-7/02-dashboard-scaling.jpg), with their numbers in [02-dashboards.txt](evidence/phase-7/02-dashboards.txt).
4. Tracing: Tempo and the collector up in [04-tracing-up.txt](evidence/phase-7/04-tracing-up.txt), the first order in [04-one-order-trace.txt](evidence/phase-7/04-one-order-trace.txt) and [04-one-order-trace.png](evidence/phase-7/04-one-order-trace.png), the same path with everything running in [04-warm-order-trace.txt](evidence/phase-7/04-warm-order-trace.txt) and [04-warm-order-trace.png](evidence/phase-7/04-warm-order-trace.png), a declined order in [04-declined-order-trace.png](evidence/phase-7/04-declined-order-trace.png), and a search for payments' spans in [04-traceql-payments.png](evidence/phase-7/04-traceql-payments.png).
5. Prefix delegation in [prefix-delegation-nodes-before.txt](evidence/phase-7/prefix-delegation-nodes-before.txt), [prefix-delegation-nodes-after.txt](evidence/phase-7/prefix-delegation-nodes-after.txt) and [prefix-delegation-kubelet-reserve.txt](evidence/phase-7/prefix-delegation-kubelet-reserve.txt), and the memory requests in [memory-requests-after.txt](evidence/phase-7/memory-requests-after.txt).
6. The teardown with Karpenter's nodes still running in [02-down-with-karpenter-nodes.txt](evidence/phase-7/02-down-with-karpenter-nodes.txt).
7. What failed: [01-node-exporter-pending.txt](evidence/phase-7/01-node-exporter-pending.txt) and the four `fail-` files in [evidence/phase-7/](evidence/phase-7/).

## Phase 8: Drills

Dates: January 1 to January 2, 2027. All three steps are done.

I wrote the FIS experiment and the network policy between the Postgres pods.
The scripts' EKS target, the second Postgres instance's settings and the fix
for its dead connections were written for me. I ran every drop and drill, and
took the captures.

### Notes
- On 1st January: Everything in this phase runs on EKS, in one session. `make demo-drop` and `make drop-check` got `TARGET=eks`, so the same checks run against the public shop and the real SNS and SQS (DECISIONS 89).
- On 1st January: Postgres on EKS got a second instance, because with one there is nothing to fail over to. I first made it a second `Cluster`, which would have been a separate, empty database. It is one `Cluster` with two instances, and a commit waits for the replica (DECISIONS 90).
- On 1st January: The first drop of 50 said FAILED, but every order had settled. My laptop's connection to the cluster was reset during one query, and the script read the empty answer as a wrong number (TROUBLESHOOTING 38). Queries now retry.
- On 1st January: 1,000 customers for 1,000 tickets: all 1,000 sold, nothing oversold, and it drained in 60 s. Karpenter added no node, as the pods fitted on the two Spot nodes already there. p95 was 18 to 45 ms inside the cluster, and 356 ms to buy from my laptop.
- On 1st January: That was my second try. My SSO token expired during the first one.
- On 1st January: The script said 0.00% of requests failed, but k6's own log said 1.19%. It was reading the number under the wrong name, so it always printed 0. They were all customers loading the drop's page, and no buy failed. I don't know why they timed out.
- On 1st January: The queue-age alert didn't fire. The oldest message waited 24 s, so 120 s is a fair limit for a real drop, which DECISIONS 87 had left open.
- On 1st January: I killed the Spot node that ran both orders pods in the middle of a drop, with no warning. No accepted order was lost and nothing was oversold, but 24 customers got an error or no answer. orders and inventory were whole again in 47 s, and the new node took 39 s.
- On 1st January: Then the next drop wouldn't start, because no scheduler was leading. The dead node never closed its connections, so Postgres still held the old leader's lock, and 41 of its 79 connections belonged to dead pods. Kubernetes showed everything Ready. It lasted 19 minutes, until I closed them by hand (TROUBLESHOOTING 39).
- On 1st January: The Spot interruption gave two minutes' notice and passed every check. Karpenter asked for a new node 2 s after the notice and moved the pods first. orders and inventory never went below 1 Ready pod, and no buy was refused.
- On 2nd January: I did the node kill again with the fix in place. Another scheduler led after 66 s, by itself, and Postgres refused no connections. Four customers were refused a buy while the node died.
- On 2nd January: I brought the cluster up again for step 3, which is three smaller drills.
- On 2nd January: I put a message nobody can read into payments' queue during a drop of 200. All the orders still finished. The message went to the dead-letter queue in under 3 minutes, the alert fired a minute later, and it cleared 2 minutes after I purged the queue.
- On 2nd January: I shipped a release of web that can't start, through a normal PR. CI let it through, because it only checks that the setting is there. The new pod kept crashing, but Kubernetes kept the two old ones, so the shop answered every check.
- On 2nd January: I took it back with `git revert` and another PR. It took 4 min 8 s, and 4 minutes of that was the PR and its CI.
- On 2nd January: I deleted the Postgres primary just after a drop opened. The replica was answering as the new primary 31 s later, and the old one came back as the replica. No accepted order was lost. No buy was refused either, so the buys were probably already done, and I still don't know what a customer buying in those 31 s would see.
- On 2nd January: I took the cluster down before taking the Argo CD screenshot of the bad release. The same thing is there as text. I took the picture that evening, in Phase 9, by shipping the bad release again and reverting it.

### 1. The problem
1. I had only killed services on my laptop. I didn't know if losing a real node, a Spot node or the database on EKS would lose an order.
2. Everything in Phases 5 to 7 was checked with small loads. A full drop had never gone through the public shop on EKS.
3. There was only one Postgres on EKS, so losing it would stop every service that has a database.
4. I had no recorded time for a rollback through Git, or for the dead-letter alert during a drop.

### 2. What I built
1. An AWS FIS experiment that interrupts one of Karpenter's Spot nodes.
2. Scripts that run the same drop and the same checks against EKS.
3. A second Postgres instance on EKS, with synchronous replication.

### 4. What broke
1. One reset connection failed a drop that was fine (TROUBLESHOOTING 38).
2. The script always printed 0.00% failed requests.
3. After a node died, no scheduler led for 19 minutes (TROUBLESHOOTING 39). The check on my laptop never showed this: it kills a container, and then the kernel closes the connections.
4. In the first node kill both orders pods were on the node that died, so 21 buys were refused and 3 got no answer. The second kill refused 4.
5. My SSO token expired during the first 1,000-customer drop, so I ran it again.
6. Some customers' page loads timed out during the big drops. No cause found, and it may be my laptop's connection.

### 5. What I changed
1. On EKS, the scripts try a query up to three times.
2. The failed requests are read from the right field.
3. Postgres on EKS drops a silent connection after about a minute.

### Evidence
1. The two node kills, before and after the fix, the Spot interruption, the poison message, the bad release and the Postgres failover are in [PROOF.md](PROOF.md#results). Argo CD during the bad release is in [03-bad-release-argocd.png](evidence/phase-8/03-bad-release-argocd.png).
2. The full drop in [01-drop-numbers.txt](evidence/phase-8/01-drop-numbers.txt), and the dashboards in [01-dashboard-scaling.png](evidence/phase-8/01-dashboard-scaling.png), [01-dashboard-queues.png](evidence/phase-8/01-dashboard-queues.png) and [01-dashboard-services.png](evidence/phase-8/01-dashboard-services.png).
3. The nodes in the first kill and the interruption in [02-dashboard-scaling.png](evidence/phase-8/02-dashboard-scaling.png).
4. What failed: the two `fail-` files in [evidence/phase-8/](evidence/phase-8/).

## Phase 9: Rebuild proof and write-up

Dates: January 2, 2027 to January 2, 2027. Step 1 (the timed rebuild) is done. Step 2 (the
write-up) is still to do.

I ran the rebuild, the drop checks and the teardown, and took the captures. The
fix to the check scripts was written for me.

### Notes
- On 2nd January: I rebuilt everything from Git, starting from nothing. `aws-up` took 31 min 10 s and every app came up Healthy. I fixed nothing by hand.
- On 2nd January: The drop check failed after the rebuild, although every order had ended and nothing was oversold. It killed payments after payments had already finished, so the kill proved nothing.
- On 2nd January: I ran it again and killed fulfillment instead. That failed too: fulfillment had no pod yet, and the script said only 233 of 401 customers were told. SQS showed all 401 messages had been handled. One notifications pod was removed 29 s after it started, before Prometheus read its last numbers (TROUBLESHOOTING 40).
- On 2nd January: The script was fixed, and the third run passed: 1,123 orders, 2,500 of 2,500 tickets, and every customer told once, with payments killed part-way through.
- On 2nd January: Building all nine images at once used up my laptop's memory, and Docker Desktop was killed. The fixed script was tested on the other Docker engine, with images I already had.
- On 2nd January: My IP address was in the capture twice, because `MY_IP` wasn't set in that terminal. It was masked before anything was committed.
- On 2nd January: The teardown took 20 min 51 s and left nothing billable.

### 1. The problem
1. I had brought the cluster up many times, but never timed one run from nothing to a shop that passes the drop check.

### 4. What broke
1. The drop check failed twice with nothing wrong (TROUBLESHOOTING 40). It was written for services that are already running, and on EKS three of them start from zero.

### 5. What I changed
1. The drop check kills payments or fulfillment while orders are still coming in, and fails if nothing was killed.
2. On EKS it counts the customers told from SQS, not from Prometheus.

### Evidence
1. The rebuild and the teardown are in [PROOF.md](PROOF.md#results) and [01-rebuild-timed.txt](evidence/phase-9/01-rebuild-timed.txt).
2. All 31 apps Synced and Healthy in [01-argocd-apps-page-1.png](evidence/phase-9/01-argocd-apps-page-1.png). The other three pages are in [evidence/phase-9/](evidence/phase-9/).
```
