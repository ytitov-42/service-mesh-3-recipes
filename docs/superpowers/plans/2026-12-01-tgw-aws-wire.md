# AWS TGW validate-and-wire (`07-tgw-aws.sh`) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add an optional AWS CloudShell script that validates CUDN is learned via Route Server (not as VPC CIDR) and idempotently wires TGW static + VPC return routes for remote CIDRs.

**Architecture:** Single bash script `07-tgw-aws.sh` following `02-aws-setup.sh` patterns (`lib/common.sh`, `--dry-run` / `--yes`, fail-closed). Discovers TGW from the ROSA VPC attachment when unique; takes optional `TGW_ID` / `REMOTE_CIDRS` from `config.env` or flags. Does not create TGWs or configure DX allow-lists.

**Tech Stack:** bash, AWS CLI v2 (`ec2` Transit Gateway + route-table APIs), existing `rosa-bgp-connector-operator-demo/scripts/lib/common.sh`.

**Spec:** `docs/superpowers/specs/2026-12-01-tgw-aws-wire-design.md`

## Global Constraints

- AWS-only: no DX allow-list, no TGW/attachment creation, no SG changes, no `oc`
- Never associate `CUDN_CIDR` as a VPC secondary CIDR; never disable Route Server propagation
- Wire by default; `--dry-run` previews only (matches `02`)
- Fail closed on wrong next-hop / missing CUDN in RTBs / ambiguous TGW
- Reuse `load_config`, `load_state`, `run`, `confirm`, `fail`, `ok`, `warn`, `info`, `step`, `refuse_overlap` / CIDR helpers from `lib/common.sh`
- Commit only when the user explicitly asks (user rule overrides plan commit steps — mark commits as optional)

## File map

| File | Responsibility |
|---|---|
| `rosa-bgp-connector-operator-demo/scripts/07-tgw-aws.sh` | New: validate + wire |
| `rosa-bgp-connector-operator-demo/scripts/config.env` | Add optional `TGW_ID`, `REMOTE_CIDRS` |
| `rosa-bgp-connector-operator-demo/scripts/README.md` | Document optional script in map |

---

### Task 1: Config + README stubs

**Files:**
- Modify: `rosa-bgp-connector-operator-demo/scripts/config.env`
- Modify: `rosa-bgp-connector-operator-demo/scripts/README.md`
- Create: `rosa-bgp-connector-operator-demo/scripts/07-tgw-aws.sh` (stub with `--help` only)

**Interfaces:**
- Produces: `TGW_ID` and `REMOTE_CIDRS` optional vars (empty defaults); README row for `07`

- [ ] **Step 1: Append optional TGW vars to `config.env`**

Add after the existing addressing / names block (end of file is fine):

```bash
# ---- optional Transit Gateway path (07-tgw-aws.sh) ---------------------------
TGW_ID=""                         # Optional; empty = auto-discover unique VPC attachment
REMOTE_CIDRS=""                   # Optional space/comma list of remote prefixes → TGW in VPC RTBs
```

- [ ] **Step 2: Document in README script map**

In `scripts/README.md`:

1. After the main path sentence, add: `Optional **07** wires AWS TGW static + VPC return routes (after 04).`
2. Insert a table row (after `04-verify.sh` is fine):

| **`07-tgw-aws.sh`** | AWS owner — **AWS CloudShell** | `aws` (TGW + RTBs) | Validate CUDN via RS; static TGW `CUDN→VPC`; optional remotes → TGW |

- [ ] **Step 3: Create stub `07-tgw-aws.sh`**

```bash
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

step "Stub OK — implement preflight next"
info "VPC=$VPC_ID RS=$RS_ID CUDN=$CUDN_CIDR TGW=${TGW_ID:-<auto>} remotes=${REMOTE_CIDRS:-<none>}"
```

Make executable: `chmod +x rosa-bgp-connector-operator-demo/scripts/07-tgw-aws.sh`

