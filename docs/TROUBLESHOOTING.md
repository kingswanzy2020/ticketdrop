# Troubleshooting

Failures that actually happened while building this project: what was seen,
what caused it, and what fixed it. Oldest first.

## 1. Docker Desktop refuses a bind mount from `/tmp`

**Seen.** Starting a container with a config file mounted from `/tmp` failed:

```
The path /tmp/.../goaws.yaml is not shared from the host and is not known to Docker.
```

**Cause.** Docker Desktop runs containers inside a virtual machine and shares
only some host directories with it. The home directory is shared by default;
`/tmp` is not.

**Fix.** Files that are mounted into containers live inside the repository,
which is under the home directory (`deploy/local/`). The alternative is to add
the path under Settings → Resources → File Sharing.

It happened again in Phase 3, mounting the local Trivy scan's folder from
`/tmp`. That scan now uses `~/.cache/td-scan` and deletes it afterwards.

## 2. goaws ignores its configuration file

**Seen.** The emulator started with none of the configured queues or topics.
Copying the file to `/conf/goaws.yaml`, the path used in older examples, failed
with `Could not find the file /conf in container`.

**Cause.** The `admiralpiett/goaws:v0.5.4` image reads
`/app/conf/goaws.yaml`. Listing the image's filesystem with
`docker export <container> | tar -t` showed the real path.

**Fix.** Mount the file at `/app/conf/goaws.yaml`. The startup log confirms it:
`Loading config file: /app/conf/goaws.yaml`.

## 3. After a graceful stop, some orders stayed `pending` although their tickets existed

**Seen.** `fulfillment` was stopped with SIGTERM while it was working through
60 orders. It exited cleanly with code 0. Afterwards 20 orders had tickets, but
only 12 were marked `ticketed`, and 8 `ticket.issued` events sat unpublished in
its outbox. They were published when the service next started.

**Cause.** Every background worker was stopped at the same moment. The consumer
then let its running handlers finish, and those handlers wrote events to the
outbox after the relay had already stopped.

**Fix.** Workers now stop one at a time, last registered first, and the relay
makes a final pass before it returns (`pkg/platform/service`,
`pkg/platform/events`). A service registers its relay first so that it stops
last. The same test now leaves the outbox empty, with every order that has
tickets marked `ticketed`.

**Note.** Nothing was lost before the fix either: the outbox kept the events.
They were late, and with a single replica they were late until the next start.

## 4. `helm lint` cannot load the service chart's `values.yaml`

**Seen.** The first lint of `charts/service` (in `ticketdrop-gitops`) failed
before checking any template
([`evidence/phase-2/fail-6-values-yaml.txt`](evidence/phase-2/fail-6-values-yaml.txt)):

```
[ERROR] values.yaml: unable to parse YAML: error converting YAML to JSON: yaml: line 24: could not find expected ':'
Error: 1 chart(s) linted, 1 chart(s) failed
```

**Cause.** Line 24 was a note written as plain text under a service
(`resources.requests, and limits if you want them`). YAML read it as a key
with no `:` after it. The same kind of line appeared under every service.

**Fix.** `values.yaml` now holds only `key: value` pairs, with notes in `#`
comments. The chart was also changed to one release per service, with shared
defaults in `values.yaml`. `helm lint` passes, leaving only the
`icon is recommended` INFO line.

## 5. The Traefik chart rejects `platform/traefik/values.yaml`

**Seen.** Rendering chart 42.1.3 stopped before producing anything
([`evidence/phase-2/fail-8-traefik-values-schema.txt`](evidence/phase-2/fail-8-traefik-values-schema.txt),
a re-run on a copy with the two original lines restored):

```
Error: values don't meet the specifications of the schema(s) in the following chart(s):
traefik:
- at '/ports/web': additional properties 'redirectTo' not allowed
- at '/ports/websecure/expose/default': got string, want boolean
```

**Cause.** The chart ships a JSON schema that refuses unknown keys and wrong
types. `ports.web.redirectTo` does not exist in this chart version, and
`expose.default` under `websecure` was misspelled as `fault`, which YAML reads
as a string.

**Fix.** Removed `redirectTo`, which would also have sent traffic to HTTPS with
no TLS locally, and set `default: false`. The chart renders and a server-side
dry run passes.

**Note.** The check happens before anything reaches the cluster, so a misspelled
key here costs a re-run and leaves nothing half installed.

## 6. The rebuild left `ticketdrop` stuck in `Terminating`, and every install into it failed

**Seen.** In the Phase 2 exit rebuild (17 November 2026),
`kubectl delete ns ticketdrop --timeout=180s` timed out. The teardown carried
on, and every later object meant for `ticketdrop` was refused
([`evidence/phase-2/fail-exit-rebuild-namespace-stuck.txt`](evidence/phase-2/fail-exit-rebuild-namespace-stuck.txt)):

```
error: timed out waiting for the condition on namespaces/ticketdrop
...
NamespaceFinalizersRemaining: Some content in the namespace has finalizers remaining: finalizer.keda.sh in 2 resource instances
...
Error: INSTALLATION FAILED: failed to create resource: rolebindings.rbac.authorization.k8s.io "keda-operator" is forbidden: unable to create new content in namespace ticketdrop because it is being terminated
```

The ScaledObject and TriggerAuthentication `fulfillment` kept
`finalizer.keda.sh`, although the KEDA operator ran for over three minutes after
the delete started. Later, `helm uninstall keda --wait` ended with
`context deadline exceeded`. The reinstall of KEDA failed with no pods left, as
did all nine service installs and the `ticketdrop` HTTPRoute and NetworkPolicies.

**Cause.** With `watchNamespace: ticketdrop` (entry 52), the KEDA chart gives
the operator its rights over ScaledObjects through a RoleBinding `keda-operator`
in `ticketdrop` itself. Its only ClusterRoleBinding covers cluster-scoped kinds.
Deleting the namespace deletes that RoleBinding along with the rest, so the
operator could no longer update the two objects to drop its finalizer. That the
RoleBinding lives in `ticketdrop` is verified from `helm template`. That it went
before the ScaledObject was finalised is inferred: the operator's logs went with
the `keda` namespace and the 403s were not captured. The `helm uninstall keda`
timeout was not diagnosed.

**Fix.** Remove what KEDA owns while its rights still exist: `helm uninstall`
the nine releases first, wait until no ScaledObject is left, and only then
delete the namespace. The stuck run was recovered by removing the two
finalizers by hand. That is safe here because the finalizer only cleans up the
HPA KEDA made, which the namespace deletion had already removed.

**Note.** The capture script ran every command even after one failed, so it
printed `everything Available` after a run where nothing was installed. Stop at
the first failure.

## 7. `db-secrets.sh` stopped after the first Secret and left a password in `/tmp`

**Seen.** In the same rebuild, `scripts/db-secrets.sh` created `data/pg-catalog`,
then stopped when `ticketdrop/catalog-db` was refused, because `ticketdrop` was
still terminating (entry 6). The CNPG cluster bootstrapped from `pg-catalog`,
but the other five DatabaseRoles reported `secrets "pg-<svc>" not found`. A
file `/tmp/tmp.*` (mode 0600) held catalog's full `DATABASE_URL`, password
included.

**Cause.** The script runs under `set -e`. The failed `kubectl apply` exited it
before the next service's Secrets were made, and before the `rm` of the file the
URL had been written to.

**Fix.** The rebuild runs the script again once `ticketdrop` exists, and deletes
the leftover file. Not yet changed in the script: a `trap` that removes the file
on exit would stop a failure leaving it behind.

