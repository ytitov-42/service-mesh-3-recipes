#!/usr/bin/env bash
#
# ROLE: AWS account owner (aws cli, EC2 + TGW write)         RUN ORDER: optional after 04
# WHERE: AWS CloudShell (Region = config.env REGION).
#
# Validates that CUDN_CIDR is learned via Route Server into VPC route tables (never as a
# VPC CIDR), then wires: TGW static CUDN → ROSA VPC attachment; optional REMOTE_CIDRS → TGW
# in VPC route tables. Does not create a TGW/attachment and does not touch DX/Azure.
#
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'USAGE'
Usage: 07-tgw-aws.sh [options]

  Intended host: AWS CloudShell (Region = config.env REGION).
  Needs: config.env + state/handback.env from script 02. No oc required.

  --tgw-id ID          Transit Gateway ID (else unique VPC attachment, or TGW_ID in config)
  --remote-cidrs LIST  Space/comma CIDRs for VPC RTB → TGW (else REMOTE_CIDRS in config)
  --dry-run            Print what would change, change nothing
  --yes                Do not prompt
  -h, --help           This text
USAGE
}

TGW_ID_FLAG=""; REMOTE_CIDRS_FLAG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --tgw-id) [ $# -ge 2 ] || fail "--tgw-id needs a value"; TGW_ID_FLAG="$2"; shift 2 ;;
    --remote-cidrs) [ $# -ge 2 ] || fail "--remote-cidrs needs a value"; REMOTE_CIDRS_FLAG="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    --yes) ASSUME_YES=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "unknown argument: $1" ;;
  esac
done
DRY_RUN="${DRY_RUN:-false}"; ASSUME_YES="${ASSUME_YES:-false}"

load_config
# CLI overrides (empty flag means "use config")
[ -n "$TGW_ID_FLAG" ] && TGW_ID="$TGW_ID_FLAG"
if [ -n "$REMOTE_CIDRS_FLAG" ]; then
  REMOTE_CIDRS="$REMOTE_CIDRS_FLAG"
fi
# Normalize commas → spaces
REMOTE_CIDRS=$(printf '%s' "${REMOTE_CIDRS:-}" | tr ',' ' ' | xargs || true)
TGW_ID="${TGW_ID:-}"

load_state "$HANDBACK_FILE" "handback file from the AWS setup (script 02)"
command -v aws >/dev/null 2>&1 \
  || fail "aws CLI not found — run 07 in AWS CloudShell (not the OpenShift Web Terminal)"
require_aws

: "${VPC_ID:?handback.env missing VPC_ID — re-run 02}"
: "${RS_ID:?handback.env missing RS_ID — re-run 02}"
: "${REGION:?}"

step "Stub OK — implement preflight next"
info "VPC=$VPC_ID RS=$RS_ID CUDN=$CUDN_CIDR TGW=${TGW_ID:-<auto>} remotes=${REMOTE_CIDRS:-<none>}"
