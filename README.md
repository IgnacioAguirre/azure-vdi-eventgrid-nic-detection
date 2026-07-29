# VDI Event Grid Lab — NIC-Creation Detection

A minimal, self-contained Terraform lab that uses **Azure Event Grid** to detect
when **network interfaces (NICs)** are created in a subscription, and delivers
those events to a **Storage Queue** for observation.

The scenario it models: in an Omnissa/Horizon **VDI** environment, every time a
new desktop VM/NIC is created, we want to react to it (ultimately to associate
the NIC with an **Application Security Group**). This lab implements and
validates **only the Event Grid detection part** — the downstream automation
(Runbook / Function / Logic App that performs the ASG association) is out of
scope.

---

## Architecture

```mermaid
flowchart LR
    A[NIC created<br/>Microsoft.Network/networkInterfaces/write] --> B[Azure Activity Log]
    B --> C[Event Grid System Topic<br/>Microsoft.Resources.Subscriptions<br/>scope: subscription]
    C -->|filtered event subscription| D[Storage Queue<br/>nic-created-events]
    D -.observe.-> E[test-eventgrid.ps1 / az storage message peek]
    D -.future.-> F[Runbook / Function<br/>associate NIC to ASG]
```

- **Source**: a subscription-scoped Event Grid **system topic** of type
  `Microsoft.Resources.Subscriptions`, which surfaces Azure Resource Manager
  (Activity Log) management operations for the whole subscription.
- **Filter**: an **event subscription** narrows the firehose down to successful
  NIC write operations in the target resource group.
- **Destination**: a **Storage Queue**. A queue endpoint needs no webhook
  validation handshake, so it is ideal for observing events in isolation. Later
  you replace this with the real automation endpoint.
- **Delivery auth**: the system topic's **managed identity** writes to the queue
  (shared-key storage auth is blocked by Azure Policy in this subscription).

---

## Repository layout

| File | Purpose |
|------|---------|
| `providers.tf` | Terraform + azurerm/random/time providers; `storage_use_azuread = true`. |
| `variables.tf` | All input variables (region, names, filter options, VM key). |
| `network.tf` | Resource group, VNet, subnet, and the Application Security Group. |
| `compute.tf` | A small test NIC + Linux VM used to generate a NIC-creation event. |
| `eventgrid.tf` | **The deliverable**: storage account/queue, system topic, event subscription, RBAC. |
| `outputs.tf` | Resource IDs and a ready-to-run `peek_events_command`. |
| `test-eventgrid.ps1` | End-to-end test harness (create NICs → capture → display → cleanup). |
| `terraform.tfvars.example` | Template for your own `terraform.tfvars`. |

> `terraform.tfvars`, `*.tfstate*`, `.terraform/`, and plan files are
> git-ignored (see `.gitignore`) because they can contain secrets or machine
> state.

---

## Prerequisites

- Terraform >= 1.5
- Azure CLI (`az`), signed in: `az login`
- Permissions to create the resources and role assignments in the target
  subscription
- An SSH public key for the test VM

---

## Deploy

```powershell
# 1. Create your tfvars from the template and edit it
Copy-Item terraform.tfvars.example terraform.tfvars
#    set at least: admin_ssh_public_key = "ssh-ed25519 AAAA..."

# 2. Initialize and apply
terraform init
terraform apply
```

### Filtering options (in `terraform.tfvars`)

| Variable | Effect |
|----------|--------|
| `scope_to_resource_group = true` | Only NIC writes inside `resource_group_name` are delivered (subject prefix filter). |
| `nic_name_prefix = "vdi-"` | Only NICs whose name starts with the prefix are delivered. Empty = disabled. |

---

## Test / simulate

Use the included harness to create NICs and watch the events land in the queue:

```powershell
# Single NIC, keep it
./test-eventgrid.ps1

# 5 NICs, clear the queue first, delete them afterwards
./test-eventgrid.ps1 -Count 5 -ClearQueueFirst -Cleanup

# Create with tags (proves the event still fires; see "Findings" re: tags)
./test-eventgrid.ps1 -Tags @{ environment = 'vdi'; owner = 'me' }
```

