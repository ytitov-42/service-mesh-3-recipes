#!/usr/bin/env bash
#
# ROLE: AWS account owner (aws cli, EC2 + TGW write)         RUN ORDER: optional after 04
# WHERE: AWS CloudShell (Region = config.env REGION).
#
# Validates that CUDN_CIDR is learned via Route Server into VPC route tables (never as a
# VPC CIDR), then wires: TGW static CUDN → ROSA VPC attachment; optional REMOTE_CIDRS → TGW
# in VPC route tables. Does not create a TGW/attachment. AWS-only (no DX gateway allow-list).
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

# aws_capture <aws-args...>
# Stdout → AWS_CAPTURE_OUT. Stderr → AWS_CAPTURE_ERR. Returns the aws status.
# Call from `if` so a nonzero status does not trip `set -e` before the caller fails closed.
aws_capture() {
  local err
  err=$(mktemp)
  if AWS_CAPTURE_OUT=$(aws "$@" 2>"$err"); then
    AWS_CAPTURE_RC=0
  else
    AWS_CAPTURE_RC=$?
  fi
  AWS_CAPTURE_ERR=$(tr '\n' ' ' <"$err" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  rm -f "$err"
  return "$AWS_CAPTURE_RC"
}

# tgw_exact_route <cidr> <tgw-rtb>
# Sets TGW_ROUTE_KIND=absent|present, TGW_ROUTE_STATE, TGW_ROUTE_ATT.
# Search errors fail the script. Empty attachment is present-with-no-attachment, not absent.
tgw_exact_route() {
  local cidr="$1" rtb="$2" line dest state att
  local -a rows=()
  if ! aws_capture ec2 search-transit-gateway-routes --region "$REGION" \
      --transit-gateway-route-table-id "$rtb" \
      --filters "Name=route-search.exact-match,Values=${cidr}" \
      --query 'Routes[].[DestinationCidrBlock,State,TransitGatewayAttachments[0].TransitGatewayAttachmentId]' \
      --output text; then
    fail "search-transit-gateway-routes failed for $cidr on $rtb — not creating${AWS_CAPTURE_ERR:+ ($AWS_CAPTURE_ERR)}"
  fi
  while IFS= read -r line; do
    case "$line" in
      *[![:space:]]*) rows+=("$line") ;;
    esac
  done <<< "$AWS_CAPTURE_OUT"
  # A null projection is "no row". A route row always carries a destination.
  if [ "${#rows[@]}" -eq 0 ] || { [ "${#rows[@]}" -eq 1 ] && [ "${rows[0]}" = "None" ]; }; then
    TGW_ROUTE_KIND=absent
    TGW_ROUTE_STATE=
    TGW_ROUTE_ATT=
    return 0
  fi
  if [ "${#rows[@]}" -ne 1 ]; then
    fail "search-transit-gateway-routes returned ${#rows[@]} exact matches for $cidr on $rtb — refusing to create"
  fi
  read -r dest state att <<< "${rows[0]}"
  case "$dest" in None|null) dest="" ;; esac
  case "$state" in None|null) state="" ;; esac
  case "$att" in None|null) att="" ;; esac
  if [ "$dest" != "$cidr" ]; then
    fail "exact-match search for $cidr on $rtb returned destination '${dest:-empty}' — refusing to create"
  fi
  TGW_ROUTE_KIND=present
  TGW_ROUTE_STATE=$state
  TGW_ROUTE_ATT=$att
}

# 0 when the last tgw_exact_route hit is active|pending on attachment $1.
tgw_exact_is_wanted() {
  local want="$1" st
  [ "${TGW_ROUTE_KIND:-}" = "present" ] || return 1
  st=$(printf '%s' "${TGW_ROUTE_STATE:-}" | tr '[:upper:]' '[:lower:]')
  case "$st" in
    active|pending) ;;
    *) return 1 ;;
  esac
  [ -n "${TGW_ROUTE_ATT:-}" ] && [ "$TGW_ROUTE_ATT" = "$want" ]
}

# ensure_tgw_static <cidr> <attachment> <tgw-rtb>
# Absent prefix → create. active|pending on the wanted attachment → no-op.
# Blackhole, other/empty attachment, or any other state → fail, do not create.
ensure_tgw_static() {
  local cidr="$1" att="$2" rtb="$3"
  tgw_exact_route "$cidr" "$rtb"
  if [ "$TGW_ROUTE_KIND" = "absent" ]; then
    info "creating TGW static $cidr → $att on $rtb"
    # No stdout redirect: run's [dry] line must stay visible.
    run aws ec2 create-transit-gateway-route --region "$REGION" \
      --destination-cidr-block "$cidr" \
      --transit-gateway-route-table-id "$rtb" \
      --transit-gateway-attachment-id "$att"
    return 0
  fi
  if tgw_exact_is_wanted "$att"; then
    ok "TGW static $cidr already → $att"
    return 0
  fi
  fail "TGW exact-match $cidr on $rtb is state=${TGW_ROUTE_STATE:-empty} attachment=${TGW_ROUTE_ATT:-empty} (wanted $att active or pending) — refusing to create"
}

