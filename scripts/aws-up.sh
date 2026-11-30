#!/usr/bin/env bash
# Creates the cluster layer (terraform/live/cluster) and waits for Ready nodes.
# It bills by the hour from here until scripts/aws-down.sh.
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
kubectl --context ticketdrop-eks wait --for=condition=Ready nodes --all --timeout=5m
kubectl --context ticketdrop-eks get nodes -o wide
