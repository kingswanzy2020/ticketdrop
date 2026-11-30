#!/usr/bin/env bash
# Destroys the cluster layer (terraform/live/cluster), then runs the orphan
# check. Never touches live/foundation or the state bucket.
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

color=()
[ -t 1 ] || color=(-no-color)

if ! account=$(aws sts get-caller-identity --query Account --output text); then
  echo "aws-down: no AWS session; run: aws sso login" >&2
  exit 2
fi

# Phase 5: delete the Argo CD applications here first, and wait for them to
# go, so the controllers remove the load balancers and DNS records they made.
# Terraform never knew about those.

tf init -input=false "${color[@]}"

# CoreDNS's policy lives inside the cluster and goes with it. Dropped from
# state first, so the destroy never has to call the Kubernetes API, which
# answers only the address that was current at aws-up.
if tf state list | grep -qx 'kubernetes_network_policy_v1.coredns'; then
  tf state rm "${color[@]}" kubernetes_network_policy_v1.coredns
fi

# admin_cidr has no default, and a destroy does not use it.
tf destroy -input=false -auto-approve "${color[@]}" -var "admin_cidr=192.0.2.1/32"

# kubectl's entries for the cluster, so nothing is sent to a cluster that is gone.
kubectl config delete-context ticketdrop-eks >/dev/null 2>&1 || true
kubectl config delete-cluster "arn:aws:eks:${AWS_REGION:-us-east-1}:$account:cluster/$CLUSTER" >/dev/null 2>&1 || true
kubectl config delete-user "arn:aws:eks:${AWS_REGION:-us-east-1}:$account:cluster/$CLUSTER" >/dev/null 2>&1 || true

./scripts/orphan-check.sh
