#!/usr/bin/env bash
# Creates the cluster layer (terraform/live/cluster), waits for Ready nodes,
# then installs Argo CD and its root app (terraform/live/gitops-bootstrap) and
# waits for every app to be Synced and Healthy. It bills by the hour from here
# until scripts/aws-down.sh.
#
#   scripts/aws-up.sh     # or: make aws-up; CLUSTER, default ticketdrop
#
# The EKS API answers only this machine's current public address, looked up
# here. If the address changes while the cluster is up, run this again: the
# apply then changes only that.
set -euo pipefail
cd "$(dirname "$0")/.."

export AWS_PAGER=""
CLUSTER=${CLUSTER:-ticketdrop}
tf() { terraform -chdir=terraform/live/cluster "$@"; }
tfb() { terraform -chdir=terraform/live/gitops-bootstrap "$@"; }
k() { kubectl --context ticketdrop-eks "$@"; }

# Colour codes only on a terminal, so a saved capture stays plain text.
color=()
[ -t 1 ] || color=(-no-color)

# Only the SSO role has an access entry (cluster/eks.tf). As anyone else, the
# AWS side applies and the cluster's API answers Unauthorized, which leaves
# CoreDNS without its policy (TROUBLESHOOTING 27). So the profile is the
# default, and the identity is checked. An expired SSO session also fails
# here, in a second, not minutes into an apply.
export AWS_PROFILE=${AWS_PROFILE:-ticketdrop}
if ! arn=$(aws sts get-caller-identity --query Arn --output text); then
  echo "aws-up: no AWS session; run: aws sso login --profile $AWS_PROFILE" >&2
  exit 2
fi
if [[ $arn != *:assumed-role/AWSReservedSSO_AdministratorAccess_* ]]; then
  echo "aws-up: running as ${arn##*:}, which the cluster does not let in." >&2
  echo "aws-up: use the SSO role: unset AWS_PROFILE, or set it to ticketdrop." >&2
  exit 2
fi

# foundation comes first. The cluster layer reads nothing from it, so without
# it the apply works and the failure comes later: Karpenter's first Spot node
# never launches. This checks for the Spot role, which CI's apply-foundation
# makes (DECISIONS 81).
if ! err=$(aws iam get-role --role-name AWSServiceRoleForEC2Spot 2>&1 >/dev/null); then
  echo "aws-up: the Spot service-linked role is missing. Merge the app repo PR that" >&2
  echo "changed terraform/live/foundation and let apply-foundation finish first." >&2
  echo "$err" >&2
  exit 2
fi

ip=$(curl -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]')
if ! [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
  echo "aws-up: could not look up this machine's public address" >&2
  exit 2
fi

tf init -input=false "${color[@]}"
# No prompt: piped through a filter, its question can sit unseen
# (TROUBLESHOOTING 22). The plan is printed above the apply.
tf apply -input=false -auto-approve "${color[@]}" -var "admin_cidr=$ip/32"

aws eks update-kubeconfig --name "$CLUSTER" --alias ticketdrop-eks
k wait --for=condition=Ready nodes --all --timeout=5m
k get nodes -o wide

# Argo CD, then the root app, which reads the GitOps repo's main. From here on
# what the cluster runs is decided there, not in this repo.
tfb init -input=false "${color[@]}"
tfb apply -input=false -auto-approve "${color[@]}"

# root is Synced once it has made every Application in bootstrap/, which it
# does a wave at a time, each after the one before is Healthy. Then each app
# must be Synced and Healthy itself. On failure, what Argo CD says about each
# app that is not.
if ! k wait application/root -n argocd --for=jsonpath='{.status.sync.status}'=Synced --timeout=15m ||
  ! k wait applications --all -n argocd --for=jsonpath='{.status.sync.status}'=Synced --timeout=5m ||
  ! k wait applications --all -n argocd --for=jsonpath='{.status.health.status}'=Healthy --timeout=10m; then
  k get applications -n argocd -o json | jq -r '.items[]
    | select(.status.sync.status != "Synced" or .status.health.status != "Healthy")
    | "\(.metadata.name): \(.status.sync.status) and \(.status.health.status)",
      (.status.health.message // empty | "  health: \(.)"),
      (.status.conditions[]? | "  \(.type): \(.message)"),
      (.status.operationState.message // empty | "  last sync: \(.)")' >&2
  exit 1
fi
# By sync wave; root has none and comes first.
k get applications -n argocd --sort-by='.metadata.annotations.argocd\.argoproj\.io/sync-wave'
