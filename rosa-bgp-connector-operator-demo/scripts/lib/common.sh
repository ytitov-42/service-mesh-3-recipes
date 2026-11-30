#!/usr/bin/env bash
# Shared helpers. Sourced by every script; not executable on its own.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[1]}")" && pwd)"
STATE_DIR="${STATE_DIR:-$SCRIPT_DIR/state}"
HANDOFF_FILE="$STATE_DIR/handoff.env"     # cluster admin -> AWS owner
HANDBACK_FILE="$STATE_DIR/handback.env"   # AWS owner -> cluster admin

mkdir -p "$STATE_DIR"

# How long the scripts wait for slow things (CSV install, BGP convergence, endpoints).
# Defaults are generous because a real cluster is slow; override to fail fast when testing:
#   WAIT_ATTEMPTS=3 WAIT_INTERVAL=1 ./03-cluster-deploy.sh
WAIT_ATTEMPTS="${WAIT_ATTEMPTS:-60}"
WAIT_INTERVAL="${WAIT_INTERVAL:-15}"

# ---- output ------------------------------------------------------------------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RST=$'\033[0m'; C_RED=$'\033[31m'; C_GRN=$'\033[32m'
  C_YEL=$'\033[33m'; C_BLU=$'\033[34m'; C_BLD=$'\033[1m'
else
  C_RST=""; C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BLD=""
fi

step()  { printf '\n%s==>%s %s%s%s\n' "$C_BLU" "$C_RST" "$C_BLD" "$*" "$C_RST"; }
info()  { printf '    %s\n' "$*"; }
ok()    { printf '    %s[ ok ]%s %s\n' "$C_GRN" "$C_RST" "$*"; }
warn()  { printf '    %s[warn]%s %s\n' "$C_YEL" "$C_RST" "$*" >&2; }
fail()  { printf '\n%s[FAIL]%s %s\n' "$C_RED" "$C_RST" "$*" >&2; exit 1; }

# fail with a pointer back to the runbook
fail_ref() { printf '\n%s[FAIL]%s %s\n    See runbook: %s\n' "$C_RED" "$C_RST" "$1" "$2" >&2; exit 1; }

confirm() {
  [ "${ASSUME_YES:-false}" = "true" ] && return 0
  local reply
  printf '\n%s%s%s [y/N] ' "$C_BLD" "$1" "$C_RST"
  read -r reply
  case "$reply" in [yY]|[yY][eE][sS]) return 0 ;; *) return 1 ;; esac
}

run() {
  if [ "${DRY_RUN:-false}" = "true" ]; then
    printf '    %s[dry]%s %s\n' "$C_YEL" "$C_RST" "$*"
    return 0
  fi
  "$@"
}

require_cmd() {
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || fail "required command not found: $c"
  done
}

# ---- config / state ----------------------------------------------------------
load_config() {
  local f="$SCRIPT_DIR/config.env"
  [ -f "$f" ] || fail "config.env not found next to the scripts ($f)"
  # shellcheck disable=SC1090
  . "$f"
  : "${CLUSTER_NAME:?set in config.env}"
  : "${REGION:?set in config.env}"
  : "${CUDN_CIDR:?set in config.env}"
  [ "$AMAZON_ASN" != "$CLUSTER_ASN" ] || \
    fail "AMAZON_ASN and CLUSTER_ASN must differ, otherwise the session is not eBGP"
}

load_state() {   # load_state <file> <human description>
  [ -f "$1" ] || fail "missing $2: $1
    The other role has not run their script yet, or did not send you the file."
  # shellcheck disable=SC1090
  . "$1"
}

save_var() {     # save_var <file> <NAME> <value>
  local f="$1" k="$2" v="$3"
  touch "$f"
  grep -v "^${k}=" "$f" > "$f.tmp" 2>/dev/null || true
  mv "$f.tmp" "$f"
  printf '%s=%q\n' "$k" "$v" >> "$f"
}