## 8. A rebuilt `dev` image is not what the cluster runs, even after a restart

**Seen.** On 17 November 2026 `inventory` was rebuilt with `make up` and the
cluster's Deployment restarted with `kubectl rollout restart`. The new pods
lacked the new code's metric `inventory_hold_batch_size`, and two load runs
against them behaved exactly like the old code. The pods reported image
`docker.io/ticketdrop/inventory@sha256:de1a73d7...`, while the host's
`ticketdrop/inventory:dev` was `sha256:c647e5ae...`, built minutes before.

**Cause.** The cluster's node, `desktop-control-plane` (containerd 2.3.4), has
its own image store. `crictl images` on it lists `ticketdrop/inventory:dev` as a
separate, older image (`d44ffd4d25835`). With `pullPolicy: IfNotPresent` (entry
37) the restarted pods used that copy, and nothing loads the host's rebuild into
the node. Entry 37 records the orders pod running the image built by `make up`;
how that happened then is not known, so either the setup changed since or that
observation needs checking.

**Fix.** Not fixed. Loading images into the node belongs to the cluster setup.
Until it is, cluster runs measure whatever image the node already has, and the
load-test comparison was made on compose instead.

Done by hand once, later the same day, for `inventory` only: rebuilt with
`docker compose -f deploy/local/compose.yaml build inventory` (host image
`sha256:a8734170...`), loaded with `docker save ticketdrop/inventory:dev |
docker exec -i desktop-control-plane ctr -n k8s.io images import -`, then
`kubectl -n ticketdrop rollout restart deployment/inventory`. Both new pods
reported image `sha256:50ad279e...`, the node's copy of that build, and served
`inventory_hold_batch_size`. Every later rebuild needs the same load, for every
service.

## 9. `orders` could not connect to Postgres at 2,000 customers on the cluster

**Seen.** In the load run `load-1794918941` (17 November 2026, 2,000 customers,
batched holds) 115 customers were refused and 314 tickets were left held with
no order. `orders` logged 103 errors of the form `failed to connect to
user=orders database=orders ... FATAL: remaining connection slots are reserved
for roles with the SUPERUSER attribute (SQLSTATE 53300)` or `sorry, too many
clients already`, and answered those buys with 503. The same run at 1,000
customers passed.

**Cause.** All six databases are on one Postgres (`pg-1`), with
`max_connections` 100, of which 3 are reserved for the superuser. No service
sets a pool size, so each pod's pgx pool may open `max(4, NumCPU)`
connections, 16 on this 16-CPU node. Catalog, orders, inventory and scheduler
run two pods each and payments one, so those pools alone may open 144, and
fulfillment adds 16 per pod as KEDA scales it. Pools keep idle connections, so
what a pod opened under load stays open: after the run, idle, the server held
32 for catalog (both pools full, from the shopfront's polling of the drop
page), 26 for inventory, 25 for orders, 9 for payments and 3 for scheduler.
Once the total reached 97, any pool that needed one more connection was
refused. For `orders` that happened after `inventory` had granted the hold,
which is how holds were left with no order (DECISIONS 15).

**Fix.** Each service's pool now has a fixed size (`DATABASE_MAX_CONNS`,
DECISIONS 57), adding up to 83 at most. The 1,000-customer run passed again
with it, Postgres peaking at 65 client connections, and `make drop-check`
passed on compose. The 2,000-customer run has not been repeated, because port
8088 cannot carry it (TROUBLESHOOTING 10). Evidence:
[`11-postgres-connections-exhausted.txt`](evidence/phase-1/11-postgres-connections-exhausted.txt),
[`14-postgres-connections-capped-pools.txt`](evidence/phase-1/14-postgres-connections-capped-pools.txt).

## 10. Port 8088 closes connections above about 1,024 before they reach Traefik

**Seen.** In the same run, 162,354 of k6's 188,490 requests failed with `EOF`,
every one a poll of the drop page through `host.docker.internal:8088`, in
bursts of 976 at a time out of 2,000 customers. The 1,000-customer run had
none.

**Cause.** A probe held a fixed number of connections open through port 8088
(each one a `GET /` a second for 20 s) and compared k6's count with Traefik's
`traefik_entrypoint_requests_total`. With 900 connections nothing failed and
Traefik counted all 17,064 requests. With 1,100, 1,520 requests ended in
`EOF` (about 76 a second, 1,100 less 1,024), and Traefik counted 19,482 of
21,002: exactly the ones that did not fail. So the connections over about
1,024 are closed between the host's port and Traefik, in Docker Desktop's
forwarding to the LoadBalancer address (`172.18.0.2`), not in TicketDrop.
Traefik itself has no low file limit.

**Fix.** None in this repo. A cluster run from this machine is kept to 1,000
customers or fewer, or has to start k6 somewhere that reaches Traefik without
going through port 8088. Evidence:
[`12-port-8088-connection-ceiling.txt`](evidence/phase-1/12-port-8088-connection-ceiling.txt).

## 11. govulncheck v1.1.4 panics on this module

**Seen.** `go run golang.org/x/vuln/cmd/govulncheck@v1.1.4 ./...` stopped
before reporting anything:

```
panic: unexpected expr: *ast.KeyValueExpr
```

**Cause.** v1.1.4 is an old release, picked from an unsorted list of tags. It
is built on an old `golang.org/x/tools` (v0.29.0), and the panic comes from
its source analysis meeting code it does not expect. That the newer Go is what
it cannot handle is inferred, not traced.

**Fix.** govulncheck v1.9.0, chosen from `go list -m -versions`; v1.10.0 was a
day old (DECISIONS 62). Evidence:
[`fail-3-go-checks-on-main.txt`](evidence/phase-3/fail-3-go-checks-on-main.txt).

## 12. govulncheck found 15 vulnerabilities the code reaches

**Seen.** On `main` at Go 1.27.1, govulncheck v1.9.0 exited 3 with "Your code
is affected by 15 vulnerabilities from 1 module and the Go standard library":
14 in the standard library (`net/http`, its HTTP/2 code, `crypto/tls`,
`crypto/x509`, `net/textproto`, `net/http/httputil` and `html/template`),
fixed in 1.27.2, 1.27.3 or 1.27.4, and GO-2026-6629 in
`golang.org/x/text@v0.40.0`, fixed in v0.41.0.

**Cause.** Phase 2 was built on Go 1.27.1, and three patch releases had come
out since. Nothing checked for vulnerabilities before this phase.

**Fix.** Go 1.27.4 in `go.mod` and all nine Dockerfiles, and `x/text` v0.41.0
(DECISIONS 60). govulncheck now reports "No vulnerabilities found". Evidence:
[`fail-3-go-checks-on-main.txt`](evidence/phase-3/fail-3-go-checks-on-main.txt),
[`03-go-checks-local.txt`](evidence/phase-3/03-go-checks-local.txt).

## 13. golangci-lint found 21 issues on its first run

**Seen.** golangci-lint v2.14.0 on `main`, with no config, reported 21
issues: 20 errcheck and 1 staticcheck.

**Cause.** The errcheck ones were return values nobody checked: three of
pgx's deferred `tx.Rollback`, four `Close` calls (three response bodies in the
gateway's tests, one connection in the scheduler), and thirteen others:
`io.WriteString`, `io.Copy`, `w.Write`, JSON `Encode`, `Decode` and
`Unmarshal`, the advisory unlock's `conn.Exec` and the admin server's
`Shutdown`, in `pkg/platform` and in the orders, scheduler and web code and
tests. The staticcheck one (SA4010) was an `orderIDs`
slice in `services/inventory/internal/stock/batch.go` that was appended to and
never read.

