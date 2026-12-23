# Completeness Check

The `-Completeness` parameter adds a **Completeness** worksheet to the Excel report. For each resource type, the worksheet compares the resources that ARI wrote as detail rows with the resources that Azure Resource Graph returns. It also lists the calls that failed while ARI was running.

## Usage

```powershell
Invoke-ARI -TenantID "00000000-0000-0000-0000-000000000000" -Completeness
```

It works with the scope parameters `-SubscriptionID`, `-ResourceGroup`, `-ManagementGroup`, `-TagKey` and `-TagValue`, and with `-Lite` and `-Automation`. Without the parameter, ARI runs as before.

The check uses the session that ARI uses and sends only read queries. The **Reader** role on the scope is enough for these queries, but they return only what the identity can read. Some of ARI's own REST calls can need more permissions than Reader; if they fail, the worksheet lists them. The check reads five Resource Graph tables (four in Azure Government, without `supportresources`) and the subscription list twice, once before and once after the ARI extraction. After each read, it counts the distinct resource IDs with a second query. If the numbers still differ after three reads, the table counts as not read.

## Reading the worksheet

Start with the **Result** row:

| Result | Meaning |
|--------|---------|
| `NO GAPS FOUND` | Every resource that this identity can see in the compared tables has ARI detail |
| `GAPS FOUND` | At least one type has no detail or only part of it |
| `NOTHING TO COMPARE` | Resource Graph returned zero resources. The scope can be empty, or the identity cannot read it |
| `INCOMPLETE` | A call failed, a subscription could not be confirmed, resources without detail appeared during the run, ARI did not apply the requested scope, or ARI no longer works as the check expects. Read the reasons first |
| `FAILED` | The check itself stopped. The worksheet has the error |

The **Resource types** section has one status per type:

| Status | Meaning |
|--------|---------|
| Match | ARI has detail for exactly the resource IDs that Resource Graph returned for this type. This does not prove that Resource Graph returned every resource |
| Count differs | Some resources are on one side only. The Notes column names up to five |
| Summary only, no detail | ARI read the type, so the Subscriptions worksheet counts it, but no worksheet has detail |
| Excluded by ARI | The ARI query filters the type out, so no worksheet counts it |
| Not collected by ARI | Resource Graph has the type, but ARI did not read it and has no rule that excludes it |
| Changed during run | The difference is explained by resources that appeared or disappeared while ARI was running |
| Cannot compare | One side is missing, has no usable resource ID, comes from a query that failed, or belongs to a subscription that could not be confirmed. This is never a match |

Missed types are the types with the status Summary only, Excluded by ARI or Not collected by ARI.

The counts are distinct resource IDs, not Excel rows, because ARI can write many rows for one resource. A number that the check could not determine is shown as `Unknown` or left empty, never as zero.

The other sections list failed calls (call, subscription, HTTP status or error, affected worksheets), the state of each subscription, and the resources that appeared or disappeared during the run.

## Limitations

- The worksheet covers what the signed-in identity can see in Resource Graph. Resource Graph leaves out resources that the identity cannot read, without an error. The check cannot list them, so never read the result as "all resources".
- Resource Graph does not have every resource type, child resource or data plane object. It can also lag behind Azure Resource Manager for a short time.
- The compared tables are `resources`, `networkresources`, `supportresources`, `recoveryservicesresources` (protected items and backup policies only) and `desktopvirtualizationresources`. In Azure Government, ARI does not read support tickets, so `supportresources` is not compared there. Resource groups, role assignments, policies, Advisor, Defender and cost data are not compared.
- Advisor scores, outages and reservation recommendations come from REST only and are shown as Cannot compare.
- These failures are detected: failed Resource Graph queries, failed REST calls, access tokens that could not be acquired, failed compute SKU calls, answers that are not JSON (for example a block page from a proxy), and REST answers with more pages than ARI reads.
- These failures are not detected: a call that succeeds with less data or an empty body, and an error inside a processing job. A processing error is only visible as missing detail.
- ARI reads only the first 1,000 subscriptions of a management group. It also selects them by display name, so it can include a subscription outside the management group that has the same name. In both cases, the check does not compare and the result is `INCOMPLETE`.
- ARI cannot filter by `-TagValue` without `-TagKey`, or by more than one tag key or tag value. The check does not compare such a run, and the result is `INCOMPLETE`. The same applies if ARI does not escape a quote or backslash in a filter value.
- ARI does not support more than one management group. It stops with an error, so there is no worksheet.
- With a tag filter, Resource Graph can return several rows with the same ID. The results are sorted by ID only, so a row can be skipped between two pages, and removing duplicates cannot bring it back. The check finds this in its own reads with the count of distinct IDs. If it happens in an ARI query, the resource is listed as missing detail.
- The count compares only the number of IDs. If one resource disappears and another appears between the read and the count, or if a skipped row and a deleted resource balance each other, the numbers are equal and the check cannot detect it.
- If a subscription is added to or removed from the scope, or its visibility changes or is unknown, its resources are not listed as appeared or disappeared. The number of changes is then `Unknown` and the result is `INCOMPLETE`.
- If many resources change during the run, the count can differ on every read. The result is then `INCOMPLETE`, although no call failed.
- If ARI stops with an error, for example when a cost query fails with `-IncludeCosts`, there is no worksheet.
- Only resources that appear or disappear are recorded as changes. Property changes are not. A resource that is created and deleted between the two snapshots can be missed.
- The detail count comes from the cache files that ARI uses to write the worksheets. The check confirms that each worksheet exists, but does not read its rows again.
- The worksheet is not listed in the table on the Overview worksheet.

## Dependencies on ARI internals

The check reads the loop names and queries of `Invoke-ARIInventoryLoop`, the report cache files, and the structure of the inventory modules (type filter, `'ID'` field and worksheet name). If one of them changes, the **Checks of ARI internals** section says so, the result is `INCOMPLETE`, and the affected types are shown as Cannot compare.

A new inventory module needs no extra work if it follows `Module-template.tpl` and has `'ID' = $1.id` in its rows. A unit test checks this for every module.

## Tests

The tests use [Pester](https://pester.dev) 5 and simulated data. They do not connect to Azure.

```powershell
Invoke-Pester -Path ./tests
```