# ---- networking helpers ------------------------------------------------------
# IPv4 dotted-quad → unsigned integer (bash-arithmetic safe).
_ipv4_to_uint() {
  local IFS=.
  # shellcheck disable=SC2086
  set -- $1
  [ $# -eq 4 ] || return 1
  printf '%u' $(( 10#$1 * 16777216 + 10#$2 * 65536 + 10#$3 * 256 + 10#$4 ))
}

# returns 0 (true) when the two CIDRs overlap, 1 when not, 2 when check impossible
cidr_overlap() {
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$1" "$2" <<'PY'
import ipaddress, sys
try:
    a = ipaddress.ip_network(sys.argv[1], strict=False)
    b = ipaddress.ip_network(sys.argv[2], strict=False)
except ValueError as e:
    print(f"could not parse CIDR: {e}", file=sys.stderr)
    sys.exit(2)
sys.exit(0 if a.overlaps(b) else 1)
PY
    return $?
  fi

  # IPv4-only fallback (OpenShift Web Terminal often has no python3).
  local a_ip a_pfx b_ip b_pfx a_int b_int a_mask b_mask a_net b_net
  case "$1" in */*) a_ip="${1%/*}"; a_pfx="${1#*/}" ;; *) return 2 ;; esac
  case "$2" in */*) b_ip="${2%/*}"; b_pfx="${2#*/}" ;; *) return 2 ;; esac
  [[ "$a_ip" == *:* || "$b_ip" == *:* ]] && return 2
  [[ "$a_pfx" =~ ^[0-9]+$ && "$b_pfx" =~ ^[0-9]+$ ]] || return 2
  [ "$a_pfx" -le 32 ] && [ "$b_pfx" -le 32 ] || return 2
  a_int=$(_ipv4_to_uint "$a_ip") || return 2
  b_int=$(_ipv4_to_uint "$b_ip") || return 2
  if [ "$a_pfx" -eq 0 ]; then a_mask=0; else a_mask=$(( (0xFFFFFFFF << (32 - a_pfx)) & 0xFFFFFFFF )); fi
  if [ "$b_pfx" -eq 0 ]; then b_mask=0; else b_mask=$(( (0xFFFFFFFF << (32 - b_pfx)) & 0xFFFFFFFF )); fi
  a_net=$(( a_int & a_mask ))
  b_net=$(( b_int & b_mask ))
  # Overlap if each network address lies in the other network.
  if [ $(( a_net & b_mask )) -eq "$b_net" ] || [ $(( b_net & a_mask )) -eq "$a_net" ]; then
    return 0
  fi
  return 1
}

# Abort when <cudn> overlaps <other>, or when the check cannot run.
# refuse_overlap <cudn> <other> <concise-reason>
refuse_overlap() {
  local cudn="$1" other="$2" reason="$3" rc
  set +e
  cidr_overlap "$cudn" "$other"
  rc=$?
  set -e
  case "$rc" in
    0) fail "$reason" ;;
    1) return 0 ;;
    *) fail "cannot verify $cudn vs $other (need python3 or IPv4 CIDRs) — refusing to continue" ;;
  esac
}

# returns 0 when <ip> falls inside <cidr>, 1 when not, 2 when check unavailable
ip_in_cidr() {
  if ! command -v python3 >/dev/null 2>&1; then
    return 2
  fi
  python3 - "$1" "$2" <<'PY'
import ipaddress, sys
try:
    ip = ipaddress.ip_address(sys.argv[1])
    net = ipaddress.ip_network(sys.argv[2], strict=False)
except ValueError:
    sys.exit(2)
sys.exit(0 if ip in net else 1)
PY
}

# ---- auth preflight ----------------------------------------------------------
require_oc_login() {
  require_cmd oc
  oc whoami >/dev/null 2>&1 || fail "not logged in to a cluster — run 'oc login' first"
  oc auth can-i '*' '*' --all-namespaces >/dev/null 2>&1 \
    || warn "you do not appear to be cluster-admin; several steps will fail"
}

require_aws() {
  require_cmd aws
  aws sts get-caller-identity --region "$REGION" >/dev/null 2>&1 \
    || fail "AWS credentials not usable for region $REGION"
}