**Fix.** `.golangci.yml` excludes the common idioms and pgx's `Rollback`, and
the remaining calls ignore the error explicitly with `_ =` (DECISIONS 61). The
unused slice was removed. The run now reports `0 issues.` Evidence:
[`fail-3-go-checks-on-main.txt`](evidence/phase-3/fail-3-go-checks-on-main.txt),
[`03-go-checks-local.txt`](evidence/phase-3/03-go-checks-local.txt).

## 14. Docker Desktop was killed for memory, and a capture ran against it

**Seen.** The local build-and-scan capture (`04`) failed on every Docker
command:

```
failed to connect to the docker API at unix:///home/king/.docker/desktop/docker.sock;
... dial unix /home/king/.docker/desktop/docker.sock: connect: no such file or directory
```

`systemctl --user status docker-desktop` showed `failed (Result: oom-kill)
since Thu 2026-11-19 16:40:50 KST`, an hour before the capture ran.

**Cause.** At 16:40:45 the laptop ran out of memory (`global_oom`, 30 GB of RAM
and 8 GB of swap). The allocation that triggered it came from `code`
(VS Code), and the kernel killed the largest process it could, Docker
Desktop's virtual machine (`qemu-system-x86`, 2.0 GB anonymous and 5.4 GB
shared memory resident). What was using the rest of the memory was not
captured.

**Fix.** Docker Desktop was started again (19:07) and the capture rerun at
19:26, which passed. The capture script does not check that Docker is running
first, so a stopped daemon leaves a file full of errors that looks like a
capture. Evidence:
[`fail-3-docker-desktop-oom.txt`](evidence/phase-3/fail-3-docker-desktop-oom.txt).

## 15. `gh run list --workflow ci` cannot find the workflow

**Seen.** After `phase-3-ci` was pushed:

```
could not find any workflows named ci
```

`gh workflow list` and `gh run list` were both empty.

**Cause.** `ci.yaml` starts only on a pull request or a push to `main`, so
pushing a feature branch started nothing. GitHub lists a workflow only once
it is on the default branch or has run at least once, so until then it does
not exist by name.

**Fix.** Open the pull request; its first run registers the workflow.

## 16. In the kind job, the Gateway API CRDs were already there, owned by cloud-provider-kind

**Seen.** The first run of the GitOps workflow stopped at `rebuild.sh` step 2,
`kubectl apply --server-side -f platform/gateway-api/standard-install-v1.6.3.yaml`,
with one error per CRD:

```
Apply failed with 1 conflict: conflict with "cloud-provider-kind" using apiextensions.k8s.io/v1: .metadata.annotations.gateway.networking.k8s.io/bundle-version
```

**Cause.** cloud-provider-kind, started so that Traefik's LoadBalancer Service
gets an address, also runs its own Gateway API controller by default
("enabled by default using the standard channel", its README), and it
installs the Gateway API CRDs when it starts. A server-side apply that sets a
field another manager owns is refused unless it takes the field over, so our
CRDs could not be applied over its.

**Fix.** cloud-provider-kind is started with `--gateway-channel disabled`, so
the only Gateway API implementation in the kind cluster is Traefik, as on
Docker Desktop. `--force-conflicts` in `rebuild.sh` was not used: it would
change the script used at home to suit the runner, and two controllers would
still be watching Gateways. Evidence:
[`fail-8-cloud-provider-kind-gateway-crds.txt`](evidence/phase-3/fail-8-cloud-provider-kind-gateway-crds.txt).

## 17. shellcheck in CI failed on `lib.sh`, which passes locally

**Seen.** The same run's lint job failed with SC2148 ("Add a shebang") and
five SC2034 warnings ("appears unused") on `scripts/lib.sh`.

**Cause.** The step ran `shellcheck -x scripts/*.sh`, and the glob includes
`lib.sh`. Checked on its own, `lib.sh` has no shebang because it is sourced,
and its variables are used only by the scripts that source it. Checked
locally, only the scripts that are run had been listed.

**Fix.** The step now checks every `.sh` except `lib.sh`, with `-x -P
SCRIPTDIR`, so `lib.sh` is checked as part of each script that sources it.
Evidence: [`fail-7-shellcheck-lib-alone.txt`](evidence/phase-3/fail-7-shellcheck-lib-alone.txt).

## 18. A new pod is not policed for its first moments, so the NetworkPolicy probe got through

**Seen.** In the kind job, a busybox pod with no labels in `ticketdrop`, where
`default-deny` and `allow-dns` are the only policies that select it, reached
goaws in `data` (`from default: reached; from ticketdrop: reached`). The same
pod did the same on Docker Desktop, the cluster where enforcement was proven
(DECISIONS 49). In a scratch namespace with `default-deny` alone, a pod that
called goaws the moment it started got an answer in 3 of 3 tries; one that
waited 1, 2, 3 or 5 seconds first could not even look the name up (`bad
address`), in 6 of 6.

**Cause.** kindnet's kube-network-policies applies a pod's policies only once
it has seen the pod and its IP, and its log shows it syncing its nftables rules
about once a second. Until then the pod's traffic is not checked. That the
delay is this sync is inferred from the log, not traced. DECISIONS 49's proof
missed it because its pods were left running and the calls were made later,
with `kubectl exec`.

**Fix.** The probe in CI waits 5 seconds before it calls. The window itself is
still there, on Docker Desktop and in kind: anything a pod sends in roughly its
first second, from an init container or from a service at startup, is not
checked against any policy. Evidence:
[`fail-8-networkpolicy-new-pod-window.txt`](evidence/phase-3/fail-8-networkpolicy-new-pod-window.txt).
On EKS the policies are enforced by the VPC CNI's policy agent instead, so a
new pod's first moments have to be tested there in Phase 4, not assumed from
here.

*Tested on EKS, 27 November 2026.* With the VPC CNI's policy agent, a new
pod whose egress is denied called a pod that accepts traffic, every half
second from the moment it started. In `standard` mode its first three calls,
over about 1.5 seconds, got `200` and the rest `000`; in `strict` mode all six
got `000`. Evidence:
[`07-new-pod-window-standard.txt`](evidence/phase-4/07-new-pod-window-standard.txt),
[`07-new-pod-window-strict.txt`](evidence/phase-4/07-new-pod-window-strict.txt).

## 19. The one-service proof PR failed `make vet` on its own comment

**Seen.** PR #5, meant to show that a comment in `services/orders/` builds only
orders, failed the go job: `not gofmt-formatted: services/orders/cmd/main.go`.

**Cause.** The comment was appended with `echo >>` straight after the file's
closing brace, and gofmt wants a blank line before it.

**Fix.** `gofmt -w` on the file, in a second commit on the same PR; the next
run passed with only `build (orders)`. The check did its job: a formatting
slip in a one-line change was refused. Evidence:
[`fail-6-gofmt-proof-comment.txt`](evidence/phase-3/fail-6-gofmt-proof-comment.txt).

## 20. With one service crashing, `rebuild.sh` said four had timed out

**Seen.** On GitOps PR #2, where only orders was broken on purpose
(`DATABASE_MAX_CONNS: "10x"`), the last step of `rebuild.sh` printed

```
timed out waiting for the condition on deployments/orders
timed out waiting for the condition on deployments/payments
timed out waiting for the condition on deployments/scheduler
timed out waiting for the condition on deployments/web
```

