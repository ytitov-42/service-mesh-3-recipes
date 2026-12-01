#!/usr/bin/env bash
#
# ROLE: either (read-only)          RUN ORDER: after 03/04, before cleanup
#
# Human-readable summary of the BGP / CUDN demo network: which OpenShift objects
# own which addresses, and how that maps to AWS (Route Server, VPC routes, test client).
# Changes nothing. Paste stdout into notes / email / Slack.
#
# OpenShift Web Terminal: needs oc. AWS section is included only when aws + handback.env work.
#
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib/diagnose-network.sh"

DIAGNOSE=false
usage() {
  cat <<'USAGE'
Usage: 06-report-network.sh [--diagnose] [-h|--help]

  Read-only network setup report (stdout only).
  --diagnose   also print VPC-vs-subnet and VM/BGP failure hints
  Needs: config.env. Optional: state/handback.env, oc login, aws credentials.
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --diagnose) DIAGNOSE=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "unknown argument: $1" ;;
  esac
done

load_config
[ -f "$HANDOFF_FILE" ] && . "$HANDOFF_FILE"
[ -f "$HANDBACK_FILE" ] && . "$HANDBACK_FILE"
# Preserve handback VM_IP before live oc reads may leave it empty.
HB_VM_IP="${VM_IP:-}"

MISS="<missing>"
HAVE_OC=false
oc whoami >/dev/null 2>&1 && HAVE_OC=true
HAVE_AWS=false
if command -v aws >/dev/null 2>&1 \
   && aws sts get-caller-identity --region "$REGION" >/dev/null 2>&1; then
  HAVE_AWS=true
fi

# row <width> <label> <value> [note]
row() {
  local w="$1" label="$2" value="$3" note="${4:-}"
  if [ -n "$note" ]; then
    printf "  %-${w}s  %s\n" "$label" "$value"
    printf "  %-${w}s  %s\n" "" "($note)"
  else
    printf "  %-${w}s  %s\n" "$label" "$value"
  fi
}

section() { printf '\n%s\n' "$1"; }

val_or_miss() {
  local v="${1:-}"
  if [ -n "$v" ] && [ "$v" != "None" ]; then printf '%s' "$v"; else printf '%s' "$MISS"; fi
}

GENERATED=$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date)
W=28

printf '%s\n' "=== BGP / CUDN network report ==="
printf 'Cluster: %s   Region: %s   Generated: %s\n' \
  "$(val_or_miss "${CLUSTER_NAME:-}")" \
  "$(val_or_miss "${REGION:-}")" \
  "$GENERATED"

# ---- 1. Address plan ---------------------------------------------------------
section "1. Address plan"

POD_CIDRS=""; SVC_CIDRS=""
if [ "$HAVE_OC" = "true" ]; then
  POD_CIDRS=$(oc get network.config/cluster -o jsonpath='{.spec.clusterNetwork[*].cidr}' 2>/dev/null || true)
  SVC_CIDRS=$(oc get network.config/cluster -o jsonpath='{.spec.serviceNetwork[*]}' 2>/dev/null || true)
fi
VPC_SHOW="${VPC_CIDRS:-${VPC_CIDR:-}}"

row "$W" "CUDN prefix" "$(val_or_miss "${CUDN_CIDR:-}")" "chosen in config.env (CUDN_CIDR)"
row "$W" "VPC CIDR(s)" "$(val_or_miss "$VPC_SHOW")" "from handback.env / AWS"
row "$W" "Pod CIDR(s)" "$(val_or_miss "$POD_CIDRS")" "network.config/cluster"
row "$W" "Service CIDR(s)" "$(val_or_miss "$SVC_CIDRS")" "network.config/cluster"
row "$W" "Amazon ASN" "$(val_or_miss "${AMAZON_ASN:-}")" "Route Server side"
row "$W" "Cluster ASN" "$(val_or_miss "${CLUSTER_ASN:-}")" "OpenShift / FRR side"

# ---- 2. OpenShift objects → addresses ----------------------------------------
section "2. OpenShift objects → addresses"

if [ "$HAVE_OC" != "true" ]; then
  row "$W" "oc" "$MISS" "not logged in — cluster section limited"
