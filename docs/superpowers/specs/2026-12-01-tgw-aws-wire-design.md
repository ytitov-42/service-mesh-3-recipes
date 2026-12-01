# Design: AWS TGW validate-and-wire script (`07-tgw-aws.sh`)

Date: 2026-12-01  
Status: approved for implementation planning  
Scope: AWS-only (no DX allow-list, no Azure/ExpressRoute)

## Goal

After the BGP Cloud Connector demo has advertised `CUDN_CIDR` into the ROSA VPC via Route Server, enable Transit Gateway reachability to that prefix for remote networks (e.g. Azure/DC over an existing TGW path).

The script validates prerequisites that TGW cannot invent (CUDN learned via Route Server into VPC route tables), then wires:

1. A **static** TGW route: `CUDN_CIDR` → ROSA VPC attachment  
2. Optional VPC route-table routes: each `REMOTE_CIDRS` entry → TGW

## Why this is needed

TGW VPC attachments propagate only the **VPC CIDR**, not overlay prefixes learned via Route Server.  
Inbound TGW traffic for `CUDN_CIDR` also requires the VPC route tables to already know `CUDN_CIDR` via Route Server (next hop = worker ENI).  
`CUDN_CIDR` must **never** be associated as a VPC secondary CIDR (that creates a competing `local` route and blackholes the overlay).

## Placement

| Item | Choice |
|---|---|
| Script | `rosa-bgp-connector-operator-demo/scripts/07-tgw-aws.sh` |
| Role / host | AWS owner — AWS CloudShell (same as `02` / `91`) |
| Run order | Optional after `04-verify.sh` (main demo path unchanged) |
| Shared helpers | `lib/common.sh` (`load_config`, `load_state`, `run`, `confirm`, `fail`, CIDR helpers) |
| State inputs | `config.env`, `state/handback.env` (`VPC_ID`, `RS_ID`, `ROUTE_TABLES`, …) |

## Approaches considered

1. **New `07-tgw-aws.sh`** (chosen) — keeps TGW optional; main 01→04 path stays clean  
2. Split validate / wire scripts — more duplication  
3. Fold into `02` / `04` — clutters required demo path with optional TGW concerns  

## Behavior

### Preflight (fail closed)

1. Require `aws` CLI; refuse OpenShift Web Terminal misuse (same pattern as `02`).  
2. Load `config.env` + `handback.env`.  
3. Refuse if `CUDN_CIDR` appears in the VPC’s associated CIDR set.  
4. Confirm Route Server propagation is enabled for the relevant route tables (handback `ROUTE_TABLES`, else all tables in `VPC_ID`).  
5. Confirm `CUDN_CIDR` is already present as a destination in those VPC route tables (RS-learned). If missing, fail with a pointer to re-run `02`/`03`/`04` — do not attempt to “fix” BGP from this script.

### Discovery

- **VPC / RS / RTBs:** from `handback.env` (required).  
- **TGW:**  
  - Prefer explicit `TGW_ID` / `--tgw-id`.  
  - Else auto-discover Transit Gateway attachments for `VPC_ID`.  
  - Exactly one → use it. Zero or more than one without explicit ID → fail.  
- **ROSA VPC attachment:** the TGW attachment whose VPC is `VPC_ID` and state is available/associated.  
- **Remote CIDRs:** `REMOTE_CIDRS` from `config.env` or `--remote-cidrs` (space or comma separated). Empty → skip VPC→TGW return routes and warn (TGW static for CUDN still applied).

### Wire (default; `--dry-run` previews only)

1. Ensure TGW route table used by the ROSA VPC attachment has a **static** route `CUDN_CIDR` → that attachment.  
   - Missing → create.  
   - Present to same attachment → ok.  
   - Present to a different target → fail (no silent replace).  
2. For each remote CIDR, on each relevant VPC route table: ensure a route → `TransitGatewayId=TGW_ID`.  
   - Same idempotency / conflict rules as above.  
3. Never associate `CUDN_CIDR` as a VPC CIDR. Never disable Route Server propagation.

### Post-check

Re-read TGW routes and VPC RTBs; print a short pass/fail summary. Exit non-zero on any failure.

## CLI / config

```bash
./07-tgw-aws.sh [--tgw-id tgw-…] [--remote-cidrs "a.b.c.0/24,d.e.f.0/16"] [--dry-run] [--yes] [--help]
```

| Source | Variables |
|---|---|
| `config.env` (new, optional) | `TGW_ID=""`, `REMOTE_CIDRS=""` |
| Existing | `CUDN_CIDR`, `REGION`, … |
| `handback.env` | `VPC_ID`, `RS_ID`, `ROUTE_TABLES`, … |

CLI overrides win over `config.env`.

## Idempotency and errors

| Situation | Action |
|---|---|
| Route already correct | No-op, report ok |
| Route missing | Create (unless `--dry-run`) |
| Route exists with wrong next hop | Fail closed |
| `CUDN_CIDR` is VPC-associated CIDR | Fail closed |
| `CUDN_CIDR` not in VPC RTBs | Fail closed (fix BGP first) |
| Ambiguous / missing TGW | Fail closed unless `--tgw-id` / `TGW_ID` |
| Empty `REMOTE_CIDRS` | Warn; still wire TGW static for CUDN |

## Out of scope

- Creating a Transit Gateway or VPC attachment  
- Direct Connect gateway allow-list  
- ExpressRoute / Azure route configuration  
- Security group changes  
- Cluster / `oc` operations  

## Docs touch

- Add one row to `scripts/README.md` script map for `07-tgw-aws.sh` (optional AWS path).  
- No change to the required 01→04 flow.

## Success criteria

- Dry-run prints planned TGW static + VPC RTB routes without mutating.  
- Live run is idempotent on a correctly wired account.  
- Lab path with known `CUDN_CIDR` (e.g. `172.20.64.0/24`) can validate RS presence and install TGW static + optional remotes without treating CUDN as VPC CIDR.