while the pod list taken straight after showed payments, scheduler and web
`Running` and `1/1`, and only orders in `CrashLoopBackOff`, logging
`DATABASE_MAX_CONNS: "10x" is not an integer`.

**Cause.** `kubectl wait --for=condition=Available deploy --all --timeout=300s`
checks the Deployments one after another against a single deadline. Orders
used it all up, so every Deployment checked after it was reported as timed out
without being waited for. That the order and the shared deadline explain the
list is inferred from the output (orders first, then the rest in name order),
not read in kubectl's source.

**Fix.** None in the scripts yet. The pod list and each pod's log, which the
CI job prints on failure, name the real one. `rebuild.sh` could wait for each
Deployment on its own, or run `check.sh` before failing, so its message names
only what is down. Evidence:
[`fail-8-chart-blocks-merge.txt`](evidence/phase-3/fail-8-chart-blocks-merge.txt).

## 21. Setting up Identity Center left an unused multi-Region KMS key

**Seen.** The first run of `scripts/orphan-check.sh`, on 23 November 2026,
found one customer-managed KMS key in us-east-1, described as "IAM Identity
Center customer managed key with baseline KMS key policy", with no alias,
created 22 November 2026 at 14:09 UTC while Identity Center was being set up.
It is a multi-Region primary key (`mrk-…`) with a replica in us-west-2, so a
check of us-east-1 alone found only half of it. Each bills about $1 a month.

**Cause.** Identity Center was finally enabled with an AWS-owned key
(`EncryptionConfigurationDetails.KeyType` is `AWS_OWNED_KMS_KEY`), and neither
key has a grant, so nothing uses them. That the setup created them when the
customer-managed key option was offered, and then went on without them, is
inferred from the description and the time, not recorded anywhere.

**Fix.** Deletion scheduled with the shortest window, 7 days: the replica is
`PendingDeletion` until 30 November 2026, and the primary is
`PendingReplicaDeletion` until then, after which its own window starts. A key
pending deletion can still be restored with `aws kms cancel-key-deletion`.
`ALL_REGIONS=1 scripts/orphan-check.sh` is what finds a replica in another
region. Evidence:
[`fail-2-unused-kms-key.txt`](evidence/phase-4/fail-2-unused-kms-key.txt),
[`02-orphan-check-baseline.txt`](evidence/phase-4/02-orphan-check-baseline.txt).

## 22. The network's destroy sat at a hidden prompt for two hours, and left its state lock behind

**Seen.** On 27 November 2026 the step 6 capture ran `terraform destroy` inside
`{ ...; } 2>&1 | mask | tee`. The terminal printed the plan and then nothing
for almost two hours; the NAT gateway, its Elastic IP, the S3 endpoint and the
VPC were all still up and billing. Once the process was gone, a new destroy
failed with "Error acquiring the state lock": `cluster/terraform.tfstate.tflock`
was still in the bucket, taken at 11:55:54 KST by the run that had hung.

**Cause.** `terraform destroy` was waiting for `yes` at its confirmation
prompt. The prompt ends without a newline, and `sed` in the pipe holds a
partial line until the line ends, so it never reached the screen. A Terraform
process that is killed, rather than allowed to finish, does not release an
S3 lock file (`use_lockfile`).

**Fix.** The lock's details (`aws s3 cp s3://…/cluster/terraform.tfstate.tflock -`)
showed it was the hung run's, taken from this machine, so it was released with
`terraform force-unlock <ID>` and the destroy run again with `-auto-approve`:
24 destroyed, orphan check exit 0. Every capture that applies or destroys now
passes `-auto-approve`, or applies a saved plan, so no prompt can hide in a
pipe. The network was up from 11:53 to 13:46 KST, about $0.10. Evidence:
[`06-network-destroy-orphan-check.txt`](evidence/phase-4/06-network-destroy-orphan-check.txt).

## 23. On EKS a pod could not reach a pod on the other node, before any NetworkPolicy

**Seen.** On 27 November 2026, in step 7's NetworkPolicy check, the call from
`client` to `web` that should answer `200` before the deny is applied timed
out (`000`, curl exit 28), in standard mode with no policy in the namespace.
`client` was on the node in us-east-1b and `web` on the one in us-east-1a. A
pod on `web`'s own node got `200`; one on the other node got `000`; DNS worked
from both.

**Cause.** The EKS module's default rules for the node security group let
nodes reach each other only on 53 (TCP and UDP) and 1025-65535. With the VPC
CNI every pod has a VPC address and its traffic crosses that group between
nodes, so a pod listening below 1025, here nginx on 80, could be reached only
from its own node.

**Fix.** `node_security_group_additional_rules` in `eks.tf` adds one rule:
nodes may reach each other on every port and protocol. What a pod may reach
is left to NetworkPolicy. The plan was 1 to add. The two new-pod-window
probes taken before the fix were not valid either: they called a `web` that
already denied all ingress, so they were blocked in either mode. The workbook
now gives `web` an allow rule and denies egress to the probe pod instead.
Evidence:
[`fail-7-pod-traffic-blocked-across-nodes.txt`](evidence/phase-4/fail-7-pod-traffic-blocked-across-nodes.txt).

## 24. Under strict mode the coredns add-on never turned ACTIVE, and the apply timed out after 20 minutes

**Seen.** On 28 November 2026, step 8's apply, on a cluster created in strict
mode the same day, stopped with `waiting for EKS Add-On
(ticketdrop:coredns) create: timeout while waiting for state to become
'ACTIVE' (last state: 'CREATING', timeout: 20m0s)`. Everything else was
created. Both CoreDNS pods were `Running` but `0/1` Ready, with 30 restarts,
and logged `read udp 10.40.85.58:41995->10.40.0.2:53: i/o timeout` and
`waiting for Kubernetes API before starting server`.

The saved run is a retry. CloudTrail shows the cluster created at 18:25 KST
and the coredns add-on created at 18:38, again at 20:18 (the saved run), and
at 21:52 (with the fix). The first attempt's output was not saved.

**Cause.** In strict mode every pod that is not on the host network starts
denied, and stays denied until a policy allows it (DECISIONS 74). On a new
cluster CoreDNS is the only such pod, and nothing allowed it, so it could
reach neither the API server nor the VPC resolver. Step 7 did not hit this
because strict was switched on after CoreDNS was already running.

**Fix.** `coredns-policy.tf` creates a NetworkPolicy for CoreDNS with the
cluster: DNS in from every namespace, DNS out to the VPC resolver
(10.40.0.2), and 443 out to the API server's service address (172.20.0.1).
Applied by hand first, it turned both pods Ready within 30 seconds. They
then resolved `sqs.us-east-1.amazonaws.com` and
`kubernetes.default.svc.cluster.local`. Two narrower versions also worked,
each tested by restarting the pods: without the API endpoints' VPC addresses,
and without an ingress rule for kubelet's probes. That the agent sees the
service address before kube-proxy rewrites it is inferred from the first, not
traced.

The rule that lets DNS in was not tested that day. Those lookups came from a
pod on the host network, which strict mode does not restrict. It was first used
on 1 December 2026, when Argo CD's repo-server, an ordinary pod, resolved
github.com and fetched from it
([`01-argocd-root-synced.txt`](evidence/phase-5/01-argocd-root-synced.txt)).
The plan was then 2 to add and 1 to destroy: the policy, and the
failed add-on, replaced. Evidence:
[`fail-8-coredns-addon-timeout.txt`](evidence/phase-4/fail-8-coredns-addon-timeout.txt).