- [ ] **Step 4: Smoke `--help`**

Run: `rosa-bgp-connector-operator-demo/scripts/07-tgw-aws.sh --help`  
Expected: usage text, exit 0

- [ ] **Step 5: Optional commit** (only if user asked)

```bash
git add rosa-bgp-connector-operator-demo/scripts/config.env \
  rosa-bgp-connector-operator-demo/scripts/README.md \
  rosa-bgp-connector-operator-demo/scripts/07-tgw-aws.sh
git commit -m "$(cat <<'EOF'
Add TGW AWS script stub, config knobs, and README row.

EOF
)"
```

---

### Task 2: Preflight — refuse VPC CIDR + require CUDN via Route Server

**Files:**
- Modify: `rosa-bgp-connector-operator-demo/scripts/07-tgw-aws.sh`

**Interfaces:**
- Consumes: `VPC_ID`, `RS_ID`, `ROUTE_TABLES`, `CUDN_CIDR`, `REGION` from config/handback
- Produces: `RTBS` (space-separated route table IDs used for all later steps); exits non-zero if CUDN not ready for TGW

- [ ] **Step 1: Replace stub end with preflight block**

After `require_aws` / variable checks, implement:

```bash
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
```

- [ ] **Step 2: Syntax check**

Run: `bash -n rosa-bgp-connector-operator-demo/scripts/07-tgw-aws.sh`  
Expected: no output, exit 0

- [ ] **Step 3: Optional commit** (only if user asked)

```bash
git add rosa-bgp-connector-operator-demo/scripts/07-tgw-aws.sh
git commit -m "$(cat <<'EOF'
Validate CUDN via Route Server before any TGW wiring.

EOF
)"
```

---

### Task 3: Discover TGW + ROSA VPC attachment + TGW route table

**Files:**
- Modify: `rosa-bgp-connector-operator-demo/scripts/07-tgw-aws.sh`

**Interfaces:**
- Consumes: `VPC_ID`, `TGW_ID` (optional), `REGION`
- Produces: `TGW_ID`, `TGW_ATTACHMENT_ID`, `TGW_RTB_ID` for Task 4

- [ ] **Step 1: Add discovery step after preflight**

```bash
step "Discover Transit Gateway and VPC attachment"

# Attachments for this VPC (available only)
ATT_JSON=$(aws ec2 describe-transit-gateway-vpc-attachments --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=state,Values=available" \
  --query 'TransitGatewayVpcAttachments[].{A:TransitGatewayAttachmentId,T:TransitGatewayId,S:State}' \
  --output json)

ATT_COUNT=$(printf '%s' "$ATT_JSON" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))' 2>/dev/null \
  || printf '%s' "$ATT_JSON" | grep -c TransitGatewayAttachmentId || true)
# Prefer jq-free counting via aws query when python missing:
if ! command -v python3 >/dev/null 2>&1; then
  ATT_COUNT=$(aws ec2 describe-transit-gateway-vpc-attachments --region "$REGION" \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=state,Values=available" \
    --query 'length(TransitGatewayVpcAttachments)' --output text)
fi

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
```

Note for implementer: keep the `ATT_COUNT` path **jq/python-optional** — prefer the `length(...)` aws query only; delete the python branch if it adds fragility. Final code should use only:

```bash
ATT_COUNT=$(aws ec2 describe-transit-gateway-vpc-attachments --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=state,Values=available" \
  --query 'length(TransitGatewayVpcAttachments)' --output text)
```

- [ ] **Step 2: `bash -n` again**

Run: `bash -n rosa-bgp-connector-operator-demo/scripts/07-tgw-aws.sh`  
Expected: exit 0

- [ ] **Step 3: Optional commit** (only if user asked)

```bash
git add rosa-bgp-connector-operator-demo/scripts/07-tgw-aws.sh
git commit -m "$(cat <<'EOF'
Discover TGW attachment and route table for ROSA VPC.

EOF
)"
```