else
  BR_PHASE=$(oc get bgprouting "$BGPROUTING_NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)
  BR_SUBNETS=$(oc get bgprouting "$BGPROUTING_NAME" -o jsonpath='{.spec.network.subnets[*]}' 2>/dev/null || true)
  row "$W" "BGPRouting/$BGPROUTING_NAME" \
    "$(val_or_miss "${BR_PHASE:-}")" \
    "advertises $(val_or_miss "${BR_SUBNETS:-$CUDN_CIDR}")"

  CUDN_OBJ="cluster-udn-${CUDN_NAME}"
  if oc get clusteruserdefinednetwork "$CUDN_OBJ" >/dev/null 2>&1; then
    row "$W" "CUDN $CUDN_OBJ" "present" "owns the overlay subnet"
  else
    row "$W" "CUDN $CUDN_OBJ" "$MISS" "expected after BGPRouting Ready"
  fi

  if oc get ns "$DEMO_NAMESPACE" >/dev/null 2>&1; then
    PRIM=$(oc get ns "$DEMO_NAMESPACE" -o jsonpath='{.metadata.labels.k8s\.ovn\.org/primary-user-defined-network}' 2>/dev/null || true)
    CUDN_L=$(oc get ns "$DEMO_NAMESPACE" -o jsonpath='{.metadata.labels.cluster-udn}' 2>/dev/null || true)
    row "$W" "Namespace $DEMO_NAMESPACE" "present" \
      "labels: primary-UDN=$(val_or_miss "$PRIM") cluster-udn=$(val_or_miss "$CUDN_L")"
  else
    row "$W" "Namespace $DEMO_NAMESPACE" "$MISS" "create via script 03"
  fi

  VM_IP=$(oc get vmi "$VM_NAME" -n "$DEMO_NAMESPACE" \
    -o jsonpath='{.status.interfaces[0].ipAddress}' 2>/dev/null || true)
  VM_PHASE=$(oc get vmi "$VM_NAME" -n "$DEMO_NAMESPACE" \
    -o jsonpath='{.status.phase}' 2>/dev/null || true)
  if [ -n "$VM_IP" ] || [ -n "$VM_PHASE" ]; then
    row "$W" "VMI $VM_NAME" "$(val_or_miss "$VM_IP")" \
      "phase=$(val_or_miss "$VM_PHASE"); IP from VMI status"
  else
    row "$W" "VMI $VM_NAME" "$MISS" "no VMI — skipped VM or not deployed yet"
  fi

  IPAM_IPS=$(oc get ipamclaims -n "$DEMO_NAMESPACE" \
    -o jsonpath='{range .items[*]}{.metadata.name}={.status.ips[*]}{" "}{end}' 2>/dev/null || true)
  if [ -n "$IPAM_IPS" ]; then
    row "$W" "IPAMClaim" "$IPAM_IPS" "durable reservation for the VM"
  else
    row "$W" "IPAMClaim" "$MISS" "address not durable without a claim"
  fi

  SVC_N=$(oc get svc -n "$DEMO_NAMESPACE" --no-headers 2>/dev/null | wc -l | tr -d ' ')
  if [ "${SVC_N:-0}" = "0" ]; then
    row "$W" "Services in $DEMO_NAMESPACE" "none" "expected — nothing proxies for the VM"
  else
    row "$W" "Services in $DEMO_NAMESPACE" "$SVC_N present" "demo claims no Service / NAT in front"
  fi
fi

# ---- 3. BGP path -------------------------------------------------------------
section "3. BGP path (cluster → AWS)"

LABEL="${ROUTER_NODE_LABEL_KEY}=${ROUTER_NODE_LABEL_VALUE}"
if [ "$HAVE_OC" = "true" ]; then
  NODES=$(oc get nodes -l "$LABEL" \
    -o jsonpath='{range .items[*]}{.metadata.name}/{.spec.providerID}/{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}{end}' 2>/dev/null || true)
  if [ -n "$NODES" ]; then
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      node="${line%%/*}"
      rest="${line#*/}"
      provider="${rest%%/*}"
      zone="${rest#*/}"
      iid="${provider##*/}"
      row "$W" "Router node" "$node" "instance=$iid  zone=$zone"
    done <<< "$NODES"
  else
    row "$W" "Router nodes" "$MISS" "label $LABEL not found"
  fi

  BCC_PLAT=$(oc get bgpcloudconfiguration cluster -o jsonpath='{.spec.platform}' 2>/dev/null || true)
  BCC_RS=$(oc get bgpcloudconfiguration cluster -o jsonpath='{.spec.aws.routeServerIDs[*]}' 2>/dev/null || true)
  BCC_REG=$(oc get bgpcloudconfiguration cluster -o jsonpath='{.spec.aws.region}' 2>/dev/null || true)
  if oc get bgpcloudconfiguration cluster >/dev/null 2>&1; then
    row "$W" "BGPCloudConfiguration" "platform=$(val_or_miss "$BCC_PLAT")" \
      "routeServerIDs=$(val_or_miss "${BCC_RS:-$RS_ID}")  region=$(val_or_miss "${BCC_REG:-$REGION}")"
    row "$W" "IAM role (handback)" "$(val_or_miss "${ROLE_ARN:-}")" "injected as ROLEARN on the operator"
  else
    row "$W" "BGPCloudConfiguration" "$MISS" "apply via script 03"
  fi

  TOTAL=$(oc get bgpsessionstates -A --no-headers 2>/dev/null | wc -l | tr -d ' ')
  UP=$(oc get bgpsessionstates -A --no-headers 2>/dev/null | grep -ci established || true)
  row "$W" "BGP sessions" "${UP:-0}/${TOTAL:-0} Established" "peer on worker ↔ Route Server endpoint"

  # Compact peer list if any
  if [ "${TOTAL:-0}" -gt 0 ] 2>/dev/null; then
    oc get bgpsessionstates -A \
      -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}={.status.status}{"\n"}{end}' 2>/dev/null \
      | while IFS= read -r s; do
          [ -z "$s" ] && continue
          row "$W" "  session" "$s"
        done
  fi