## 25. An apply stopped on a duplicate security group rule that it had just created itself

**Seen.** On 1 December 2026, `make aws-up` from nothing stopped with `A
duplicate Security Group rule was found on (sg-...)` and
`InvalidPermission.Duplicate`, for
`module.eks.aws_security_group_rule.node["ingress_cluster_9443_webhook"]`. The
rest of what had started finished, so the VPC and its NAT gateway were up and
billing, but the EKS cluster was never created: it waits for every node rule.

**Cause.** CloudTrail shows two calls from that apply to add the 9443 rule, a
second apart. The first succeeded (11:43:25 UTC), and the second was refused
because the rule was there (11:43:26). Every other ingress rule was added in one call.
So the rule was in AWS but not in the state. Terraform did not create it
twice on purpose: the AWS SDK repeats a call whose answer it does not get, and
adding a rule is not safe to repeat. That the first answer was lost is
inferred; CloudTrail shows only what AWS received. The message's own
explanation, two groups overwriting each other in the state, does not fit: one
rule, one group, and an empty state before the apply.

**Fix.** Running it again would fail the same way, because the state still
lacks the rule. Delete the rule in AWS by its ID, so the next apply creates it:

    aws ec2 revoke-security-group-ingress --group-id <node sg> \
      --security-group-rule-ids <sgr id from describe-security-group-rules>
    make aws-up

Nothing uses the rule at that point, as there are no nodes. `terraform import`
would also work. With the rule deleted, the next `make aws-up` created it and
finished. Nothing changes in the code: it is one lost answer, not a mistake in
the configuration. Evidence:
[`fail-1-duplicate-sg-rule.png`](evidence/phase-5/fail-1-duplicate-sg-rule.png)
and [`fail-1-duplicate-sg-rule.txt`](evidence/phase-5/fail-1-duplicate-sg-rule.txt).

## 26. aws-down sometimes did not drop CoreDNS's policy from state before the destroy

**Seen.** On 1 December 2026, `make aws-down` destroyed 142 resources, not the
141 of 30 November, and its output has no `Removed
kubernetes_network_policy_v1.coredns`. Terraform deleted that policy through
the Kubernetes API. Nothing failed, because the laptop's address had not
changed. If it had, the API would not have answered.

**Cause.** `aws-down.sh` decided with
`if tf state list | grep -qx 'kubernetes_network_policy_v1.coredns'`, under
`pipefail`. `grep -q` exits at the first match. If terraform is still printing,
it is killed by the broken pipe (exit 141), and `pipefail` makes the whole test
false, so "found" reads as "not there". Which one happens depends on timing: on
a saved copy of that day's state, the same line found the policy 19 times out
of 40. On 30 November it happened to work.

**Fix.** The script reads the whole state with `state pull` and counts with jq,
which reads to the end. It also stops if the state cannot be read, where the
old test went on to the destroy. Run with stubbed tools: the policy was dropped
40 times out of 40, and it behaved as intended with no policy, an empty state,
no state, and an unreadable one. It has not run against a cluster yet.
Evidence:
[`01-down-with-argocd.txt`](evidence/phase-5/01-down-with-argocd.txt).

## 27. Run as the IAM user, the apply built the cluster but its API answered Unauthorized

**Seen.** On 3 December 2026, `time make aws-up` stopped with two errors.
`kubernetes_network_policy_v1.coredns` failed with `Error: Unauthorized`, and
the coredns add-on with `timeout while waiting for state to become 'ACTIVE'
(last state: 'CREATING', timeout: 20m0s)`. Everything else was created: the
cluster was ACTIVE (04:04 UTC) and both nodes were up, so it was billing.
Terraform marked the add-on tainted, and warned that the next apply would
replace it.

**Cause.** The shell had no `AWS_PROFILE`, so every call ran as the default
profile, the IAM user `Jose`, not the SSO role. The AWS side does not care:
that user may create everything. The cluster does: only the SSO role has an
access entry (`cluster/eks.tf`). The authenticator log, in the cluster's
CloudWatch log group, shows it at 04:15:37 UTC: `access denied` for
`user/Jose`, `error="identity is not mapped"`. A 401 is the API not knowing
who is calling. A 403 would have been a known caller without the rights.
Without its policy CoreDNS could not turn Ready, and the add-on timed out
as in entry 24.

**Fix.** Run it again as the SSO role: `AWS_PROFILE=ticketdrop make aws-up`.
The re-run passed. It created the policy at 04:53:51 UTC, and two seconds later
the replacement add-on, which turned ACTIVE. The two CoreDNS pods were the
same ones as before, 45 minutes old with 11 restarts each. Replacing the
add-on kept them, and they turned Ready once the policy existed. Every
Application, Karpenter's two included, ended Synced and Healthy. To stop it
happening again, `aws-up` and `aws-down` now default `AWS_PROFILE`
to `ticketdrop`. Before anything else, they stop unless the caller is the SSO
role. Tested against both profiles: `ticketdrop` is allowed, and `default` is
refused as `user/Jose`. Evidence:
[`fail-3-unauthorized-as-iam-user.png`](evidence/phase-5/fail-3-unauthorized-as-iam-user.png).

## 28. The NLB was never made: the load balancer controller's webhook and its CA came from two renders

**Seen.** On 3 December 2026, after `make aws-up`, `traefik` stayed Synced
and Progressing, and `front-door` (wave 4) was never created. Traefik's
Service had no address (`EXTERNAL-IP <pending>`). From 17:05 UTC on, each
time the load balancer controller tried to build the NLB, it logged:
`failed calling webhook "mtargetgroupbinding.elbv2.k8s.aws": ... x509:
certificate signed by unknown authority`. Its webhook server logged `TLS
handshake error ... bad certificate` at the same second. The same text was
on the Service as a `FailedDeployModel` event.

**Cause.** The controller builds an NLB by creating a TargetGroupBinding,
and that call goes through its own webhook. The chart makes the webhook's
certificate and CA when it renders, with new ones each render. The Secret
`aws-load-balancer-tls` held a CA made at 17:04:15. The `caBundle` in both
webhook configurations held a different one, made at 17:04:20. `openssl
verify` passed the serving certificate against the Secret's CA and failed it
against the `caBundle`. Argo CD created both, in what its history shows as
one sync (17:04:26), so they came from two renders. What was captured
doesn't show why Argo CD used two. Either way, a chart that generates its
own certificates gives different output on every render, so it can't be
trusted under Argo CD. The `ignoreDifferences` on the Secret and the
`caBundle` (DECISIONS 82, first version), with `RespectIgnoreDifferences`,
then kept the live values, so no later sync or self-heal could fix the
mismatch.

**Fix.** cert-manager makes the certificate (`enableCertManager: true` in
`ticketdrop-gitops/platform/aws-load-balancer-controller/values.yaml`).
The chart then renders a self-signed Issuer, a CA Certificate, a CA Issuer
and the serving Certificate, and no Secret. It also annotates both webhook
configurations with `cert-manager.io/inject-ca-from`, so cert-manager's
cainjector writes the CA that signed the certificate. Three other changes:
- the controller moves to wave 3, after cert-manager;
- the Secret's `ignoreDifferences` is dropped, and the `caBundle`'s stays,
  since the cainjector writes it;
- `validate.sh` fails if the render holds a Secret, or lacks the two
  annotations.

