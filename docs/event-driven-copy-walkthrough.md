# Event-driven, tracked file copy

This optional example uses the **existing ADF and Blob account**. Each new blob under one dedicated inbox generates a pipeline run. Different files can run concurrently; duplicate events for the same immutable path do not start concurrent copies.

## What gets added

| Asset | Purpose |
|---|---|
| `acc_OnBlobCreated` | Event Grid-backed BlobCreated trigger, restricted to `/landing/blobs/event-inbox/` |
| `acc_CopyNewBlob` | Atomic claim, one binary copy, durable completion/failure |
| `acc_Binary` | Parameterized single-file dataset; preserves bytes rather than parsing CSV |
| `acc_FileProcessing` | Basic 5-DTU/2-GB ledger database on the existing private SQL server |
| `dbo.FileProcessing` | Processing state, destination, owner run ID, attempts, timestamps, last copy error |
| `acc_ReadFileTracking` | Inspect ledger rows through the private SQL connection |
| `acc_InitializeFileTracking` | Deployment-only schema/identity bootstrap |

The existing `acc_BlobStorage`, `acc_AzureSql`, managed SQL integration runtime/private endpoint, and containers are reused. Existing Blob/SQL backup pipelines are not republished. The baseline Blob quick start still deploys none of this optional feature.

## Deploy

Prerequisites: the baseline Blob sample and optional [private SQL demonstration](sql-backup-validation-walkthrough.md) are already deployed, with their local address books. The event-copy deployer requires their SQL server/connectivity, not a currently valid backup demonstration timestamp. It does not run or refresh the restore pipeline.

The deploying operator needs database-create access on that SQL server, permission to temporarily change its Entra administrator for bootstrap, and `Microsoft.EventGrid/eventSubscriptions/write` on the storage account. Register `Microsoft.EventGrid` if it is not already registered.

```powershell
.\scripts\Deploy-EventCopy.ps1
```

The deployer previews/provisions only the tracking database, temporarily bootstraps through ADF, restores the exact original SQL administrator in `finally`, publishes the five new assets, verifies ledger access, explicitly subscribes to storage events, waits for `Enabled`, then starts the trigger. Factory SQL data permissions are CONNECT plus SELECT/INSERT/UPDATE on the one ledger table; no SQL password or directory-wide permission is added.

### Storage behind an enforced Network Security Perimeter

Trusted-service firewall exceptions alone do not bypass an enforced perimeter. Event Grid's storage-notification configuration uses a different network path from ADF's managed-identity Blob access. It can fail with HTTP 403 even when the copy activity works. The normal deployer deliberately makes **no storage networking or perimeter-rule changes**.

The verified fix in the governed demonstration environment is an inbound rule limited to **Microsoft-published Event Grid IPv4 addresses in the storage account's region**. Source logs showed `GetBlobServiceProperties` returning 403 before the rule, then 200 and a successful `SetBlobServiceProperties` (202) after it. The subscription became **Enabled**, the trigger became **Started**, and real BlobCreated events produced separate successful copies. This was not a missing factory Blob permission or a reason to enable shared keys.

After network-owner review, preview and apply the optional, separate network setup:

```powershell
.\scripts\Set-EventCopyNetwork.ps1 `
  -PerimeterName '<existing-perimeter-name>' `
  -PerimeterProfileName '<associated-profile-name>' -Preview

.\scripts\Set-EventCopyNetwork.ps1 `
  -PerimeterName '<existing-perimeter-name>' `
  -PerimeterProfileName '<associated-profile-name>'

# If the database and pipelines are already deployed:
.\scripts\Deploy-EventCopy.ps1 -PublishOnly
```

The operator needs permission to update access rules on that perimeter. The script verifies that the named profile already protects the deployed account in **Enforced** mode. It retrieves the current `AzureEventGrid` and `AzureCloud.<storage-region>` service tags, intersects their IPv4 ranges, and previews/deploys only `eventgrid-<region>-setup`. The verified West US 2 deployment uses 12 prefixes; do not hard-code that count or substitute the global Event Grid ranges. Scuba ranges did not resolve this failure and were removed.

This rule is a network exception, **not** a data-access grant. It applies to all resources associated with that profile, so review profile membership and use an approved, appropriately scoped profile. The script does not change the association, disable enforcement, enable public access from all networks, enable shared keys/anonymous access, or replace other rules. Refresh it as Microsoft updates the service tags; the exact named rule is owned and updated by this script.