else
  row "$W" "Router nodes" "$(val_or_miss "${INSTANCE_IDS:-}")" "from handoff/handback (no oc)"
  row "$W" "Route Server (handback)" "$(val_or_miss "${RS_ID:-}")"
  row "$W" "IAM role (handback)" "$(val_or_miss "${ROLE_ARN:-}")"
fi

# ---- 4. Outside OpenShift (AWS) ---------------------------------------------
section "4. Outside OpenShift (AWS)"

if [ "$HAVE_AWS" = "true" ] && [ -n "${RS_ID:-}" ]; then
  row "$W" "Route Server" "$RS_ID" "region=$REGION vpc=$(val_or_miss "${VPC_ID:-}")"

  EP_LINES=$(aws ec2 describe-route-server-endpoints --region "$REGION" \
    --query "RouteServerEndpoints[?RouteServerId=='${RS_ID}' && State!='deleted'].[RouteServerEndpointId,SubnetId,EniAddress,State]" \
    --output text 2>/dev/null || true)
  if [ -n "$EP_LINES" ]; then
    while read -r eid subnet eni state; do
      [ -z "${eid:-}" ] && continue
      row "$W" "  endpoint" "$eid" "subnet=$subnet  eni=$eni  state=$state"
    done <<< "$EP_LINES"
  else
    row "$W" "Endpoints" "$MISS" "none available — check script 02"
  fi

  FOUND_RTBS=""
  FOUND=0
  if [ -n "${VPC_ID:-}" ]; then
    FOUND_RTBS=$(aws ec2 describe-route-tables --region "$REGION" \
      --filters "Name=vpc-id,Values=$VPC_ID" \
      --query "RouteTables[?Routes[?DestinationCidrBlock=='${CUDN_CIDR}']].RouteTableId" \
      --output text 2>/dev/null | tr '\t' ' ' || true)
    FOUND=$(printf '%s' "$FOUND_RTBS" | wc -w | tr -d ' ')
  fi
  if [ "${FOUND:-0}" -gt 0 ] 2>/dev/null; then
    row "$W" "CUDN in route tables" "$FOUND table(s)" "$FOUND_RTBS → $CUDN_CIDR"
  else
    row "$W" "CUDN in route tables" "$MISS" "$CUDN_CIDR not found as DestinationCidrBlock"
  fi

  if [ -n "${TEST_CLIENT_ID:-}" ]; then
    row "$W" "Test client" "$TEST_CLIENT_ID" "IP=$(val_or_miss "${TEST_CLIENT_IP:-}")"
  else
    row "$W" "Test client" "$MISS" "optional — 02 --with-test-client"
  fi
elif [ "$HAVE_AWS" = "true" ]; then
  row "$W" "Route Server" "$MISS" "no RS_ID in handback.env — re-run 02 or load handback"
else
  row "$W" "AWS" "$MISS" "no usable aws credentials — paste console Route table screenshot if needed"
  row "$W" "Route Server (handback)" "$(val_or_miss "${RS_ID:-}")"
  row "$W" "Test client (handback)" "$(val_or_miss "${TEST_CLIENT_ID:-}") @ $(val_or_miss "${TEST_CLIENT_IP:-}")"
fi

# ---- 5. How to reach the VM --------------------------------------------------
section "5. How to reach the VM"

REACH_IP="${VM_IP:-${HB_VM_IP:-}}"
[ -z "$REACH_IP" ] && REACH_IP="$MISS"

printf '  From the VPC test client (%s):\n' "$(val_or_miss "${TEST_CLIENT_IP:-}")"
printf '    ping -c4 %s\n' "$REACH_IP"
printf '    curl http://%s/\n' "$REACH_IP"
printf '  No Service / LoadBalancer / NAT in front of the VM.\n'
printf '  Still manual for on-prem: TGW static route + DX allowed prefix for %s\n' \
  "$(val_or_miss "${CUDN_CIDR:-}")"

printf '\n---\n'
printf 'Pass/fail checks: ./04-verify.sh\n'
printf 'With extras:      ./04-verify.sh --diagnose\n'
printf 'Live ping/curl:   ./05-demo-reachability.sh --yes\n'
printf '\n'

if [ "$DIAGNOSE" = "true" ]; then
  print_network_diagnostics
fi