Run on a fresh cluster on 6 December 2026, in Phase 5's exit run: the
four cert-manager objects were READY, the Secret and both `caBundle`s
held the same CA fingerprint, and the NLB was made with nothing done by
hand ([`05-all-synced.txt`](evidence/phase-5/05-all-synced.txt)). For a
cluster still in the old state, copying the Secret's `ca.crt` into each
webhook's `caBundle` and restarting the controller lets it retry.
Evidence:
[`fail-4-webhook-ca-mismatch.txt`](evidence/phase-5/fail-4-webhook-ca-mismatch.txt),
[`fail-4-webhook-ca-mismatch.png`](evidence/phase-5/fail-4-webhook-ca-mismatch.png).

## 29. An order on EKS looked stuck and its notification log timed out, though both had worked

**Seen.** On 18 December 2026, the first order placed on EKS came back
`still pending` after two and a half minutes of checking. Then
`kubectl logs deploy/notifications` failed with `timed out waiting for the
condition`, and the count of notifications was 0.

**Cause.** The order was fine: its page said "You're in", and KEDA had taken
fulfillment from 0 to 1 and back. Both checks were wrong.
- The loop searched the order's page for `ticketed`. That is the status in
  the API. The page says "You're in", so the loop could never match.
- `kubectl logs deploy/<name>` waits for a pod. KEDA removes the
  notifications pod 60 seconds after its queue empties (`cooldownPeriod`),
  and the log goes with it. The broken loop ran for longer than that, so
  there was nothing left to read.

**Fix.** The workbook and the runbook (Phase 6, step 4) now look for the
page's own words, and read the log straight after, by label
(`-l app.kubernetes.io/name=notifications`) and in a loop. With a label, no
pod means no lines instead of a timeout. A second order, with the log
followed while the pod ran, was confirmed in 31 seconds and its customer told
once. Until logs are kept outside the pods, anything at 0 replicas has to be
read while it runs. Evidence:
[`04-first-order.txt`](evidence/phase-6/04-first-order.txt),
[`04-order-outcome.txt`](evidence/phase-6/04-order-outcome.txt).

## 30. A capture saved a database password and it was pushed

**Seen.** On 18 December 2026, `03-psql-own-db.txt`, captured on 11 December
and already pushed to this public repo, had catalog's database password in it
in plain text.

**Cause.** The block ran `export PGPASSWORD=$(aws secretsmanager ...)`, and
its comment said the password was never printed. The workbook's "Copy + save"
runs each block under `set -x`, which prints every variable with its value.
It masks account IDs, role IDs and my IP, but not passwords.

**Fix.** The password is masked in the file. It is still in Git's history,
but it opens nothing: each cluster gets new passwords, and the live one is
different. The block now writes the password to a file in memory
(`PGPASSFILE`, made by `mktemp` in `/dev/shm`) and deletes it at the end, so
it never becomes a traced value. Run under `set -x` against the live cluster,
the output held no password. A secret must not go into a variable in any
block that gets saved.

## 31. A capture block ran kubectl forever, adding `--context` each time

**Seen.** On 19 December 2026, in Phase 6's exit run, `05-change-to-pods.txt`
recorded the merge, the release run and the bump PR. Then, at the step that
waits for Argo CD, every line of the trace was the same `kubectl` command
with one more `--context ticketdrop-eks` than the line before. It ran until
Ctrl-C and left a 71 MB file.

**Cause.** `~/.bashrc` has `alias k=kubectl`. Bash expands an alias when it
reads a line, and that includes the name in a function definition. So the
block's helper, `k() { kubectl --context ticketdrop-eks "$@"; }`, defined a
function named `kubectl` that calls itself, adding `--context` each time
and never reaching the real kubectl. A test shell with the same alias did the
same. "Copy + save" pastes the block as one `{ }` group, which bash reads
whole before running it, so an `unalias` inside the block would come too late.

**Fix.** The helper in the workbook and the runbook is now
`kt() { command kubectl --context ticketdrop-eks "$@"; }`. A new name avoids
the alias, and `command` skips any function named `kubectl`, such as one left
in a terminal where this already happened (`unset -f kubectl` removes it).
The change itself had gone through: the file was trimmed to the steps it
recorded, and steps 4 to 6 were read back from the cluster afterwards (Argo
CD's sync times and the new pods' Ready times) and added to it. Evidence:
[`05-change-to-pods.txt`](evidence/phase-6/05-change-to-pods.txt).

## 32. node-exporter stayed Pending on a full node, and `aws-up` timed out

**Seen.** On 20 December 2026, the first `make aws-up` with
kube-prometheus-stack ended with `timed out waiting for the condition on
applications/root`. kube-prometheus-stack was `OutOfSync` and `Progressing`,
waiting for its node-exporter DaemonSet: 3 pods wanted, 2 ready. The third,
tied to the managed node `ip-10-40-57-51`, was Pending with `1 Too many pods`
and `No preemption victims found for incoming pod`. Root stops at a wave until
that wave is healthy, so waves 3 to 5 (the front door, Postgres and the nine
services) were never applied.

**Cause.** A t4g.medium holds 17 pods, and the managed node already had 17:
the AWS DaemonSets, CoreDNS, Karpenter, Argo CD, cert-manager, external-secrets,
KEDA's metrics server and three of the stack's own pods, which reached it
first. A DaemonSet pod is pinned to its node, so Karpenter can't help by adding
one. The scheduler could have evicted a pod to make room, but it only evicts
pods of lower priority, and node-exporter had none set: priority 0, like
every other pod there that wasn't already higher. EKS's own DaemonSets
(`aws-node`, `kube-proxy`, `ebs-csi-node`, `eks-pod-identity-agent`) avoid this
with `system-node-critical`.

**Fix.** `prometheus-node-exporter.priorityClassName: system-node-critical` in
the GitOps repo's `platform/kube-prometheus-stack/values.yaml`. The scheduler
now evicts a priority-0 pod from a full node for it, and Karpenter places that
pod on another node. Any DaemonSet added later needs the same, or it will hit
this on whichever node fills first. Evidence:
[`01-node-exporter-pending.txt`](evidence/phase-7/01-node-exporter-pending.txt).

The merged fix did nothing for 10 minutes on the running cluster. Argo CD had
the new commit, but the first sync, on the old one, was still `Running`,
waiting for a healthy node-exporter that could never come, and Argo CD starts
no new sync while one runs. Ending it, with `argocd app terminate-op
kube-prometheus-stack` or
`kt patch application kube-prometheus-stack -n argocd --type merge -p '{"status":{"operationState":{"phase":"Terminating"}}}'`,
let automated sync start again on the new commit. node-exporter was 4/4
within a minute, a Karpenter node taking the pod it displaced, and every app
was Synced and Healthy five minutes later, with no second `aws-up`. A fresh
cluster gets the fix from its first sync.

## 33. `aws-down` left the `argocd` namespace stuck, held by Prometheus's finalizer

**Seen.** On 22 December 2026, the first `make aws-down` with
kube-prometheus-stack ended in `terraform destroy` of `gitops-bootstrap` with
`timeout while waiting for resource to be gone (last state: 'Terminating',
timeout: 5m0s)`, after Helm had uninstalled Argo CD. The `argocd` namespace
was `Terminating`, held by four Applications (root, kube-prometheus-stack,
gateway-api, namespaces), each still carrying Argo CD's
`resources-finalizer.argocd.argoproj.io` with no Argo CD left to remove it.