Do not mark the trigger ready just because pipeline publication succeeded: verify subscription `Enabled`, runtime `Started`, and actual file-arrival runs. If 403 persists in another environment, inspect source-side storage/perimeter diagnostics before adding other permissions/ranges. The diagnostic destination must belong to the same perimeter; otherwise logs may not flow. Allow ingestion time and generate a known allowed/denied probe to verify capture. Do not weaken network restrictions to hide activation failures.

## Run and inspect

Upload uniquely named, fully committed files under:

```text
landing/event-inbox/delivery-001/inspections.csv
landing/event-inbox/delivery-001/mitigations.csv
```

Expect separate runs of `acc_CopyNewBlob`, and:

```text
curated/event-copies/event-inbox/delivery-001/inspections.csv
curated/event-copies/event-inbox/delivery-001/mitigations.csv
```

The originals remain in `landing`. Subfolders and filenames are preserved, so identical filenames in different folders do not collide. Binary copy supports arbitrary file formats and zero-byte files; the trigger does not ignore empty blobs. Finish uploads before producing a BlobCreated event; this example is for ordinary committed block blobs, not an SFTP/append-blob completion protocol.

In ADF Studio:

1. **Manage > Triggers**: confirm `acc_OnBlobCreated` is Started.
2. **Monitor > Trigger runs**: inspect the storage event and its per-file pipeline run.
3. Open `acc_CopyNewBlob` **Parameters**: `pFolderPath` and `pFileName` come from `@triggerBody().folderPath` and `@triggerBody().fileName`.
4. Open **ClaimFile > Output**: the first result row contains `ShouldCopy`, `Disposition`, `FileKey`, `SourceFolder`, and `SinkFolder`.
5. On the true branch, inspect **CopyFileBytes** metrics and `dataConsistencyVerification.VerificationResult = Verified`. It reads/writes one file and never deletes the source.
6. **RecordCompleted** runs only after a successful copy.
7. Run **acc_ReadFileTracking** with its default empty `pSourcePath` for the latest 100 records, or one exact path such as `landing/event-inbox/delivery-001/inspections.csv`. Inspect **ReadTracking > Output > resultSets[0].rows**.

To simulate a repeated event, manually trigger `acc_CopyNewBlob` with the same two parameters:

| Parameter | Example |
|---|---|
| `pFolderPath` | `landing/event-inbox/delivery-001` |
| `pFileName` | `inspections.csv` |

Expect a successful run with **SkipDuplicate = AlreadyCompleted**, and no CopyFileBytes execution. If another run currently owns the path, the disposition is **AlreadyInProgress**. That is a duplicate-run outcome, not a claim that the original file has finished.

Files uploaded before activation or while the trigger is stopped are not automatically backfilled. Manually run each missed path after reconciliation. Repeated manual invocations use the same ledger as automatic events.

## Why simultaneous files are safe

```text
BlobCreated -> one pipeline run per event
  -> ClaimFile (short SQL transaction and per-identity application lock)
  -> If ShouldCopy = 1
       -> CopyFileBytes -> RecordCompleted
       -> on copy error: RecordCopyFailure -> explicit FILE_COPY_FAILED
     Else
       -> SkipDuplicate (AlreadyCompleted or AlreadyInProgress)
```

- Identity is SHA-256 of the deployed account plus the exact, case-sensitive source container/folder/filename. The same key has a SQL primary-key constraint.
- `sp_getapplock` serializes the check-and-insert/update even when no ledger row exists yet. The transaction commits **before** the long copy; unrelated keys use different locks.
- A new path transitions to `InProgress`, owned by `pipeline().RunId`. Repeated claim attempts by the same run are safe.
- Another owner cannot claim an `InProgress` path or overwrite its completion/failure record. Completed paths are skipped.
- Explicit copy failures transition to `Failed`, preserving the error. A later event or manual rerun may claim a Failed path and increment `AttemptCount`.
- Pipeline concurrency is **10**. More files queue as separate runs rather than being combined or dropped by a shared pipeline variable. Service quotas and throughput still apply.

### Identity and delivery contract

**Use immutable source paths.** An overwrite at the same path is treated as the same delivery and skipped once Completed. Use a unique delivery folder/filename for new content. This sample is deliberately **not version/ETag-aware**. Rapid overwrites cannot reliably represent independent deliveries using only the two path values supplied by the ADF storage trigger.

Event Grid delivery is at least once, not exactly once. The Blob copy and SQL commit cannot participate in one cross-service transaction. A crash after copy but before completion can leave a copied output with an `InProgress` claim. There is deliberately **no automatic time-based claim stealing**, which could let a slow live owner race with a new copy. Recovery may recopy to the same deterministic destination after confirming the old run is terminal. Thus the mechanism is an idempotent final-output pattern, not a guarantee of exactly one physical write under every failure.

