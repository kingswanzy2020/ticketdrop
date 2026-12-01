#!/usr/bin/env bash
# Creates the cluster layer (terraform/live/cluster), waits for Ready nodes,
# then installs Argo CD and its root app (terraform/live/gitops-bootstrap) and
# waits for the app to be Synced and Healthy. It bills by the hour from here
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

# An expired SSO session fails here, in a second, not minutes into an apply.
if ! aws sts get-caller-identity --query Arn --output text >/dev/null; then
  echo "aws-up: no AWS session; run: aws sso login" >&2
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

# On failure, what Argo CD says is wrong: usually the repo or the path.
if ! k wait application/root -n argocd --for=jsonpath='{.status.sync.status}'=Synced --timeout=5m ||
  ! k wait application/root -n argocd --for=jsonpath='{.status.health.status}'=Healthy --timeout=5m; then
  k get application/root -n argocd -o jsonpath='{range .status.conditions[*]}{.type}: {.message}{"\n"}{end}' >&2
  exit 1
fi
k get applications -n argocd