**Cause.** Deleting root deleted kube-prometheus-stack, and Argo CD deleted
everything that app made at once, the Prometheus operator included. The
Prometheus and Alertmanager resources each carry
`monitoring.coreos.com/status-cleanup`, a finalizer only the operator removes,
so with the operator gone they stayed, deletion stamped one second after the
app. The app's own finalizer waited on them, root waited on the app,
Terraform's 5 minutes ran out, and the next run uninstalled Argo CD under the
four Applications. It is the trap KEDA's ScaledObjects set for the services
(DECISIONS 80), where `aws-down` already deletes them while KEDA runs.

**Fix.** By hand on the day: nothing that bills was left (no NodeClaims,
volumes or load balancers), so the two `status-cleanup` finalizers were
cleared, then the four Applications' finalizers, and the namespace went at
once. For next time, `scripts/aws-down.sh` has a step (now 5, entry 34)
before `terraform destroy`: it turns off kube-prometheus-stack's automated sync (self-heal
would put them back), deletes the Prometheus and Alertmanager resources and
waits while the operator still runs, then deletes the app. Any operator added
later whose resources keep a finalizer needs the same. Evidence:
[`fail-argocd-namespace-stuck.txt`](evidence/phase-7/fail-argocd-namespace-stuck.txt).

## 34. `aws-up` timed out: Prometheus waited for a node that the next wave makes

**Seen.** On 24 December 2026, the first `make aws-up` after Phase 7 step 2
ended in `timed out waiting for the condition on applications/root`, with
kube-prometheus-stack `OutOfSync and Degraded` (its Prometheus and
Alertmanager) and its last sync `waiting for completion of hook
batch/Job/kube-prometheus-stack-admission-create`. Only the apps of waves -1
to 2 existed: no `karpenter-nodes`, `traefik` or anything later, and no
NodePool. The Prometheus, Alertmanager and admission Job pods were Pending,
`0/2 nodes are available: 2 Too many pods ... No preemption victims found`:
both managed `t4g.medium` nodes held their 17.

**Cause.** kube-prometheus-stack was in wave 2, and Karpenter's NodePool comes
from `karpenter-nodes`, in wave 3. Root applies a wave only once the one
before is healthy, so the stack's last three pods waited for a node, and the
NodePool that would have brought one waited for them. On 20 December
(entry 32) only node-exporter was left without room; this time three pods
were. Which pods reach the managed nodes first is not fixed, so wave 2 can
only hold what fits on them whatever the order.

**Fix.** In ticketdrop-gitops, kube-prometheus-stack is in wave 3, with
`karpenter-nodes`, so Karpenter can add a node for whatever doesn't fit, and
its CRD still comes before the services' ServiceMonitors (wave 5). YACE and
the dashboards, which need the stack first, move to wave 4. Since Prometheus
and its operator may now run on a Karpenter node, `scripts/aws-down.sh`
deletes them (step 5) before Karpenter's nodes (step 6): otherwise the
operator could go with its node before removing Prometheus's finalizer
(entry 33). Evidence:
[`fail-prometheus-waits-for-a-node.txt`](evidence/phase-7/fail-prometheus-waits-for-a-node.txt).

## 35. Grafana evicted from a small Spot node, and Postgres waiting on the full managed nodes

**Seen.** On 24 December 2026, once entry 34's fix let waves 3 and 4 in,
Karpenter added Spot nodes for the monitoring pods: a `c9g.medium` with about
1 GiB allocatable, then a `c6g.medium`. The first went into MemoryPressure.
Its kubelet evicted Grafana (`Container grafana was using 288516Ki, request
is 0`, and each sidecar about 100Mi, `request is 0`), and turned away 54 more
Grafana pods with `The node had condition: [MemoryPressure]` while the
ReplicaSet kept replacing them; Prometheus was restarted on the other node.
kube-prometheus-stack went back to Degraded. Postgres's `pg-1-initdb` pod
stayed Pending with `2 Too many pods` on the managed nodes and `didn't match
Pod's node affinity` on Karpenter's, so `postgres` stayed Progressing.

**Cause.** Two, both made visible by moving the stack to wave 3:
- No pod in the stack asked for memory, apart from Alertmanager. The scheduler
  and Karpenter place pods by their requests, so Karpenter chose a small node
  for pods that use about 520Mi (Grafana) and 280Mi and rising (Prometheus).
  On the managed `t4g.medium` nodes, where the stack used to land, the spare
  memory hid it.
- Postgres may run only on the managed nodes (DECISIONS 84), which by wave 4
  hold their 17 pods each, and at priority 0 it can push none of them out:
  the same trap as node-exporter's in entry 32.

**Fix.** In ticketdrop-gitops:
- `platform/kube-prometheus-stack/values.yaml` gives every container requests
  and a memory limit, from what was measured on the day: Grafana 384Mi (limit
  640Mi) and each sidecar 96Mi (160Mi), Prometheus 512Mi (1Gi), the rest 24 to
  48Mi. Karpenter then picks a node with room, and a pod that outgrows its
  limit is restarted alone.
- `platform/eks/data.yaml` adds the PriorityClass `ticketdrop-data` (1000000:
  above every controller's 0, below EKS's `system-cluster-critical`), and
  `platform/postgres/eks/cluster.yaml` gives it to every pod CloudNativePG
  makes, the initdb job's included. The scheduler can then evict a controller
  from a managed node for Postgres, and Karpenter places the controller
  elsewhere.

On the day, the initdb job made before the change kept priority 0, and the
new priority was not what let it in. The stack's sync with these values
replaced the node-exporter pods, and the new ones (`system-node-critical`)
preempted Prometheus on both managed nodes, which then ran on Karpenter's.
The old initdb pod took the slot that freed, ten seconds later; `pg-1`
followed with `ticketdrop-data`, and every app was Synced and Healthy within
about ten minutes of the merge, with no second `aws-up`. Whether the
priority gets Postgres onto a full managed node is still to be seen on the
next `aws-up`. Evidence:
[`fail-grafana-evicted-postgres-pending.txt`](evidence/phase-7/fail-grafana-evicted-postgres-pending.txt).

## 36. The dashboards capture finished but the terminal never came back: the port-forwards outlived `kill`

**Seen.** On 26 December 2026, Phase 7 step 2's Copy + save block ran to its
last line at 17:22:10 (`kill 3738489 3738490`, then `rm -f` of the password
file), and the terminal still hadn't returned eight minutes later. The two
port-forwards it started were still running, as PIDs 3738491 (Grafana) and
3738493 (catalog). The capture itself was complete.

**Cause.** The block started them as `kt port-forward … >/dev/null &`. `kt`
is a shell function, so `&` ran it in a background subshell, and `$!` was
that subshell's PID; kubectl was its child. `kill $gpf $cpf` stopped the
subshells and left kubectl running. Copy + save runs the block as
`{ …; } 2>&1 | sed … | tee`, and only stdout had gone to `/dev/null`, so each
kubectl still held the pipe through its stderr, and `sed` and `tee` waited
for an end that never came. Step 1's block had the same two lines.

**Fix.** The port-forwards in steps 1 and 2, in the workbook and the
runbook, start kubectl itself, `command kubectl --context ticketdrop-eks
port-forward … >/dev/null 2>&1 &`, so `$!` is kubectl and nothing in the
background holds the pipe. Blocks that already ran plain `kubectl … &` were
not affected. Evidence:
[`02-dashboards.txt`](evidence/phase-7/02-dashboards.txt), which ends at the
`rm -f`.

## 37. `aws-down` failed uninstalling `argocd-apps`: one Deployment took the whole ten minutes

