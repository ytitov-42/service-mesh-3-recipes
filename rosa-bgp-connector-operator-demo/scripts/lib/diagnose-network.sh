#!/usr/bin/env bash
# Network diagnostics helpers. Sourced by 04-verify / 06-report. Not executable alone.
# Prints extra facts that help explain "CUDN does not overlap VPC but it still fails".

# print_network_diagnostics
# Uses: REGION, CUDN_CIDR, DEMO_NAMESPACE, VM_NAME, CUDN_NAME, ROUTER_NODE_LABEL_*,
#       VPC_ID, VPC_CIDR, VPC_CIDRS, INSTANCE_IDS, RS_ID (when set); oc/aws if available.
print_network_diagnostics() {
  local have_oc=false have_aws=false
  oc whoami >/dev/null 2>&1 && have_oc=true
  if command -v aws >/dev/null 2>&1 \
     && [ -n "${REGION:-}" ] \
     && aws sts get-caller-identity --region "$REGION" >/dev/null 2>&1; then
    have_aws=true
  fi

  step "Diagnostics (why it can still fail with no CUDN↔VPC overlap)"
  info "These lines are hints, not pass/fail. Overlap with the VPC CIDR is only one failure mode."

  # ---- Address facts: VPC CIDR vs subnet "local" routes ----
  if [ "$have_aws" = "true" ] && [ -n "${VPC_ID:-}" ]; then
    local assoc locals subnets
    assoc=$(aws ec2 describe-vpcs --region "$REGION" --vpc-ids "$VPC_ID" \
      --query 'Vpcs[0].CidrBlockAssociationSet[].CidrBlock' --output text 2>/dev/null \
      | tr '\t' ' ' || true)
    [ -n "$assoc" ] || assoc="${VPC_CIDRS:-${VPC_CIDR:-}}"
    info "VPC $VPC_ID associated CIDR(s): ${assoc:-<unknown>}"
    info "  ↑ This is the real VPC CIDR for overlap checks (from ec2 describe-vpcs)."

    locals=$(aws ec2 describe-route-tables --region "$REGION" \
      --filters "Name=vpc-id,Values=$VPC_ID" \
      --query "RouteTables[].Routes[?GatewayId=='local'].DestinationCidrBlock" \
      --output text 2>/dev/null | tr '\t' '\n' | sed '/^$/d' | sort -u | tr '\n' ' ' || true)
    if [ -n "$locals" ]; then
      info "Route-table 'local' destinations seen: $locals"
      info "  ↑ A 'local' /24 (example 172.20.206.0/24) is often a subnet CIDR in the table,"
      info "    not proof that the VPC CIDR is that /24. Compare with associated CIDR(s) above."
    fi

    subnets=$(aws ec2 describe-subnets --region "$REGION" \
      --filters "Name=vpc-id,Values=$VPC_ID" \
      --query 'Subnets[].CidrBlock' --output text 2>/dev/null \
      | tr '\t' '\n' | sort -u | tr '\n' ' ' || true)
    info "Subnet CIDR(s) in VPC: ${subnets:-<none>}"

    # Explicit overlap report for each association
    local c rc
    for c in $assoc; do
      [ -n "$c" ] || continue
      set +e
      cidr_overlap "$CUDN_CIDR" "$c"
      rc=$?
      set -e
      case "$rc" in
        0) warn "CUDN $CUDN_CIDR OVERLAPS VPC CIDR $c — this blackholes; change CUDN_CIDR" ;;
        1) info "CUDN $CUDN_CIDR does not overlap VPC CIDR $c" ;;
        *) warn "could not compare CUDN $CUDN_CIDR to $c" ;;
      esac
    done

    # Neighbouring routes that share the same first two octets (informational)
    if [ -n "${CUDN_CIDR:-}" ]; then
      local cudn_pfx nbr nbr_line
      cudn_pfx=$(printf '%s' "$CUDN_CIDR" | cut -d. -f1-2)
      nbr=$(aws ec2 describe-route-tables --region "$REGION" \
        --filters "Name=vpc-id,Values=$VPC_ID" \
        --query "RouteTables[].Routes[?DestinationCidrBlock!=null].DestinationCidrBlock" \
        --output text 2>/dev/null | tr '\t' '\n' | sed '/^$/d' | sort -u \
        | grep -E "^${cudn_pfx}\\." | grep -v "^${CUDN_CIDR}$" || true)
      if [ -n "$nbr" ]; then
        info "Other routes in the same ${cudn_pfx}.x space:"
        while IFS= read -r nbr_line; do
          [ -z "$nbr_line" ] && continue
          info "  - $nbr_line"
        done <<< "$nbr"
        info "  ↑ Not a VPC-overlap failure by itself, but TGW/on-prem routes next to the CUDN"
        info "    can confuse demos (asymmetric path / wrong next hop)."
      fi
    fi

    # Is CUDN installed as a route?
    if [ -n "${CUDN_CIDR:-}" ]; then
      local hit
      hit=$(aws ec2 describe-route-tables --region "$REGION" \
        --filters "Name=vpc-id,Values=$VPC_ID" \
        --query "length(RouteTables[?Routes[?DestinationCidrBlock=='${CUDN_CIDR}']])" \
        --output text 2>/dev/null || echo 0)
      if [ "${hit:-0}" -gt 0 ] 2>/dev/null; then
        info "CUDN $CUDN_CIDR is present in $hit route table(s) (ENI target = Route Server path)"
        aws ec2 describe-route-tables --region "$REGION" \
          --filters "Name=vpc-id,Values=$VPC_ID" \
          --query "RouteTables[?Routes[?DestinationCidrBlock=='${CUDN_CIDR}']].[RouteTableId, join(',', Routes[?DestinationCidrBlock=='${CUDN_CIDR}'].NetworkInterfaceId || \`[]\`)]" \
          --output text 2>/dev/null | while IFS=$'\t' read -r rtb enis; do
            [ -n "$rtb" ] && info "  $rtb  eni=${enis:-<none>}"
          done || true
      else
        warn "CUDN $CUDN_CIDR not found in any route table in $VPC_ID — BGP advertise / propagation issue"
      fi
    fi

    # SourceDestCheck on router instances
    if [ -n "${INSTANCE_IDS:-}" ]; then
      info "Router node SourceDestCheck (must be false while BGP demo runs):"
      # shellcheck disable=SC2086
      aws ec2 describe-instances --region "$REGION" --instance-ids $INSTANCE_IDS \
        --query 'Reservations[].Instances[].[InstanceId,SourceDestCheck]' \
        --output text 2>/dev/null | while read -r iid sdc; do
          [ -z "$iid" ] && continue
          if [ "$sdc" = "True" ] || [ "$sdc" = "true" ]; then
            warn "  $iid SourceDestCheck=$sdc — operator should disable this; BGP forwarding may fail"
          else
            info "  $iid SourceDestCheck=$sdc"
          fi
        done || true
    fi
  else
    info "AWS live diagnostics skipped (need aws credentials + VPC_ID)."
    info "From handback.env: VPC_CIDR=${VPC_CIDR:-<none>} VPC_CIDRS=${VPC_CIDRS:-<none>}"
    info "  A console 'local' route like 172.20.206.0/24 is often a subnet CIDR — compare it to"
    info "  the associated VPC CIDR(s) above, not treat the local /24 as the whole VPC."
  fi

  # ---- Cluster / VM blockers ----
  if [ "$have_oc" = "true" ]; then
    local sched nlab cudn_l vmi_phase vmi_ip ipam virt
    sched=$(oc get nodes -l kubevirt.io/schedulable=true --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [ "${sched:-0}" = "0" ]; then
      warn "no node with kubevirt.io/schedulable=true — VM stays Pending (no IP / no IPAMClaim)"
      info "  oc get nodes -L node.kubernetes.io/instance-type,kubevirt.io/schedulable"
      info "  oc label node <metal-node> kubevirt.io/schedulable=true --overwrite"
    else
      info "virt-schedulable nodes: $sched"
    fi

    if oc get ns "${DEMO_NAMESPACE:-bgp-demo}" >/dev/null 2>&1; then
      nlab=$(oc get ns "$DEMO_NAMESPACE" -o jsonpath='{.metadata.labels.k8s\.ovn\.org/primary-user-defined-network}' 2>/dev/null || true)
      cudn_l=$(oc get ns "$DEMO_NAMESPACE" -o jsonpath='{.metadata.labels.cluster-udn}' 2>/dev/null || true)
      if [ -z "$nlab" ] || [ -z "$cudn_l" ]; then
        warn "namespace $DEMO_NAMESPACE missing UDN labels (primary-UDN and/or cluster-udn=$CUDN_NAME)"
        info "  VM may land on the pod network — delete NS + BGPRouting and re-run 03"
      else
        info "namespace $DEMO_NAMESPACE labels: primary-UDN=set cluster-udn=$cudn_l"
      fi
    else
      warn "namespace ${DEMO_NAMESPACE:-bgp-demo} missing — run script 03"
    fi

    vmi_phase=$(oc get vmi "${VM_NAME:-demo-vm}" -n "${DEMO_NAMESPACE:-bgp-demo}" \
      -o jsonpath='{.status.phase}' 2>/dev/null || true)
    vmi_ip=$(oc get vmi "${VM_NAME:-demo-vm}" -n "${DEMO_NAMESPACE:-bgp-demo}" \
      -o jsonpath='{.status.interfaces[0].ipAddress}' 2>/dev/null || true)
    if [ -z "$vmi_phase" ]; then
      warn "no VMI ${VM_NAME:-demo-vm} — VM not created or still starting"
      info "  oc get vm,vmi -n ${DEMO_NAMESPACE:-bgp-demo} -o wide"
    else
      info "VMI phase=$vmi_phase IP=${vmi_ip:-<none>}"
      if [ -z "$vmi_ip" ]; then
        warn "VMI has no IP — check events / CNI / UDN membership"
        info "  oc describe vmi ${VM_NAME:-demo-vm} -n ${DEMO_NAMESPACE:-bgp-demo}"
        info "  oc get events -n ${DEMO_NAMESPACE:-bgp-demo} --sort-by=.lastTimestamp | tail -20"
      fi
    fi

    ipam=$(oc get ipamclaims -n "${DEMO_NAMESPACE:-bgp-demo}" --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [ "${ipam:-0}" = "0" ]; then
      warn "no IPAMClaim in ${DEMO_NAMESPACE:-bgp-demo} — address will not be durable (and often means not on CUDN)"
    else
      info "IPAMClaim count: $ipam"
      oc get ipamclaims -n "${DEMO_NAMESPACE:-bgp-demo}" \
        -o jsonpath='{range .items[*]}{.metadata.name}{" -> "}{.status.ips[*]}{"\n"}{end}' 2>/dev/null \
        | while IFS= read -r line; do [ -n "$line" ] && info "  $line"; done || true
    fi

    local total up
    total=$(oc get bgpsessionstates -A --no-headers 2>/dev/null | grep -c . || true)
    up=$(oc get bgpsessionstates -A --no-headers 2>/dev/null | grep -ci established || true)
    info "BGP sessions Established: ${up:-0}/${total:-0}"
    if [ "${total:-0}" -gt 0 ] && [ "${up:-0}" -ne "${total:-0}" ]; then
      warn "not all BGP sessions are Established — prefix may not advertise into the VPC"
      info "  oc get bgpsessionstates -A -o wide"
    fi

    if ! oc get clusteruserdefinednetwork "cluster-udn-${CUDN_NAME:-prod}" >/dev/null 2>&1; then
      warn "CUDN cluster-udn-${CUDN_NAME:-prod} missing — BGPRouting may not be Ready"
    fi
  else
    info "OpenShift diagnostics skipped (oc not logged in)"
  fi

  info "Useful follow-ups:"
  info "  ./06-report-network.sh"
  info "  oc describe vmi ${VM_NAME:-demo-vm} -n ${DEMO_NAMESPACE:-bgp-demo}"
  info "  oc get nodes -L node.kubernetes.io/instance-type,kubevirt.io/schedulable,bgp_router"
}
