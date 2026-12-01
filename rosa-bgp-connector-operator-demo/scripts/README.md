# BGP Cloud Connector demo — scripts

Automates the runbook ([`rosa-bgp-vm-direct-reachability-runbook.md`](../rosa-bgp-vm-direct-reachability-runbook.md)).
The runbook explains *why*; these scripts are the *how*.

> **Never run against a cluster you care about without a dry run first.**
> Script 03 enables FRR on the cluster network (brief disruption) and can install
> OpenShift Virtualization. Route Server endpoints bill roughly **$0.75/hr each**.

---

## Acronyms

| Term | Meaning |
|---|---|
| **FRR** | [Free Range Routing](https://frrouting.org/) — routing stack (BGP/BFD) that OVN-Kubernetes enables on router nodes when `BGPCloudConfiguration` is applied; causes a short network blip |
| **CUDN** | Cluster User Defined Network — L2/L3 overlay whose prefix is advertised into the VPC |
| **CNV** | OpenShift Virtualization (KubeVirt) — runs the demo VM on metal workers |
| **HCP** | ROSA Hosted Control Plane |
| **ASN** | Autonomous System Number (BGP). Cluster and Amazon ASNs must differ |
| **BFD** | Bidirectional Forwarding Detection — fast session liveness (vs BGP keepalives) |
| **SSM** | AWS Systems Manager — used by script `05` to reach the VPC test client |

---

## What you get

When you finish:

- BGP sessions from labelled workers to Amazon VPC Route Server
- CUDN prefix (default `192.168.100.0/24`) advertised into VPC route tables
- A KubeVirt VM on that prefix (e.g. `192.168.100.3`) with **no** Service / NAT
- `ping` / `curl` from a VPC EC2 test client straight to the VM

---

## Script map

```
  cluster admin            AWS owner             cluster admin
  ┌──────────────┐        ┌──────────────┐      ┌──────────────────┐
  │ 01-cluster-  │ hand-  │ 02-aws-      │ hand-│ 03-cluster-      │
  │   prepare.sh ├───────►│   setup.sh   ├─────►│   deploy.sh      │
  └──────────────┘ off.env└──────────────┘ back └────────┬─────────┘
                              .env                       │
                                                         ▼
                                                  04-verify.sh
                                                         │
                                    optional             ▼
                              07-tgw-aws.sh ◄── (after 04, AWS CloudShell)
                                                         │
                                                         ▼
                                              06-report-network.sh
                                                         │
                                                         ▼
                                              05-demo-reachability.sh
```

**Main demo path:** **01 → 02 → 03 → 04**. Optional **07** (TGW after 04); **06** report; **05** live ping/curl; **90 → 91** tear down.

| Script | Who / where | Needs | Does |
|---|---|---|---|
| **`01-cluster-prepare.sh`** | cluster admin (`oc`) | `oc` | Preflight, label routers, write `state/handoff.env` |
| **`02-aws-setup.sh`** | AWS owner — **AWS CloudShell** | `aws` v2 (EC2 + IAM + Route Server) | Route Server, endpoints, SG, IAM role → `state/handback.env` |
| **`03-cluster-deploy.sh`** | cluster admin — **OpenShift Web Terminal** | `oc` (no `aws`, no `python3`) | BGP operator, CNV (if VM), BGP CRs, demo VM |
| **`04-verify.sh`** | either | `oc` and/or `aws` | Read-only readiness check |
| **`07-tgw-aws.sh`** | AWS owner — **AWS CloudShell** | `aws` (TGW + RTBs) | Validate CUDN via RS; static TGW `CUDN→VPC`; optional remotes → TGW |
| **`06-report-network.sh`** | either | `oc` and/or `aws` | Read-only human summary (objects ↔ addresses ↔ AWS) |
| `05-demo-reachability.sh` | either | `aws` (SSM) | Ping/curl VM from the VPC test client |
| `90-cleanup-cluster.sh` | cluster admin | `oc` | Tear down cluster objects (**first**) |
| `91-cleanup-aws.sh` | AWS owner | `aws` | Tear down Route Server / IAM (**second**, stops hourly charge) |

Common flags: `--dry-run`, `--yes`, `--help`.

---

## Prerequisites

| Tool | Notes |
|---|---|
| `oc` | Logged in as cluster-admin |
| `aws` CLI **v2 recent** | Must include Route Server APIs (`aws ec2 help \| grep route-server`). Homebrew: `brew install awscli` and ensure `/opt/homebrew/bin` wins over old `/usr/local/bin/aws` (`hash -r`; check `aws --version`) |
| `python3` | CIDR overlap helpers |
| `rosa` | Only if you need a metal machine pool (often from the **lab bastion**, not your laptop OCM login) |
| OpenShift **4.22+** | Operator catalog ships for 4.22 / 5.0 |
| Bare-metal workers | Required for OpenShift Virtualization on ROSA (`*.metal`) |

Configure AWS credentials for the account that owns the cluster VPC before script 02.

---

## Step-by-step

Work from this directory:

```bash
cd rosa-bgp-connector-operator-demo/scripts
```

### Prerequisite: metal workers (if you need the VM)

**Goal:** bare-metal workers so CNV can run the demo VM. **Done when:** `virt-mp` is `2/2` and metal nodes are Ready with `bgp_router=true`.

CNV on ROSA needs `*.metal`. From a host where `rosa` sees your cluster (often the **bastion**).

**Inspect** (optional — see what you will pick):

```bash
rosa list clusters
# private worker subnets only (do not use .aws.subnet_ids[0] — that is often public)
rosa list machinepools -c <name>
rosa list machinepools -c <name> -o json | jq -r '.[] | "\(.id) \(.subnet // .subnets[0])"'
```

**Set variables** (from `rosa` / `jq`; HCP machine pools must use a **private** subnet):

```bash
export REGION="us-east-2"
export CLUSTER_NAME=$(rosa list clusters -o json \
  | jq -r '[.[] | select(.state=="ready")][0].name')
# reuse subnet from workers* pool (HCP field is .subnet; some builds use .subnets[])
export WORKER_SUBNET=$(rosa list machinepools -c "$CLUSTER_NAME" -o json \
  | jq -r '
      ([.[] | select(.id | startswith("workers"))][0] // .[0])
      | .subnet // .subnets[0] // empty
    ')

echo "CLUSTER_NAME=$CLUSTER_NAME  WORKER_SUBNET=$WORKER_SUBNET"
```

**Create the metal pool:**

```bash
rosa list instance-types --hosted-cp --region "$REGION" | grep -i metal

rosa create machinepool --cluster "$CLUSTER_NAME" --name virt-mp \
  --replicas 2 \
  --instance-type m5zn.metal \
  --subnet "$WORKER_SUBNET" \
  --ec2-metadata-http-tokens required \
  --labels bgp_router=true
```

Wait until the pool shows `2/2` (metal often takes **15–45 minutes** after EC2 is `running`):

```bash
# works on bastion without kubeconfig
rosa describe machinepool --cluster "$CLUSTER_NAME" --machinepool virt-mp \
  | egrep 'Current replicas|Desired replicas|Message'
# or: watch -n 30 'rosa describe machinepool -c "$CLUSTER_NAME" --machinepool virt-mp | egrep "Current replicas|Message"'

# once kubeconfig / oc login is set:
oc get nodes -L node.kubernetes.io/instance-type,bgp_router
```

> Note: `rosa list instance-types` on some CLI builds has **no** `-c` flag; use `--hosted-cp --region`.

### 0. Edit `config.env`

**Goal:** lock demo choices (name, region, CUDN, ASNs). **Done when:** values match the cluster and CUDN does not overlap pod/service/VPC CIDRs.

Set at least:

```bash
CLUSTER_NAME="your-rosa-cluster"   # same name as the ROSA cluster / metal pool
REGION="us-east-2"                 # must match the cluster
CUDN_CIDR="192.168.100.0/24"     # must NOT overlap VPC / pod / service CIDRs
AMAZON_ASN="64512"
CLUSTER_ASN="65001"                # must differ from AMAZON_ASN
```

Everything else (operator names, CNV package, labels) can stay at the defaults.

`CUDN_CIDR` is a **choice**, not a discovery. Check overlap:

```bash
oc get network.config/cluster -o jsonpath='Pod: {.spec.clusterNetwork[*].cidr}{"\n"}Service: {.spec.serviceNetwork[*]}{"\n"}'
# VPC CIDR is checked again in script 02
```

### 1. Cluster prepare (`01`)

**Goal:** discover router nodes / OIDC and write the AWS handoff. **Done when:** `state/handoff.env` exists (instance IDs, OIDC, ASNs, …).

```bash
./01-cluster-prepare.sh --dry-run
./01-cluster-prepare.sh --yes
```

Share `config.env` + `handoff.env` with the AWS owner if roles are split.

If you added metal **after** a previous `01` run, re-run `01` so handoff picks up new instance IDs.

### 2. AWS setup (`02`) — AWS CloudShell

**Goal:** Route Server, endpoints, SG, IAM role (+ optional test client). **Done when:** `state/handback.env` has `RS_ID`, `ROLE_ARN`, route tables.

Run in **AWS CloudShell** in the cluster’s Region. Clone/copy the repo under `$HOME` (only home persists). Upload `config.env` + `state/handoff.env` from script 01. No `oc` needed.

```bash
# must succeed (source config.env first, or export REGION)
aws sts get-caller-identity --region "$REGION"
aws ec2 help | grep route-server   # CloudShell aws must include Route Server verbs

./02-aws-setup.sh --dry-run --yes
# recommended for the demo:
./02-aws-setup.sh --yes --with-test-client
```

CloudShell ends after ~20–30 minutes of **keyboard** idle even while `aws` is waiting — tap the terminal during endpoint waits. Download/copy `state/handback.env` out when done.

`--with-test-client` launches a small EC2 in a router subnet. It does **not** attach an
IAM instance profile (privilege decision). Use script 05 with `--ensure-ssm-profile` later.

### 3. Cluster deploy (`03`) — OpenShift Web Terminal

**Goal:** BGP operator + sessions + CUDN (+ CNV/VM unless skipped). **Done when:** BGP Established and (unless `--skip-vm`) demo VM has a CUDN IP.

Run in the **OpenShift Web Terminal** (pre-logged `oc`). Bring `config.env` + `state/handback.env` from script 02. No `aws` CLI required.

```bash
# Web Terminal default idle kill is ~15m; CNV install often needs longer:
wtoctl set timeout 2h

./03-cluster-deploy.sh --dry-run --yes
./03-cluster-deploy.sh --yes
# networking only (no CNV / no VM):
# ./03-cluster-deploy.sh --yes --skip-vm
```

This will:

1. Install **BGP Cloud Connector** (OwnNamespace OperatorGroup)
2. Apply `BGPCloudConfiguration` (FRR rollout — expect a short network blip)
3. Wait until all BGP sessions are **Established**
4. Create demo namespace + `BGPRouting` (`spec.network.subnets`)
5. Unless `--skip-vm`: install **OpenShift Virtualization** if missing, wait for
   HyperConverged + kubemacpool webhook, create the demo VM

### 4. Verify (`04`)

**Goal:** read-only readiness check of cluster + AWS advertisement. **Done when:** operator, BGP, BGPRouting, CUDN, VM IP, IPAMClaim (and VPC route) all pass.

```bash
./04-verify.sh
# when something fails (or CUDN does not overlap VPC but still broken):
./04-verify.sh --diagnose
```

`--diagnose` (also auto-runs after any verify failure) explains VPC associated CIDR vs subnet `local` routes, neighbouring TGW routes, virt-schedulable nodes, UDN labels, VMI/IPAMClaim, BGP sessions, and SourceDestCheck.

### 5. TGW wiring (`07`) — optional

**Goal:** after `04` is green (CUDN already in VPC route tables via Route Server), wire AWS Transit Gateway so remote networks can reach the CUDN prefix. **Done when:** TGW has a static route `CUDN_CIDR` → the ROSA VPC attachment, and (if configured) each remote CIDR is on the VPC route tables → TGW.

**Who / where:** AWS owner — **AWS CloudShell** (same account/Region as the VPC). Needs `config.env` + `state/handback.env` from `02`. No `oc`.

**`config.env` — what changed vs before (`01`–`04`):**

Unchanged: `CLUSTER_NAME`, `REGION`, `CUDN_CIDR`, ASNs, and the rest of the existing demo settings.

New optional knobs (only for `07`):

```bash
TGW_ID=""           # empty = auto-discover if exactly one TGW attachment on the VPC
REMOTE_CIDRS=""     # space/comma list of remote prefixes → TGW in VPC RTBs
                    # e.g. REMOTE_CIDRS="10.1.0.0/16 172.16.0.0/12"
```

Leave both empty to only install the TGW static route `CUDN → VPC attachment`. Overrides: `--tgw-id`, `--remote-cidrs`.

```bash
./07-tgw-aws.sh --dry-run --yes          # preview (prints what would change)
./07-tgw-aws.sh --yes                    # apply
# ./07-tgw-aws.sh --dry-run --yes --tgw-id tgw-… --remote-cidrs "a.b.c.0/24,…"
```

**What it does**

1. Fails if `CUDN_CIDR` is a VPC-associated CIDR, or is missing from VPC RTBs via Route Server (TGW cannot invent the overlay route).
2. Discovers the TGW attached to the ROSA VPC (or uses `TGW_ID` / `--tgw-id` when empty would be ambiguous).
3. Ensures a **static** TGW route: `CUDN_CIDR` → that VPC attachment.
4. If `REMOTE_CIDRS` is set: ensures each prefix on the VPC route tables → TGW.

**What to expect**

| Situation | Output |
|---|---|
| Already correct | `[ ok ] … already …` |
| Missing (dry-run) | `creating …` then `[dry] aws ec2 create-…` (no change) |
| Missing (apply) | same creates for real |
| Wrong next hop / conflict | `[FAIL]` — no silent replace |

Does **not** create a TGW or VPC attachment, change security groups, or set a Direct Connect allowed prefix (still manual if you need on-prem via DX).

### 6. Network report (`06`) — optional

**Goal:** human-readable summary of what was set (OpenShift objects ↔ addresses ↔ AWS). **Done when:** stdout lists CUDN, VM IP, BGP path, and Route Server / route tables. Safe to paste into notes or email.

```bash
./06-report-network.sh
./06-report-network.sh --diagnose   # same deep network hints as 04 --diagnose
```

Uses `oc` when logged in; adds the AWS section when credentials + `handback.env` are available. Not a pass/fail checker — that remains `04`.

### 7. Demo reachability (`05`)

**Goal:** prove VPC → VM L3 reachability (no Service/NAT). **Done when:** ping/curl from the VPC test client to the VM IP succeed.

From a VPC test client (not the lab bastion — it is usually in another VPC):

```bash
# one-shot ping + curl via SSM SendCommand (no session-manager-plugin required)
./05-demo-reachability.sh --yes

# first time / no IAM profile on the client:
./05-demo-reachability.sh --ensure-ssm-profile --yes

# interactive shell (needs: brew install --cask session-manager-plugin)
./05-demo-reachability.sh --shell
```

On the client (or via SendCommand output):

```bash
# e.g. 192.168.100.3
ping -c4 <VM_IP>
curl http://<VM_IP>/
```

Also show in the AWS console: **VPC → Route tables → Routes** → destination
`192.168.100.0/24`, origin **Advertisement**.

Cluster side:

```bash
# should be empty (no Service / NAT)
oc get svc -n bgp-demo
oc get vmi demo-vm -n bgp-demo -o wide
```

### 8. Cleanup (order matters)

**Goal:** remove cluster objects first, then AWS (stops Route Server $/hr). **Done when:** CRs gone and Route Server / IAM deleted; optional: metal pool deleted.

```bash
# wait for BGPCloudConfiguration finalizer
./90-cleanup-cluster.sh --yes
# deletes Route Server endpoints (stops hourly $)
./91-cleanup-aws.sh --yes

# metal pool (from bastion / rosa):
rosa delete machinepool --cluster "$CLUSTER_NAME" --machinepool virt-mp --yes
```

---

## Files

| File | Purpose |
|---|---|
| `config.env` | Choices (cluster name, CIDR, ASNs, names). Safe to share. |
| `state/handoff.env` | Cluster → AWS (generated by 01). Do not commit. |
| `state/handback.env` | AWS → cluster (generated by 02/03). Do not commit. |
| `lib/common.sh` | Logging, CIDR helpers, Route Server describe helpers |

---

## Pitfalls fixed in these scripts

Keep these in mind if you fork or debug older copies:

| Issue | Fix |
|---|---|
| AWS CLI too old / wrong binary on PATH | Need Route Server APIs; prefer Homebrew `aws` 2.41+ over stale `/usr/local/bin/aws` |
| `describe-route-server-endpoints --filters Name=route-server-id` fails | API rejects that filter; scripts filter client-side (`rs_*` helpers in `common.sh`) |
| OperatorGroup `targetNamespaces: []` | Treated as AllNamespaces; BGP Cloud Connector only supports OwnNamespace |
| CSV wait matched unrelated `Succeeded` CSVs | Wait specifically for `bgp-cloud-connector.*` |
| `BGPRouting` `spec.subnets` | CRD requires `spec.network.subnets` |
| CNV wait required `VirtualMachine` CRD before HyperConverged | Apply HCO first; VM CRDs appear after |
| VM create timed out on kubemacpool webhook | Wait for kubemacpool endpoints; retry apply on webhook errors |
| Bastion ≠ test client path | Bastion is often another VPC; use SSM to the VPC test client (`05`) |
| Session Manager plugin missing | `05` default uses SendCommand; `--shell` needs the plugin |
| `disassociate-route-server` → IncorrectState / non-deleted propagation | Disable propagation on each route table first (`91` does this now) |
| Re-running `91` while RS is `deleting`/`deleted` | Treat those states as success; delete only when still live |
| `03` used `python3` for CSV waits | Web Terminal has no python; waits use `oc`/`grep` only |
| CloudShell / Web Terminal idle kill mid-wait | Tap CloudShell during waits; `wtoctl set timeout 2h` before `03` |
| CUDN inside VPC CIDR (e.g. `172.20.64.0/24` in `172.20.0.0/16`) | `02` and `03` refuse with a short overlap error; pick a non-VPC prefix |

---

## What the scripts refuse to do

- CUDN overlapping pod, service, or VPC CIDR
- Continuing when BGP sessions are not all Established
- Accepting a VM address outside the CUDN prefix
- Uninstalling the operator before its finalizer completes (script 90)

## Not automated on purpose

- Direct Connect allowed prefix for on-prem (use `07-tgw-aws.sh` for the TGW static CUDN route; DX allow-list remains manual)
- Creating a Transit Gateway or attaching the VPC to one (`07` only wires routes on an existing attachment)
- Attaching an SSM instance profile during `02` (use `05 --ensure-ssm-profile`)
- Reverting FRR on the cluster network (another rollout)

---

## Status

Exercised end-to-end against a live ROSA HCP lab (operator install, Route Server,
BGP sessions, CUDN advertisement, CNV + demo VM, VPC reachability via SSM).
Still **dry-run first** on any new cluster.