The script:
1. resolves the storage account/queue from `terraform output`,
2. creates the NIC(s),
3. polls the queue and decodes the base64 event JSON,
4. prints per-event detail plus a **min/max/avg latency** summary,
5. optionally deletes the NICs it created.

Or inspect the queue manually with the output command:

```powershell
terraform output -raw peek_events_command | Invoke-Expression
```

---

## Findings (validated empirically in this lab)

These are the non-obvious lessons this lab was built to prove out. They matter
for anyone extending it to the real ASG-association automation.

### 1. "Creation only" is **not** achievable at the Event Grid filter level
`Microsoft.Resources.ResourceWriteSuccess` fires for **both create and update**,
and the Activity Log payload contains **no field that distinguishes the two**.
Verified against real events:

| Operation | `operationName` | `httpRequest.method` |
|-----------|-----------------|----------------------|
| NIC **create** | `.../networkInterfaces/write` | `PUT` |
| NIC **update** | `.../networkInterfaces/write` | `PUT` |
| Internal **system** write | `.../networkInterfaces/write` | *(absent)* |

> An earlier design assumed `data.httpRequest` is absent on creates and used
> `is_null_or_undefined(data.httpRequest)` as a "create-only" filter. That is
> **wrong** — `httpRequest` is present on user creates *and* updates, and absent
> only on internal platform writes. That filter matched nothing and delivered no
> events. It has been removed; the subscription now filters
> `data.httpRequest.method = PUT` to drop background/system noise while keeping
> genuine user/tool operations.

**Consequence:** the downstream Runbook must be **idempotent** — check whether
the NIC is already in the ASG and no-op if so. This is required anyway because
Event Grid delivery is *at-least-once* and a NIC is written several times while
it provisions and attaches.

### 2. Resource **tags are not in the event**
Creating a NIC with tags does **not** include those tags in the event payload.
The `data` object contains only operation metadata: `authorization`, `claims`,
`correlationId`, `httpRequest`, `resourceProvider`, `resourceUri`,
`operationName`, `status`, `subscriptionId`, `tenantId`. You therefore **cannot
filter by tag** in Event Grid. Instead, use `data.resourceUri` from the event to
look the NIC up via ARM in the Runbook and read its tags there:

```powershell
$nic = Get-AzResource -ResourceId $resourceUri -ExpandProperties
$nic.Tags['environment']
```

### 3. Delivery latency
Measured **~2–8 seconds** from `az network nic create` returning to the event
being visible in the queue (avg ~3–4s in quiet conditions). The event's own
`eventTime` matches the operation moment almost exactly, so nearly all latency is
Activity Log → Event Grid → queue propagation. Design downstream consumers to
tolerate variable delay (Azure documents occasional spikes under load).

---

## Environment-specific workarounds (Azure Policy)

This subscription enforces strict governance policies that required workarounds:

- **Shared-key storage auth forbidden** → `shared_access_key_enabled = false`,
  `storage_use_azuread = true`, RBAC data-plane roles for the Terraform identity,
  and **managed-identity delivery** for Event Grid.
- **Public network access force-disabled on new storage accounts** → the events
  storage account carries the tag `SecurityControl = Ignore`, which exempts it
  from that policy so `public_network_access_enabled = true` is honored.
- **VMs auto-assigned a system-assigned identity by policy** → the test VM uses
  `lifecycle { ignore_changes = [identity] }` to avoid perpetual drift.

---

## Cleanup

```powershell
terraform destroy
```

Any throwaway NICs created by the test script are removed automatically when you
pass `-Cleanup`; otherwise delete them with:

```powershell
az network nic list -g rg-vdi-eventgrid-lab `
  --query "[?starts_with(name,'vdi-nic-sim')].name" -o tsv |
  ForEach-Object { az network nic delete -g rg-vdi-eventgrid-lab -n $_ }
```
