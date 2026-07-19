# avd-mgmt

Reusable, automated AVD golden image pipeline — monthly build, validation, and session host rotation for pooled and DR host pools.

## Overview

Three scripts run in sequence each month via Azure Automation, using Azure Image Builder (AIB), Azure Compute Gallery, and a Hybrid Worker Group:

| Script | Runs | Purpose |
|---|---|---|
| `Build-GoldenImage.ps1` | 3rd Saturday, 1AM | Builds a new golden image via AIB and replicates it to all target regions |
| `Test-GoldenImage.ps1` | 3rd Saturday, evening | Spins up a throwaway VM from the new image and validates it before it's trusted for rotation |
| `Rebuild-AVDHostPool.ps1` | 3rd Sunday | Rotates every session host in a pool onto the validated image |

Each script exits immediately if run on the wrong day, so all three are safe to schedule on a recurring trigger without extra date logic.

## Image lifecycle

An image version moves through tags as it passes each stage:

```
(no tag) → buildStatus=ready → buildStatus=validated → (used for rotation)
                             → buildStatus=failed-validation → (rotation blocked)
```

The rotation script refuses to run against anything other than `buildStatus=validated`, so a failed or skipped test blocks that month's rotation rather than silently rolling out an untested image.

## Build script (`Build-GoldenImage.ps1`)

- Cleans up any leftover AIB template or orphaned staging storage accounts from a previous failed run
- Builds an ARM template defining the AIB job (VM size, disk size, staging RG, source image, customizations, distribution targets)
- Triggers the build: app updates, Windows Update, capture, and replication to all target regions
- Polls until the build completes or times out
- Tags the new version `buildStatus=ready` and `buildDate=<today>` on success

## Test script (`Test-GoldenImage.ps1`)

- Finds the image version tagged `buildStatus=ready` with today's build date
- Deploys a temporary VM into a throwaway VNet/subnet in the staging resource group
- Validates FSLogix service health and checks for FSLogix errors in the event log
- Always tears down the test VM, NIC, and VNet regardless of pass/fail
- Tags the image `buildStatus=validated` on pass, `buildStatus=failed-validation` on fail

## Rotation script (`Rebuild-AVDHostPool.ps1`)

For a host pool, replaces every session host with a fresh VM built from the validated image:

1. Confirms the latest image is `buildStatus=validated` — aborts otherwise
2. Splits hosts into **shutdown/deallocated** (e.g. powered off by a scaling plan) and **active**
3. Rebuilds shutdown hosts first, with no capacity check — they have no sessions and cost nothing to rebuild
4. Rebuilds active hosts in batches of `$MaxConcurrent`, never letting available capacity drop below `$MinAvailableHosts`
5. Defers any host with active user sessions to a second pass
6. Reports a summary of all failures at the end and throws a non-zero exit if any occurred, so Azure Automation marks the job as failed

### Safety features

- **Image gate** — blocks rotation if the latest image isn't `buildStatus=validated`
- **Shutdown-first ordering** — deallocated hosts are rebuilt before the capacity-gated active-hosts loop runs, so a pool with most hosts powered down (e.g. by a scaling plan) doesn't deadlock trying to satisfy `$MinAvailableHosts` from a single remaining host
- **Capacity gating on drainable capacity** — pauses based on computed `canDrain`, not a raw comparison, so it never busy-spins when available capacity sits exactly at the floor
- **`$NoProgressTimeoutMinutes`** — aborts with a clear diagnostic if capacity never recovers, instead of retrying silently for hours
- **Per-host requeue counter** (`$MaxRequeues`) — abandons a host and marks it failed rather than requeuing forever
- **Loop guard** (500 iterations) with a leftover-queue safety net — any host still queued when the guard trips is reported as failed, not silently dropped
- **Registration token refresh** — regenerated if less than 90 minutes remain on the current token
- **`$TestMode`** — processes only the first host, for safe initial testing of a new config
- **Non-blocking monitoring setup** — a failure enabling AMA/DCR association logs a warning but doesn't fail the host rebuild

## Prerequisites

- Azure Automation Account with a Hybrid Worker Group registered on a domain-joined worker
- Compute Gallery with an image definition per environment
- Key Vault holding domain-join and local admin credentials
- A Data Collection Rule for AVD Insights (optional — monitoring setup is skipped if `$DCRId` is left empty)

## Using the templates

Each `Template_*.ps1` file is a reusable base — populate every `XXXXXXXXXXXX` placeholder in the CONFIG section before use. For the rotation template, also tune `$MaxConcurrent`, `$MinAvailableHosts`, `$MaxRequeues`, and `$NoProgressTimeoutMinutes` to the size and role of the pool it's being deployed against — single-host or DR pools typically need a lower `$MinAvailableHosts` (often 0) than a large pooled desktop host pool.

## Repo structure

```
Template_Build-GoldenImage.ps1
Template_Test-GoldenImage.ps1
Template_Rebuild-AVDHostPool.ps1
```