# ensure_vpc_route_to_tgw <cidr> <rtb> <tgw>
# describe-route-tables errors fail closed (never "no route").
# Matching TGW hop → no-op. Any other same-CIDR route → fail, do not create.
ensure_vpc_route_to_tgw() {
  local cidr="$1" rtb="$2" tgw="$3"
  local line dest hop saw
  if ! aws_capture ec2 describe-route-tables --region "$REGION" --route-table-ids "$rtb" \
      --query "RouteTables[0].Routes[?DestinationCidrBlock=='${cidr}'].[DestinationCidrBlock,TransitGatewayId]" \
      --output text; then
    fail "describe-route-tables failed for $rtb — refusing to create $cidr${AWS_CAPTURE_ERR:+ ($AWS_CAPTURE_ERR)}"
  fi
  case "$(printf '%s' "$AWS_CAPTURE_OUT" | tr -d '[:space:]')" in
    None|null)
      fail "describe-route-tables returned no route table for $rtb — refusing to create $cidr"
      ;;
  esac
  saw=0
  while IFS= read -r line; do
    case "$line" in
      *[![:space:]]*) ;;
      *) continue ;;
    esac
    saw=1
    read -r dest hop <<< "$line"
    case "$hop" in None|null) hop="" ;; esac
    if [ "$dest" != "$cidr" ]; then
      fail "describe-route-tables for $rtb returned destination '${dest:-empty}' while checking $cidr — refusing to create"
    fi
    if [ "$hop" = "$tgw" ]; then
      continue
    fi
    if [ -n "$hop" ]; then
      fail "VPC $rtb has $cidr → $hop (wanted $tgw) — refusing to replace"
    fi
    fail "VPC $rtb already has $cidr with a non-TGW next hop — refusing to replace"
  done <<< "$AWS_CAPTURE_OUT"
  if [ "$saw" -eq 1 ]; then
    ok "VPC $rtb already has $cidr → $tgw"
    return 0
  fi
  info "creating VPC route $cidr → $tgw on $rtb"
  run aws ec2 create-route --region "$REGION" \
    --route-table-id "$rtb" \
    --destination-cidr-block "$cidr" \
    --transit-gateway-id "$tgw"
}

# Every RTB in RTBS must carry each remote CIDR to TGW_ID. One miss fails that CIDR.
postcheck_remote_routes() {
  local cidr rtb line tok missing checked tokens bad got
  for cidr in $REMOTE_CIDRS; do
    [ -z "$cidr" ] && continue
    missing=0
    checked=0
    for rtb in $RTBS; do
      [ -z "$rtb" ] && continue
      checked=$((checked + 1))
      if ! aws_capture ec2 describe-route-tables --region "$REGION" --route-table-ids "$rtb" \
          --query "RouteTables[0].Routes[?DestinationCidrBlock=='${cidr}'].TransitGatewayId" \
          --output text; then
        warn "describe-route-tables failed for $rtb while checking $cidr${AWS_CAPTURE_ERR:+ ($AWS_CAPTURE_ERR)}"
        missing=$((missing + 1))
        continue
      fi
      tokens=0
      bad=0
      while IFS= read -r line; do
        case "$line" in
          *[![:space:]]*) ;;
          *) continue ;;
        esac
        for tok in $line; do
          tokens=$((tokens + 1))
          [ "$tok" = "$TGW_ID" ] || bad=1
        done
      done <<< "$AWS_CAPTURE_OUT"
      if [ "$tokens" -ge 1 ] && [ "$bad" -eq 0 ]; then
        continue
      fi
      got=$(printf '%s' "$AWS_CAPTURE_OUT" | tr '\t\n' ' ' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
      warn "remote $cidr on $rtb → ${got:-empty} (wanted $TGW_ID)"
      missing=$((missing + 1))
    done
    if [ "$checked" -gt 0 ] && [ "$missing" -eq 0 ]; then
      ok "remote $cidr → $TGW_ID in all $checked table(s)"
    else
      [ "$checked" -eq 0 ] && warn "remote $cidr: no route tables in RTBS"
      FAILED=$((FAILED + 1))
    fi
  done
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
# Dry-run may excuse a missing TGW route only when that prefix is truly absent.
# Blackhole, wrong/empty attachment, other state, or a search error still fails.
tgw_exact_route "$CUDN_CIDR" "$TGW_RTB_ID"
if tgw_exact_is_wanted "$TGW_ATTACHMENT_ID"; then
  ok "TGW route $CUDN_CIDR → $TGW_ATTACHMENT_ID"
elif [ "$TGW_ROUTE_KIND" = "absent" ] && [ "$DRY_RUN" = "true" ]; then
  warn "dry-run: TGW route not created (expected)"
elif [ "$TGW_ROUTE_KIND" = "absent" ]; then
  warn "TGW route $CUDN_CIDR absent on $TGW_RTB_ID"
  FAILED=$((FAILED+1))
else
  warn "TGW route check failed (state=${TGW_ROUTE_STATE:-empty} attachment=${TGW_ROUTE_ATT:-empty}, wanted $TGW_ATTACHMENT_ID)"
  FAILED=$((FAILED+1))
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
  postcheck_remote_routes
fi

[ "$FAILED" -eq 0 ] || fail "post-check had $FAILED failure(s)"
ok "TGW AWS wiring looks good"
info "Next (out of scope for 07): if you need on-prem via DX, allow-list $CUDN_CIDR on the DX gateway, then verify reachability"