---

### Task 4: Wire TGW static + VPC remote routes (idempotent)

**Files:**
- Modify: `rosa-bgp-connector-operator-demo/scripts/07-tgw-aws.sh`

**Interfaces:**
- Consumes: `TGW_ID`, `TGW_ATTACHMENT_ID`, `TGW_RTB_ID`, `CUDN_CIDR`, `REMOTE_CIDRS`, `RTBS`, `DRY_RUN`, `run`, `confirm`
- Produces: mutated TGW RTB + VPC RTBs (unless dry-run); exit 0 only if post-check passes

- [ ] **Step 1: Add helpers + wire + post-check**

Append:

```bash
# ensure_tgw_static <cidr> <attachment> <tgw-rtb>
ensure_tgw_static() {
  local cidr="$1" att="$2" rtb="$3"
  local existing target
  existing=$(aws ec2 search-transit-gateway-routes --region "$REGION" \
    --transit-gateway-route-table-id "$rtb" \
    --filters "Name=type,Values=static" \
    --query "Routes[?DestinationCidrBlock=='${cidr}'] | [0]" --output json 2>/dev/null || echo null)
  # Fallback without relying on jq: describe via search with exact prefix filter if supported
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

  # Also catch blackhole / different state via type=static list
  info "creating TGW static $cidr → $att on $rtb"
  run aws ec2 create-transit-gateway-route --region "$REGION" \
    --destination-cidr-block "$cidr" \
    --transit-gateway-route-table-id "$rtb" \
    --transit-gateway-attachment-id "$att" >/dev/null
}

# ensure_vpc_route_to_tgw <cidr> <rtb> <tgw>
ensure_vpc_route_to_tgw() {
  local cidr="$1" rtb="$2" tgw="$3"
  local hop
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
    --transit-gateway-id "$tgw" >/dev/null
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

# CUDN still in VPC RTBs (must remain)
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
info "Next (out of scope for 07): if you need on-prem via DX, allow-list $CUDN_CIDR on the DX gateway, then verify reachability"
```

- [ ] **Step 2: Dry-run smoke (needs real AWS + handback; skip offline)**

If credentials + `state/handback.env` exist:

```bash
cd rosa-bgp-connector-operator-demo/scripts
./07-tgw-aws.sh --dry-run --yes
```

Expected: preflight + discovery output; `run` prints `[dry]` create lines; no mutations; exit 0 (post-check allows dry-run for missing TGW route).

If no AWS: `bash -n ./07-tgw-aws.sh` is the gate.

- [ ] **Step 3: Optional commit** (only if user asked)

```bash
git add rosa-bgp-connector-operator-demo/scripts/07-tgw-aws.sh \
  rosa-bgp-connector-operator-demo/scripts/config.env \
  rosa-bgp-connector-operator-demo/scripts/README.md
git commit -m "$(cat <<'EOF'
Wire TGW static CUDN and optional VPC remotes idempotently.

EOF
)"
```

---

## Plan self-review

| Spec requirement | Task |
|---|---|
| Refuse CUDN as VPC CIDR | Task 2 |
| Require CUDN in RTBs via RS | Task 2 |
| Discover TGW / attachment / TGW RTB | Task 3 |
| Static TGW CUDN → attachment | Task 4 |
| REMOTE_CIDRS → TGW in VPC RTBs | Task 4 |
| Empty remotes warn, still wire static | Task 4 |
| `--dry-run` / `--yes` / CLI overrides | Task 1 |
| Fail on wrong next hop | Task 4 |
| README + config knobs | Task 1 |
| No DX allow-list / TGW create | Global + out of scope in script header |

Placeholder scan: removed ambiguous python ATT_COUNT branch instruction — implementer must use aws `length(...)` only.  
Type consistency: `TGW_ID`, `TGW_ATTACHMENT_ID`, `TGW_RTB_ID`, `RTBS`, `REMOTE_CIDRS` names stable across tasks.
