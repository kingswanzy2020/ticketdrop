#!/usr/bin/env bash
# Destroys Argo CD (terraform/live/gitops-bootstrap), then the cluster layer
# (terraform/live/cluster), then runs the orphan check. Never touches
# live/foundation or the state bucket.
#
#   scripts/aws-down.sh   # or: make aws-down; CLUSTER, default ticketdrop
#
# Exit 0: destroyed, and nothing bills. Otherwise the failing step's code;
# the orphan check's are 1 (something bills) and 2 (it could not check).
set -euo pipefail
cd "$(dirname "$0")/.."

export AWS_PAGER=""
CLUSTER=${CLUSTER:-ticketdrop}
tf() { terraform -chdir=terraform/live/cluster "$@"; }
tfb() { terraform -chdir=terraform/live/gitops-bootstrap "$@"; }
k() { kubectl --context ticketdrop-eks "$@"; }

color=()
[ -t 1 ] || color=(-no-color)

# The same identity as aws-up: only the SSO role can reach the cluster's API
# (TROUBLESHOOTING 27).
export AWS_PROFILE=${AWS_PROFILE:-ticketdrop}
if ! account=$(aws sts get-caller-identity --query Account --output text); then
  echo "aws-down: no AWS session; run: aws sso login --profile $AWS_PROFILE" >&2
  exit 2
fi
arn=$(aws sts get-caller-identity --query Arn --output text)
if [[ $arn != *:assumed-role/AWSReservedSSO_AdministratorAccess_* ]]; then
  echo "aws-down: running as ${arn##*:}, which the cluster does not let in." >&2
  echo "aws-down: use the SSO role: unset AWS_PROFILE, or set it to ticketdrop." >&2
  exit 2
fi