Do not delete completed ledger rows, reuse old source paths, or modify/delete output blobs behind the ledger. A Completed entry is a processing record, not a continuous destination-existence check. Retain the ledger at least as long as duplicate/replay protection is required.

## Failure recovery

- **Copy failed:** inspect CopyFileBytes and `ErrorMessage`; fix the source/network/permissions, then rerun the same path. Only an explicit Failed claim is automatically reclaimable.
- **SQL unavailable during claim:** no copy starts; the pipeline fails visibly.
- **Completion write failed or run cancelled:** inspect the exact `OwnerRunId` in ADF Monitor. Confirm the owner and all related copy attempts are terminal, and inspect destination content. Do not release claims just because they look old.
- **Failure-record write failed:** the original copy error remains visible; the ledger can remain InProgress and requires the same manual investigation.

After confirming no owner is still executing, an authorized administrator on the private database can release **one exact** abandoned claim, using both the inspected key and owner:

```sql
UPDATE dbo.FileProcessing
SET Status='Failed', UpdatedAtUtc=SYSUTCDATETIME(),
    ErrorMessage=N'Operator confirmed the prior run is terminal; approved retry.'
WHERE FileKey=CONVERT(binary(32), '<exact FileKey hex>', 2)
  AND OwnerRunId=CONVERT(uniqueidentifier, '<exact terminal OwnerRunId>')
  AND Status='InProgress';
IF @@ROWCOUNT <> 1 THROW 51106, 'Claim changed or was not found. Stop and investigate.', 1;
```

Then manually trigger the original path. Never clear all InProgress rows, delete the table, or change the owner of an active run.

## Tests, updates, and cost

```powershell
.\tests\Test-Local.ps1
.\tests\Test-EventCopy.ps1
```

Cloud tests upload five synthetic files via the existing ADF seeder (no workstation firewall exception), wait for **actual storage-event-triggered runs**, inspect distinct ledger entries, validate source retention and exact expected UTF-8 byte length/MD5, run concurrent duplicates, and exercise a failed claim followed by event-driven recovery. Temporary test pipelines are removed in `finally`. Synthetic files/ledger entries remain under a unique `test-...` delivery folder for inspection; evidence is Git-ignored in `.local/event-copy-test-results.json`. Negative scenarios intentionally create red ADF runs.

The full cloud suite passed against the live BlobCreated trigger after the regional Event Grid rule was applied, including automatic recovery when a previously missing file arrived. The local suite and existing file-existence regression tests also passed.

For diagnosis when event activation is blocked, `.\tests\Test-EventCopy.ps1 -ManualOnly` runs the same concurrent copy, integrity, duplicate, and failed-claim recovery checks using explicit pipeline invocations. Its separate `.local/event-copy-manual-test-results.json` report records `manualOnly=true`. It does **not** validate or claim working automatic triggering; the default test still requires a Started trigger and real BlobCreated runs.

The editable SQL is in [claim-file.sql](../sql/claim-file.sql), [complete-file.sql](../sql/complete-file.sql), and [fail-file.sql](../sql/fail-file.sql). The publisher embeds the canonical files with bound SQL parameters, not string-concatenated filenames. Republish SQL/pipeline changes with:

```powershell
.\scripts\Deploy-EventCopy.ps1 -PublishOnly
```

Publishing stops the trigger briefly, updates only this feature's assets, then verifies subscription/start readiness. Plan a reconciliation window for files arriving during updates; do not assume events during downtime are replayed.

The extra Basic tracking database is always-on and incurs charges, as do ADF activities/copy, Event Grid events, and stored blobs/versions. This feature adds no email, Function App, VM, polling schedule, or separate storage account. Stop the trigger to stop automatic processing; retain the database if replay protection is still needed. Review and remove only this feature's exact resources/rules when retiring the demo.

### References

- [ADF storage event triggers and path parameter mapping](https://learn.microsoft.com/azure/data-factory/how-to-create-event-trigger)
- [Subscribe a trigger to events](https://learn.microsoft.com/rest/api/datafactory/triggers/subscribe-to-events)
- [Enforced perimeter behavior for Storage](https://learn.microsoft.com/azure/storage/common/storage-network-security-perimeter)
- [Perimeter diagnostics and destination requirements](https://learn.microsoft.com/azure/private-link/network-security-perimeter-diagnostic-logs)
- [Event Grid network security and service tags](https://learn.microsoft.com/azure/event-grid/network-security)
- [SQL application locks](https://learn.microsoft.com/sql/relational-databases/system-stored-procedures/sp-getapplock-transact-sql)
- [ADF binary-copy consistency verification](https://learn.microsoft.com/azure/data-factory/copy-activity-data-consistency)