**Seen.** On 28 December 2026, `make aws-down` stopped in the
`gitops-bootstrap` destroy with `Unable to uninstall Helm release argocd-apps:
uninstallation completed with 1 error(s): context deadline exceeded`. Looked
at minutes later, nothing was stuck: root, every app it made and their
namespaces were gone, and only Argo CD itself was left.

**Cause.** Uninstalling `argocd-apps` deletes the root app, and Helm waits
while root deletes every app it made, wave by wave, for up to the release's
`timeout` of 600 seconds. All but one of the operators went in about ten
seconds. cert-manager was left with one object from 06:58:34 to 07:08:33 UTC,
the Deployment `cert-manager-cainjector`, and root holds the earlier waves
until it goes. Everything after it took 11 seconds, ending at 07:08:44, just
after Helm had given up at about 07:08:25. Why that Deployment took ten
minutes is not known: its events went with its namespace.

**Fix.** On the day, `make aws-down` again: it found the release gone and
carried on to Argo CD and the cluster. For next time, the release's `timeout`
is 1200 seconds (`terraform/live/gitops-bootstrap/main.tf`). It costs nothing
when the delete is quick, and a destroy uses the value the last apply saved,
so it counts from the next `aws-up`. It allows for a slow delete; it does not
cure one. If it happens again, before running anything else, look at what the
app is waiting for, while its events are still there:
`kubectl --context ticketdrop-eks get deploy,rs,pods -n cert-manager` and
`kubectl --context ticketdrop-eks get events -n cert-manager`. A finalizer
left with no controller to remove it (entry 33) looks the same from Helm, but
never clears by itself. Evidence:
[`fail-argocd-apps-uninstall-timeout.txt`](evidence/phase-7/fail-argocd-apps-uninstall-timeout.txt).

## 38. The demo drop failed on EKS with every order settled: one query lost its connection

**Seen.** On 1 January 2027, the first `make demo-drop TARGET=eks` with 50
customers ended `demo drop FAILED: 1 check(s)`. Every other check passed:

```
error: read tcp <laptop>-><cluster API>:443: read: connection reset by peer
  FAIL  orders still pending: got , want 0
```

**Cause.** The checks read Postgres through `kubectl exec`, over the internet.
That one connection was reset, so the query printed nothing, and the check
compared an empty answer with 0. Why it was reset is not known. The same
queries a few minutes later found 0 pending, 18 orders ticketed, 1 failed on a
declined card, and 49 tickets for 49 gone from stock.

**Fix.** With `TARGET=eks`, `sql` and `prom` in `scripts/lib.sh` try up to
three times, two seconds apart, and print only the answer of the try that
worked. A wrong number still fails the check. If all three tries fail, the
check still says `got ,` with nothing after it, which means the question was
never answered and says nothing about the drop. The workbook's blocks have
their own `pg` and do not retry. The second run, before this change, passed
all nine checks.

## 39. After a node died, no scheduler led for 19 minutes: Postgres still held the dead leader's lock

**Seen.** On 1 January 2027, Phase 8's node kill terminated the Spot node that
ran both scheduler pods, with `--skip-os-shutdown`. Every pod was running again
within a minute and the drop's orders settled, but:
- The next drop would not start: `Prometheus does not show one scheduler leader`.
  Both new scheduler pods were Ready and reported `scheduler_leader` 0.
- Two holds from the killed drop, 7 tickets, stayed out of stock after they
  had expired.
- From 13:58:30 to 13:59:29 UTC Postgres refused connections to the scheduler,
  fulfillment and orders: `remaining connection slots are reserved`.

Kubernetes showed nothing wrong: no pod was unready, and no alert covers it.

**Cause.** The leader holds a Postgres advisory lock for as long as its
connection lasts. A process that is killed has its connections closed by the
kernel, which is why `outage-check` sees a standby take over in seconds. A
machine that dies closes nothing. Postgres asks a silent client whether it is
still there only after the system's keepalive time, two hours on Linux, and
nothing here set a shorter one. Nineteen minutes later 41 of its 79 client
connections still belonged to pods on the dead node, the leader's among them.
With no leader, no drop opens and no hold expires. The same 41 had used up the
spare connections while the new pods were filling their pools (DECISIONS 57
counts only live pods).

**Fix.** On the day, the 41 were closed with `pg_terminate_backend`, chosen by
the dead pods' addresses. A scheduler led at 14:16:41 UTC, 19 minutes after
the kill, and the 7 tickets went back in the same second.

For next time, Postgres on EKS asks a silent client after 30 seconds and gives
up after a minute: `tcp_keepalives_idle`, `_interval` and `_count`, and
`tcp_user_timeout` for a client that died with an answer on its way
(`platform/postgres/eks/cluster.yaml` in ticketdrop-gitops). Tested on the
laptop with two Postgres 18.6 containers, each with a client that took a lock
and then lost its network: with the settings the lock was free after 62
seconds; without them it was still held after 85, when the test stopped.

Then on EKS, an hour after the first kill: the node with the leading scheduler
was terminated the same way at 15:00:17 UTC, and another scheduler led at
15:01:23, 66 seconds later, with nobody touching it. Postgres refused no
connection, and minutes later none was left from the dead node. For that
minute after a node dies there is still no leader, and the dead connections
still count against the limit.
Evidence: [`fail-no-scheduler-leader.txt`](evidence/phase-8/fail-no-scheduler-leader.txt),
[`fail-spot-drop-no-leader.txt`](evidence/phase-8/fail-spot-drop-no-leader.txt),
[`02-node-kill-2.txt`](evidence/phase-8/02-node-kill-2.txt).

## 40. drop-check failed twice on EKS with nothing wrong: the services start from zero

**Seen.** On 2 January 2027, after Phase 9's timed rebuild, `make drop-check
TARGET=eks` failed one check, and a second run with `KILL=fulfillment` failed
two:

```
  FAIL  payments had no work left when it was killed; rerun with more orders

  FAIL  there was no running fulfillment pod to delete
  FAIL  customers told how their order ended, once each: got 233, want 401
```

Every order had ended, nothing was oversold, and stock, holds and tickets
agreed in both runs.

**Cause.** KEDA keeps payments, fulfillment and notifications at 0 pods, and the
script was written for services that are already running.
- **The kill.** It came once all the orders were placed and 10% of them had
  ended. Most orders can't end before fulfillment has started, and by then
  payments had been finished for 18 seconds. In the second run 42 of 401
  payments were declined. Those orders end without fulfillment, so 10% was
  reached before it had a pod, and the script still printed `PASS fulfillment
  was killed mid-run`.
- **The count.** It added up each notifications pod's counter in Prometheus,
  which reads it every 30 seconds. KEDA removed one of the two pods 29 seconds
  after it started. Prometheus had last read 25 from it, and the other 168
  notices were in no metric. SQS counted 401 messages sent to the queue, 401
  received and 401 deleted.

**Fix.** In `scripts/drop-check.sh` and `scripts/lib.sh`:
- Payments or fulfillment is killed as soon as it has handled some orders
  itself, while more are still being placed. Inventory is still killed after the
  last order, because without it an order is refused.
- On EKS the default is 1,500 orders for 2,500 tickets, so orders keep coming
  in until after the kill.
- If nothing was killed, the run fails and says so.
- On EKS the customers told are counted from SQS's `NumberOfMessagesReceived`
  for the notifications queue. For the two runs above it gives 441 and 401, the
  number of accepted orders in each.

Evidence: [`01-rebuild-timed.txt`](evidence/phase-9/01-rebuild-timed.txt).