# Argo CD first, while the cluster it runs in is still there. Deleting the root
# app deletes what it made. Before that, below, the services, Postgres's volume,
# the routes' DNS records, the NLB, Prometheus and Karpenter's nodes are
# removed and waited for, in that order, while the controllers that made them
# still run.
tfb init -input=false "${color[@]}"
# Counted from state pull, because state list fails before the first apply. A
# state that cannot be read stops the script here.
count=$(tfb state pull | jq '.resources // [] | length')
if [ "${count:-0}" -gt 0 ]; then
  up=$(aws eks list-clusters --query "contains(clusters, '$CLUSTER')" --output text)
  if [ "$up" = True ]; then
    if ! kubectl --context ticketdrop-eks get --raw /readyz --request-timeout=15s >/dev/null; then
      echo "aws-down: the EKS API did not answer, and Argo CD is removed through it." >&2
      echo "aws-down: if your address has changed, run make aws-up first, then this again." >&2
      exit 2
    fi
    # Four controllers make things in AWS that Terraform never knew about, and
    # KEDA keeps finalizers on the services' ScaledObjects; only a running
    # controller removes either. So before root goes, each app that uses them
    # is deleted and its things waited for, with the controllers still up.
    # First, stop root putting those apps back.
    if k get application/root -n argocd >/dev/null 2>&1; then
      k patch application/root -n argocd --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
    fi

    # 1. The services, while KEDA and Postgres still run. Each ScaledObject
    # keeps a finalizer that only KEDA removes, so if KEDA went first the
    # ticketdrop namespace, and root's delete with it, would never finish
    # (DECISIONS 80). Deleting the ApplicationSet deletes the Applications it
    # owns, and their finalizer deletes what each made. Their names are read
    # first: a named wait counts one already gone as done.
    if k get applicationset/services -n argocd >/dev/null 2>&1; then
      apps=$(k get applications -n argocd -o json | jq -r '.items[]
        | select(any(.metadata.ownerReferences[]?; .kind == "ApplicationSet" and .name == "services"))
        | "application/" + .metadata.name')
      k delete applicationset/services -n argocd --wait=false
      # Word splitting on purpose: one name per argument.
      # shellcheck disable=SC2086
      if [ -n "$apps" ] && ! k wait $apps -n argocd --for=delete --timeout=10m; then
        echo "aws-down: the services' apps did not go; see: kubectl --context ticketdrop-eks get applications -n argocd" >&2
        exit 1
      fi
      # kubectl wait fails on an empty list, so only when there is one.
      if [ -n "$(k get scaledobjects -n ticketdrop -o name 2>/dev/null)" ] &&
        ! k wait scaledobjects --all -n ticketdrop --for=delete --timeout=5m; then
        echo "aws-down: ScaledObjects are left in ticketdrop; see: kubectl --context ticketdrop-eks logs -n keda deploy/keda-operator" >&2
        exit 1
      fi
    fi

    # 2. Postgres, so the EBS CSI driver deletes its volume. Deleting the app
    # deletes the Cluster, CloudNativePG deletes its claim, and the volume's
    # reclaim policy is Delete; a PersistentVolume goes only once the driver has
    # deleted the EBS volume behind it. A volume left behind blocks nothing but
    # bills, so a timeout warns with the volume IDs and carries on.
    if k get application/postgres -n argocd >/dev/null 2>&1; then
      k delete application/postgres -n argocd --wait=false
      # kubectl wait fails on an empty list, so only when there is one.
      if [ -n "$(k get pv -o name)" ] &&
        ! k wait pv --all --for=delete --timeout=10m; then
        echo "aws-down: these EBS volumes were not deleted; delete them by hand once the cluster is gone:" >&2
        k get pv -o jsonpath='{range .items[*]}aws-down:   {.spec.csi.volumeHandle}{"\n"}{end}' >&2 || true
      fi
    fi

    # 3. The routes, so external-dns (policy sync) deletes their records: an
    # alias A record and its TXT owner record per hostname (DECISIONS 82).
    # Done when no TXT record in the zone names this cluster as its owner.
    if k get application/front-door -n argocd >/dev/null 2>&1; then
      k delete application/front-door -n argocd --wait=false
      # By name: the lookup starts at that name and lists on from there.
      zone=$(aws route53 list-hosted-zones-by-name --dns-name kahmedt.com --max-items 1 \
        --query "HostedZones[?Name=='kahmedt.com.'].Id | [0]" --output text)
      # How many records external-dns still owns. A failed call answers
      # "unknown", so it is never read as none.
      owned() {
        local v
        v=$(aws route53 list-resource-record-sets --hosted-zone-id "$zone" \
          --query "ResourceRecordSets[?Type=='TXT'].ResourceRecords[].Value" --output text) ||
          { echo unknown; return; }
        grep -c 'external-dns/owner=ticketdrop' <<<"$v" || true
      }
      for _ in $(seq 1 30); do
        [ "$(owned)" = 0 ] && break
        sleep 10
      done
      # A record left behind bills nothing, and the cluster still does, so this
      # warns and carries on.
      if [ "$(owned)" != 0 ]; then
        echo "aws-down: external-dns's records are still in kahmedt.com; delete them by hand:" >&2
        echo "aws-down:   aws route53 list-resource-record-sets --hosted-zone-id $zone" >&2
      fi
    fi

    # 4. Traefik's Service, so the load balancer controller deletes the NLB, its
    # target groups and its security groups. The Service keeps its finalizer
    # until they are gone, and an NLB left behind would bill and stop the VPC's
    # destroy, so this one stops the script.
    if k get service/traefik -n traefik >/dev/null 2>&1; then
      k delete application/traefik -n argocd --wait=false
      if ! k wait service/traefik -n traefik --for=delete --timeout=10m; then
        echo "aws-down: the NLB was not removed; see: kubectl --context ticketdrop-eks logs -n kube-system deploy/aws-load-balancer-controller" >&2
        exit 1
      fi
    fi

    # 5. Prometheus and Alertmanager, while the Prometheus operator still runs,
    # and before Karpenter's nodes, where it and they may be.
    # Each keeps a finalizer (monitoring.coreos.com/status-cleanup) that only
    # the operator removes. Deleting the app deletes the operator and them
    # together, so they would never go, nor would the app or root, and Argo CD
    # would then be uninstalled under them, leaving its namespace stuck
    # (TROUBLESHOOTING 33). The app's automated sync goes first, or self-heal
    # would put them back.
    if k get application/kube-prometheus-stack -n argocd >/dev/null 2>&1; then
      k patch application/kube-prometheus-stack -n argocd --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
      # kubectl delete --all is fine with none, but the CRDs may be gone.
      if k get crd prometheuses.monitoring.coreos.com >/dev/null 2>&1 &&
        ! k delete prometheuses.monitoring.coreos.com,alertmanagers.monitoring.coreos.com --all -A --timeout=5m; then
        echo "aws-down: Prometheus or Alertmanager did not go; see: kubectl --context ticketdrop-eks logs -n monitoring deploy/kube-prometheus-stack-operator" >&2
        exit 1
      fi
      if ! k delete application/kube-prometheus-stack -n argocd --timeout=5m; then
        echo "aws-down: the kube-prometheus-stack app did not go; see: kubectl --context ticketdrop-eks get application/kube-prometheus-stack -n argocd -o yaml" >&2
        exit 1
      fi
    fi

    # 6. Karpenter's nodes. Deleting karpenter-nodes deletes the NodePool and
    # EC2NodeClass; waiting for every NodeClaim to go means Karpenter has
    # terminated the instances and deleted the instance profile it made for
    # the node role, which would otherwise stop the node role's destroy.
    if k get application/karpenter-nodes -n argocd >/dev/null 2>&1; then
      k delete application/karpenter-nodes -n argocd --wait=false
      # kubectl wait fails on an empty list, so only when there is one.
      if [ -n "$(k get nodeclaims -o name)" ] &&
        ! k wait nodeclaims --all --for=delete --timeout=10m; then
        echo "aws-down: Karpenter's nodes did not go; see: kubectl --context ticketdrop-eks get nodeclaims" >&2
        exit 1
      fi
      k wait application/karpenter-nodes -n argocd --for=delete --timeout=5m
    fi
    tfb destroy -input=false -auto-approve "${color[@]}"
  else
    # The cluster is already gone, and everything in this state with it.
    while IFS= read -r r; do tfb state rm "${color[@]}" "$r" </dev/null; done < <(tfb state list)
  fi
fi

tf init -input=false "${color[@]}"

# CoreDNS's policy lives inside the cluster and goes with it. Dropped from
# state first, so the destroy never has to call the Kubernetes API, which
# answers only the address that was current at aws-up. Not `state list | grep
# -q`: grep leaves at the first match, and terraform's broken pipe then reads as
# "not there" (TROUBLESHOOTING 26).
coredns=$(tf state pull | jq '[.resources[]? | select(.type == "kubernetes_network_policy_v1" and .name == "coredns")] | length')
if [ "${coredns:-0}" -gt 0 ]; then
  tf state rm "${color[@]}" kubernetes_network_policy_v1.coredns
fi

# admin_cidr has no default, and a destroy does not use it.
tf destroy -input=false -auto-approve "${color[@]}" -var "admin_cidr=192.0.2.1/32"

# kubectl's entries for the cluster, so nothing is sent to a cluster that is gone.
kubectl config delete-context ticketdrop-eks >/dev/null 2>&1 || true
kubectl config delete-cluster "arn:aws:eks:${AWS_REGION:-us-east-1}:$account:cluster/$CLUSTER" >/dev/null 2>&1 || true
kubectl config delete-user "arn:aws:eks:${AWS_REGION:-us-east-1}:$account:cluster/$CLUSTER" >/dev/null 2>&1 || true

./scripts/orphan-check.sh