# CloudShell / local aws must speak Route Server (older CLIs quietly lack the verbs).
require_aws_route_server() {
  require_aws
  if ! aws ec2 help 2>/dev/null | grep -qi 'route-server'; then
    fail "this aws CLI has no Route Server APIs (need a recent awscli v2).
    In AWS CloudShell: 'sudo yum install -y awscli-2' or install v2 under \$HOME, then hash -r.
    Check: aws ec2 help | grep route-server"
  fi
}

# CSV phase without python3 (OpenShift Web Terminal does not ship python).
# csv_phase <namespace> <grep -E pattern matching CSV name> -> prints phase or empty
csv_phase() {
  local ns="$1" pattern="$2"
  oc get csv -n "$ns" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.phase}{"\n"}{end}' 2>/dev/null \
    | grep -E "$pattern" | head -1 | cut -f2
}

# ---- Route Server describes --------------------------------------------------
# describe-route-server-endpoints / -peers currently reject Name=route-server-id
# filters (InvalidParameterValue) even though the docs list them. List everything
# and filter client-side with JMESPath instead. rs-DRYRUN is the dry-run sentinel.

rs_endpoint_subnets() {   # rs_endpoint_subnets <rs-id>  -> subnet ids, one per line
  local rs="$1"
  [ "$rs" = "rs-DRYRUN" ] && return 0
  aws ec2 describe-route-server-endpoints --region "$REGION" \
    --query "RouteServerEndpoints[?RouteServerId=='${rs}' && State!='deleted'].SubnetId" \
    --output text | tr '\t' '\n' | sort -u
}

rs_available_endpoint_count() {   # rs_available_endpoint_count <rs-id>
  local rs="$1"
  [ "$rs" = "rs-DRYRUN" ] && { printf '0'; return 0; }
  aws ec2 describe-route-server-endpoints --region "$REGION" \
    --query "length(RouteServerEndpoints[?RouteServerId=='${rs}' && State=='available'])" \
    --output text
}

rs_endpoint_table() {   # rs_endpoint_table <rs-id>
  local rs="$1"
  [ "$rs" = "rs-DRYRUN" ] && return 0
  aws ec2 describe-route-server-endpoints --region "$REGION" \
    --query "RouteServerEndpoints[?RouteServerId=='${rs}'].[RouteServerEndpointId,SubnetId,EniAddress,State]" \
    --output table
}

rs_endpoint_ids() {   # rs_endpoint_ids <rs-id>  -> endpoint ids, one per line
  local rs="$1"
  [ "$rs" = "rs-DRYRUN" ] && return 0
  aws ec2 describe-route-server-endpoints --region "$REGION" \
    --query "RouteServerEndpoints[?RouteServerId=='${rs}' && State!='deleted'].RouteServerEndpointId" \
    --output text | tr '\t' '\n'
}

rs_peer_ids() {   # rs_peer_ids <rs-id>  -> peer ids, one per line
  local rs="$1"
  [ "$rs" = "rs-DRYRUN" ] && return 0
  aws ec2 describe-route-server-peers --region "$REGION" \
    --query "RouteServerPeers[?RouteServerId=='${rs}' && State!='deleted'].RouteServerPeerId" \
    --output text | tr '\t' '\n'
}

rs_peer_table() {   # rs_peer_table <rs-id>
  local rs="$1"
  [ "$rs" = "rs-DRYRUN" ] && return 0
  aws ec2 describe-route-server-peers --region "$REGION" \
    --query "RouteServerPeers[?RouteServerId=='${rs}'].[RouteServerPeerId,State]" \
    --output table
}

# Tolerate 'already exists / already associated' style errors without masking real ones.
# usage: tolerate "<regex of acceptable error text>" <command...>
tolerate() {
  local pattern="$1"; shift
  local out rc
  if [ "${DRY_RUN:-false}" = "true" ]; then
    printf '    %s[dry]%s %s\n' "$C_YEL" "$C_RST" "$*"
    return 0
  fi
  set +e
  out="$("$@" 2>&1)"; rc=$?
  set -e
  if [ $rc -ne 0 ]; then
    if printf '%s' "$out" | grep -Eqi "$pattern"; then
      info "already present, continuing"
      return 0
    fi
    printf '%s\n' "$out" >&2
    return $rc
  fi
  printf '%s' "$out"
}
