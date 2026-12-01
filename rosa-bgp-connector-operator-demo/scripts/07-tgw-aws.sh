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

step "Preflight: CUDN must not be a VPC CIDR"

VPC_CIDRS=$(aws ec2 describe-vpcs --region "$REGION" --vpc-ids "$VPC_ID" \
  --query 'Vpcs[0].CidrBlockAssociationSet[].CidrBlock' --output text 2>/dev/null \
  | tr '\t' ' ')
[ -n "$VPC_CIDRS" ] || fail "could not read CIDR associations for $VPC_ID"
info "VPC associated CIDR(s): $VPC_CIDRS"
for c in $VPC_CIDRS; do
  refuse_overlap "$CUDN_CIDR" "$c" \
    "CUDN $CUDN_CIDR overlaps VPC CIDR $c — never associate CUDN as VPC CIDR; pick another CUDN_CIDR"
done
# Exact membership: CUDN equal to an associated block is also forbidden even if overlap helper is weird
for c in $VPC_CIDRS; do
  [ "$c" = "$CUDN_CIDR" ] && fail "CUDN $CUDN_CIDR is associated on the VPC — remove that association; TGW needs RS→ENI, not local"
done
ok "CUDN is not a VPC-associated CIDR"

step "Preflight: Route Server propagation + CUDN in VPC route tables"

RTBS="${ROUTE_TABLES:-}"
if [ -z "$(echo "$RTBS" | xargs)" ]; then
  RTBS=$(aws ec2 describe-route-tables --region "$REGION" \
    --filters "Name=vpc-id,Values=$VPC_ID" \
    --query 'RouteTables[].RouteTableId' --output text | tr '\t' ' ')
fi
[ -n "$(echo "$RTBS" | xargs)" ] || fail "no route tables found for $VPC_ID"
info "checking route tables: $RTBS"

PROP_OK=0
for RTB in $RTBS; do
  [ -z "$RTB" ] && continue
  en=$(aws ec2 get-route-server-propagations --region "$REGION" \
    --route-server-id "$RS_ID" \
    --query "RouteServerPropagations[?RouteTableId=='$RTB'] | length(@)" \
    --output text 2>/dev/null || echo 0)
  if [ "${en:-0}" -gt 0 ] 2>/dev/null; then
    PROP_OK=$((PROP_OK+1))
  else
    warn "no Route Server propagation for $RTB on $RS_ID"
  fi
done
[ "$PROP_OK" -gt 0 ] || fail "no Route Server propagation on checked tables — re-run 02-aws-setup.sh"

CUDN_IN=0
for RTB in $RTBS; do
  [ -z "$RTB" ] && continue
  if aws ec2 describe-route-tables --region "$REGION" --route-table-ids "$RTB" \
       --query "RouteTables[].Routes[?DestinationCidrBlock=='${CUDN_CIDR}']" \
       --output text 2>/dev/null | grep -q .; then
    CUDN_IN=$((CUDN_IN+1))
    # Show next hop for operator confidence (ENI / gateway fields)
    hop=$(aws ec2 describe-route-tables --region "$REGION" --route-table-ids "$RTB" \
      --query "RouteTables[0].Routes[?DestinationCidrBlock=='${CUDN_CIDR}'] | [0].[NetworkInterfaceId,GatewayId,Origin]" \
      --output text 2>/dev/null || true)
    info "$RTB has $CUDN_CIDR → $hop"
  fi
done
[ "$CUDN_IN" -gt 0 ] || fail_ref \
  "$CUDN_CIDR not present in VPC route tables — fix BGP/RS first (02/03/04); TGW cannot invent the overlay route" \
  "../rosa-bgp-vm-direct-reachability-runbook.md"
ok "CUDN present in $CUDN_IN route table(s) (Route Server path)"

step "Discover Transit Gateway and VPC attachment"

ATT_COUNT=$(aws ec2 describe-transit-gateway-vpc-attachments --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=state,Values=available" \
  --query 'length(TransitGatewayVpcAttachments)' --output text)

if [ -z "${TGW_ID}" ]; then
  case "${ATT_COUNT:-0}" in
    1)
      TGW_ID=$(aws ec2 describe-transit-gateway-vpc-attachments --region "$REGION" \
        --filters "Name=vpc-id,Values=$VPC_ID" "Name=state,Values=available" \
        --query 'TransitGatewayVpcAttachments[0].TransitGatewayId' --output text)
      ok "auto-discovered TGW $TGW_ID"
      ;;
    0) fail "no available TGW VPC attachment for $VPC_ID — create/attach a TGW first, or pass --tgw-id" ;;
    *)
      aws ec2 describe-transit-gateway-vpc-attachments --region "$REGION" \
        --filters "Name=vpc-id,Values=$VPC_ID" "Name=state,Values=available" \
        --query 'TransitGatewayVpcAttachments[].[TransitGatewayId,TransitGatewayAttachmentId,State]' \
        --output table || true
      fail "multiple TGW attachments for $VPC_ID — pass --tgw-id / set TGW_ID"
      ;;
  esac
else
  info "using TGW_ID=$TGW_ID"
fi

TGW_ATTACHMENT_ID=$(aws ec2 describe-transit-gateway-vpc-attachments --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=transit-gateway-id,Values=$TGW_ID" "Name=state,Values=available" \
  --query 'TransitGatewayVpcAttachments[0].TransitGatewayAttachmentId' --output text)
[ -n "$TGW_ATTACHMENT_ID" ] && [ "$TGW_ATTACHMENT_ID" != "None" ] \
  || fail "no available attachment for VPC $VPC_ID on $TGW_ID"
ok "VPC attachment: $TGW_ATTACHMENT_ID"

# Route table associated with this attachment
TGW_RTB_ID=$(aws ec2 describe-transit-gateway-attachments --region "$REGION" \
  --transit-gateway-attachment-ids "$TGW_ATTACHMENT_ID" \
  --query 'TransitGatewayAttachments[0].Association.TransitGatewayRouteTableId' --output text)
[ -n "$TGW_RTB_ID" ] && [ "$TGW_RTB_ID" != "None" ] \
  || fail "attachment $TGW_ATTACHMENT_ID has no associated TGW route table"
ok "TGW route table: $TGW_RTB_ID"

# ensure_tgw_static <cidr> <attachment> <tgw-rtb>
# Idempotent: exact-match lookup only. Wrong attachment fails closed (no replace).
ensure_tgw_static() {
  local cidr="$1" att="$2" rtb="$3"
  local target
  target=$(aws ec2 search-transit-gateway-routes --region "$REGION" \
    --transit-gateway-route-table-id "$rtb" \
    --filters "Name=route-search.exact-match,Values=${cidr}" \
    --query "Routes[0].TransitGatewayAttachments[0].TransitGatewayAttachmentId" \
    --output text 2>/dev/null || echo None)

  if [ -n "$target" ] && [ "$target" != "None" ] && [ "$target" != "null" ]; then
    if [ "$target" = "$att" ]; then
      ok "TGW static $cidr already → $att"
      return 0
    fi
    fail "TGW static $cidr exists → $target (wanted $att) — refusing to replace"
  fi

  info "creating TGW static $cidr → $att on $rtb"
  # No stdout redirect: run's [dry] line must stay visible.
  run aws ec2 create-transit-gateway-route --region "$REGION" \
    --destination-cidr-block "$cidr" \
    --transit-gateway-route-table-id "$rtb" \
    --transit-gateway-attachment-id "$att"
}

# ensure_vpc_route_to_tgw <cidr> <rtb> <tgw>
# Idempotent: matching TGW hop is a no-op; any other next hop fails closed.
ensure_vpc_route_to_tgw() {
  local cidr="$1" rtb="$2" tgw="$3"
  local hop other
  hop=$(aws ec2 describe-route-tables --region "$REGION" --route-table-ids "$rtb" \
    --query "RouteTables[0].Routes[?DestinationCidrBlock=='${cidr}'] | [0].TransitGatewayId" \
    --output text 2>/dev/null || echo None)
  if [ -n "$hop" ] && [ "$hop" != "None" ] && [ "$hop" != "null" ]; then
    if [ "$hop" = "$tgw" ]; then
      ok "VPC $rtb already has $cidr → $tgw"
      return 0
    fi
    fail "VPC $rtb has $cidr → $hop (wanted $tgw) — refusing to replace"
  fi
  # Route might exist with a different target type (igw/nat/eni)
  other=$(aws ec2 describe-route-tables --region "$REGION" --route-table-ids "$rtb" \
    --query "RouteTables[0].Routes[?DestinationCidrBlock=='${cidr}'] | length(@)" \
    --output text 2>/dev/null || echo 0)
  if [ "${other:-0}" -gt 0 ] 2>/dev/null; then
    fail "VPC $rtb already has $cidr with a non-TGW next hop — refusing to replace"
  fi
  info "creating VPC route $cidr → $tgw on $rtb"
  run aws ec2 create-route --region "$REGION" \
    --route-table-id "$rtb" \
    --destination-cidr-block "$cidr" \
    --transit-gateway-id "$tgw"
}

step "Wire TGW static: $CUDN_CIDR → $TGW_ATTACHMENT_ID"
confirm "Create/verify TGW static route $CUDN_CIDR → $TGW_ATTACHMENT_ID?" || fail "aborted"
ensure_tgw_static "$CUDN_CIDR" "$TGW_ATTACHMENT_ID" "$TGW_RTB_ID"

step "Wire VPC return routes (REMOTE_CIDRS → TGW)"
if [ -z "${REMOTE_CIDRS:-}" ]; then
  warn "REMOTE_CIDRS empty — skipping VPC→TGW return routes (TGW static for CUDN still applied)"
else
  confirm "Create/verify VPC routes for remotes [$REMOTE_CIDRS] → $TGW_ID?" || fail "aborted"
  for CIDR in $REMOTE_CIDRS; do
    [ -z "$CIDR" ] && continue
    for RTB in $RTBS; do
      [ -z "$RTB" ] && continue
      ensure_vpc_route_to_tgw "$CIDR" "$RTB" "$TGW_ID"
    done
  done
fi

step "Post-check"
FAILED=0
# TGW static present
tgw_hop=$(aws ec2 search-transit-gateway-routes --region "$REGION" \
  --transit-gateway-route-table-id "$TGW_RTB_ID" \
  --filters "Name=route-search.exact-match,Values=${CUDN_CIDR}" \
  --query "Routes[0].TransitGatewayAttachments[0].TransitGatewayAttachmentId" \
  --output text 2>/dev/null || echo None)
if [ "$tgw_hop" = "$TGW_ATTACHMENT_ID" ]; then
  ok "TGW route $CUDN_CIDR → $TGW_ATTACHMENT_ID"
else
  if [ "$DRY_RUN" = "true" ]; then
    warn "dry-run: TGW route not created (expected)"
  else
    warn "TGW route check failed (got $tgw_hop)"; FAILED=$((FAILED+1))
  fi
fi

# CUDN still in VPC RTBs (must remain). Does not associate CUDN or disable RS propagation.
CUDN_IN=0
for RTB in $RTBS; do
  [ -z "$RTB" ] && continue
  aws ec2 describe-route-tables --region "$REGION" --route-table-ids "$RTB" \
    --query "RouteTables[].Routes[?DestinationCidrBlock=='${CUDN_CIDR}']" \
    --output text 2>/dev/null | grep -q . && CUDN_IN=$((CUDN_IN+1)) || true
done
[ "$CUDN_IN" -gt 0 ] && ok "CUDN still in $CUDN_IN VPC RTB(s)" || { warn "CUDN missing from VPC RTBs"; FAILED=$((FAILED+1)); }

if [ -n "${REMOTE_CIDRS:-}" ] && [ "$DRY_RUN" != "true" ]; then
  for CIDR in $REMOTE_CIDRS; do
    [ -z "$CIDR" ] && continue
    found=0
    for RTB in $RTBS; do
      hop=$(aws ec2 describe-route-tables --region "$REGION" --route-table-ids "$RTB" \
        --query "RouteTables[0].Routes[?DestinationCidrBlock=='${CIDR}'].TransitGatewayId" \
        --output text 2>/dev/null || true)
      [ "$hop" = "$TGW_ID" ] && found=$((found+1))
    done
    [ "$found" -gt 0 ] && ok "remote $CIDR → TGW in $found table(s)" \
      || { warn "remote $CIDR not found → $TGW_ID"; FAILED=$((FAILED+1)); }
  done
fi

[ "$FAILED" -eq 0 ] || fail "post-check had $FAILED failure(s)"
ok "TGW AWS wiring looks good"
info "Next (out of scope for 07): DX allow-list $CUDN_CIDR, ExpressRoute/Azure routes, then ping the VM"
