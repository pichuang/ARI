<#
.Synopsis
Turns the comparison into the sections of the Completeness worksheet.

.DESCRIPTION
Builds the overall result, the summary, the failed calls, the subscriptions and the list of what
the check cannot see. A failure always leads to an incomplete result, never to an empty section.

.Link
https://github.com/microsoft/ARI/Modules/Private/5.CompletenessFunctions/Get-ARICompletenessReportData.ps1

.COMPONENT
This PowerShell Module is part of Azure Resource Inventory (ARI).

.NOTES
Version: 3.6.17
First Release Date: 23rd Dec, 2026
Authors: ARI Contributors
#>

function Get-ARICompletenessReportData {
    Param($Before, $After, $Comparison, $Contract, $Tracking, $Detail, $Subscriptions, $SubscriptionID, $ResourceGroup, $ManagementGroup, $TagKey, $TagValue, $SkipAPIs, $AzureEnvironment)

    $SubscriptionNames = @{}
    foreach ($Subscription in $Subscriptions) { if ($Subscription.id) { $SubscriptionNames[[string]$Subscription.id] = [string]$Subscription.name } }

    <######################################################## FAILED CALLS #######################################################################>

    $AriFailures = @($Tracking.Failures)
    $CheckFailures = [System.Collections.Generic.List[object]]::new()
    foreach ($Snapshot in @(@{ Name = 'before ARI'; Data = $Before }, @{ Name = 'after ARI'; Data = $After }))
        {
            $Failed = @($Snapshot.Data.Tables | Where-Object { !$_.Complete } | ForEach-Object { @{ Call = $_.Table; Status = $_.Status; Error = $_.Error } })
            if ($Snapshot.Data.VisibilityError) { $Failed += @{ Call = 'resourcecontainers'; Status = ''; Error = $Snapshot.Data.VisibilityError } }
            if ($Snapshot.Data.Error) { $Failed += @{ Call = 'snapshot'; Status = ''; Error = $Snapshot.Data.Error } }
            foreach ($Item in $Failed)
                {
                    $CheckFailures.Add([PSCustomObject]@{ Source = 'Completeness check'; Call = 'Resource Graph ' + $Item.Call + ' (' + $Snapshot.Name + ')'; Subscription = 'All in scope'; Status = $Item.Status; Error = $Item.Error; Table = 'Completeness' })
                }
        }

    $Failures = foreach ($Group in (@($AriFailures) + @($CheckFailures) | Group-Object -Property Source, Call, Subscription, Status, Error, Table))
        {
            $First = $Group.Group[0]
            $Name = $SubscriptionNames[$First.Subscription]
            [PSCustomObject]@{
                Source       = $First.Source
                Call         = $First.Call
                Subscription = if ($Name) { $Name + ' (' + $First.Subscription + ')' } else { $First.Subscription }
                Status       = $First.Status
                Error        = if ($First.Error.Length -gt 500) { $First.Error.Substring(0, 500) + '...' } else { $First.Error }
                Table        = $First.Table
                Count        = $Group.Count
            }
        }
    $Failures = @($Failures)

    <######################################################## SUBSCRIPTIONS #######################################################################>

    # Without detail for one type, a sum of detail is not known
    $Comparable = $Comparison.BaselineComplete -and $Contract.Blocking.Count -eq 0
    $NotComparable = @($Comparison.Types | Where-Object { $_.Status -eq 'Cannot compare' })
    $DetailKnown = $Comparable -and @($NotComparable | Where-Object { $_.ArgCount -gt 0 }).Count -eq 0

    $ArgBySubscription = $After.Items.Values | Group-Object -Property subscriptionId -AsHashTable -AsString
    if (!$ArgBySubscription) { $ArgBySubscription = @{} }
    $SubscriptionRows = [System.Collections.Generic.List[object]]::new()
    $Unconfirmed = 0
    foreach ($Id in $After.SubscriptionIds)
        {
            $Items = @($ArgBySubscription[[string]$Id] | Where-Object { $_ })
            $Count = $Items.Count
            $State = if ($After.Error) { 'Unknown: the snapshot failed' }
                elseif ($After.VisibilityError) { 'Unknown: the visibility query failed' }
                elseif (!$After.VisibleSubscriptions.Contains([string]$Id)) { 'Not visible in Resource Graph: the identity may have no permission' }
                elseif (!$Comparison.BaselineComplete) { 'Unknown: at least one Resource Graph table was not read' }
                elseif ($Count -eq 0) { 'Visible, zero resources returned: empty, filtered by the scope, or hidden by permissions' }
                else { 'Visible' }
            $Confirmed = $State -notlike 'Unknown*' -and $State -notlike 'Not visible*'
            if (!$Confirmed) { $Unconfirmed++ }
            # Zero is only a number when the subscription is confirmed
            $CountKnown = $Comparison.BaselineComplete -and ($Confirmed -or $Count -gt 0)
            $SubscriptionRows.Add([PSCustomObject]@{
                Name        = $SubscriptionNames[[string]$Id]
                ID          = [string]$Id
                ArgCount    = if ($CountKnown) { $Count } else { 'Unknown' }
                DetailCount = if ($CountKnown -and $DetailKnown) { @($Items | Where-Object { $Detail.Ids.Contains($_.id) }).Count } else { 'Unknown' }
                State       = $State
            })
        }
    foreach ($Id in ($SubscriptionID | Where-Object { $_ -and !$SubscriptionNames.ContainsKey([string]$_) }))
        {
            $Unconfirmed++
            $SubscriptionRows.Add([PSCustomObject]@{ Name = ''; ID = [string]$Id; ArgCount = 'Unknown'; DetailCount = 'Unknown'; State = 'Requested, but not returned to this identity: wrong ID or no permission' })
        }
    if ($SubscriptionRows.Count -eq 0)
        {
            $Unconfirmed++
            $SubscriptionRows.Add([PSCustomObject]@{ Name = ''; ID = ''; ArgCount = 'Unknown'; DetailCount = 'Unknown'; State = $(if ($After.Error) { 'Unknown: the snapshot failed' } else { 'No subscription was returned to this identity: sign-in failed or no permission' }) })
        }

    <######################################################## SUMMARY #######################################################################>

    $InArg = @($Comparison.Types | Where-Object { $_.ArgCount -gt 0 })
    $MissedTypes = @($InArg | Where-Object { $_.Status -in 'Summary only, no detail', 'Excluded by ARI', 'Not collected by ARI' })
    $DifferentTypes = @($Comparison.Types | Where-Object { $_.Status -eq 'Count differs' })
    # Extra detail of a deleted resource is fine, missing detail is not
    $ChangedTypes = @($InArg | Where-Object { $_.Status -eq 'Changed during run' -and $_.Matched -lt $_.ArgCount })
    $ArgTotal = [int]($InArg | Measure-Object -Property ArgCount -Sum).Sum
    $MatchedTotal = [int]($InArg | Measure-Object -Property Matched -Sum).Sum

    $Coverage = if (!$DetailKnown) { 'Not calculated: the comparison is incomplete' }
        elseif ($Unconfirmed -gt 0) { 'Not calculated: at least one subscription could not be confirmed' }
        elseif ($ArgTotal -eq 0) { 'Not calculated: Resource Graph returned zero resources' }
        else { ([math]::Floor(1000 * $MatchedTotal / $ArgTotal) / 10).ToString('0.0', [cultureinfo]::InvariantCulture) + '%' }

    $Reasons = @(
        if ($Contract.ScopeDiffers) { 'ARI does not apply the requested scope as expected, see Checks of ARI internals' }
        elseif ($Contract.Blocking.Count -gt 0) { 'ARI internals are not as expected' }
        if (!$Comparison.BaselineComplete) { 'the Resource Graph comparison data is incomplete' }
        elseif (!$Before.Error -and @($Before.Tables | Where-Object { !$_.Complete }).Count -eq 0) { }
        else { 'the first snapshot failed, so changes during the run are unknown' }
        if ($Before.VisibilityError) { 'the first visibility query failed' }
        if ($Comparison.ScopeChanged) { 'the subscriptions in scope or their visibility changed between the snapshots' }
        if ($AriFailures.Count -gt 0) { [string]$AriFailures.Count + ' ARI calls failed' }
        if ($Unconfirmed -gt 0) { [string]$Unconfirmed + ' subscriptions could not be confirmed' }
        if ($Contract.Blocking.Count -eq 0 -and $Contract.Warnings.Count -gt 0) { 'some checks reported a problem' }
        if ($Comparable -and $ChangedTypes.Count -gt 0) { [string]$ChangedTypes.Count + ' types changed during the run and lack detail' }
    )
    $Result = if ($Reasons.Count -gt 0) { 'INCOMPLETE: ' + ($Reasons -join '; ') + $(if ($Comparable -and ($MissedTypes.Count -gt 0 -or $DifferentTypes.Count -gt 0)) { '. GAPS FOUND as well: see Resource types' }) }
        elseif ($ArgTotal -eq 0) { 'NOTHING TO COMPARE: Resource Graph returned zero resources. This does not prove that the scope is empty.' }
        elseif ($MissedTypes.Count -gt 0 -or $DifferentTypes.Count -gt 0) { 'GAPS FOUND: ARI has no or partial detail for some visible resource types' }
        else { 'NO GAPS FOUND among the resources that this identity can see in Resource Graph' }

    $Scope = @(
        if ($After.Error -and @($After.SubscriptionIds).Count -eq 0) { 'unknown number of subscriptions' } else { [string]@($After.SubscriptionIds).Count + ' subscription(s)' }
        if (![string]::IsNullOrEmpty($ManagementGroup)) { 'management group ' + ($ManagementGroup -join ', ') }
        if (![string]::IsNullOrEmpty($ResourceGroup)) { 'resource groups ' + ($ResourceGroup -join ', ') }
        if (![string]::IsNullOrEmpty($TagKey)) { 'tag key ' + ($TagKey -join ', ') }
        if (![string]::IsNullOrEmpty($TagValue)) { 'tag value ' + ($TagValue -join ', ') }
    ) -join '; '

    # Zero returned resources is not a number when a subscription could not be confirmed
    $Returned = { Param($Value) if (!$Comparison.BaselineComplete) { 'Unknown: a Resource Graph query failed' } elseif ($Unconfirmed -gt 0 -and $ArgTotal -eq 0) { 'Unknown: at least one subscription could not be confirmed' } else { $Value } }
    # Types that cannot be compared and subscriptions that are not confirmed can hide more of these
    $AtLeast = { Param($Value) if ($DetailKnown -and $Unconfirmed -eq 0) { $Value } elseif ($Comparable -and $Value -gt 0) { 'At least ' + $Value } else { 'Unknown: the comparison is incomplete' } }
    $Time = { Param($Value) if ($Value) { $Value.ToString('yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture) } else { 'Unknown' } }
    $Summary = [ordered]@{
        'Result'                                                = $Result
        'Resources visible in Resource Graph'                   = & $Returned $ArgTotal
        'Of these, resources with ARI detail'                   = if ($DetailKnown) { & $Returned $MatchedTotal } else { 'Unknown: the comparison is incomplete' }
        'Detail coverage of visible resources'                  = $Coverage
        'Resource types visible in Resource Graph'              = & $Returned $InArg.Count
        'Missed types (no detail in ARI)'                       = & $AtLeast $MissedTypes.Count
        'Types with partial or different detail'                = & $AtLeast $DifferentTypes.Count
        'Types that cannot be compared'                         = if ($Comparison.BaselineComplete) { $NotComparable.Count } elseif ($NotComparable.Count -gt 0) { 'At least ' + $NotComparable.Count } else { 'Unknown: a Resource Graph query failed' }
        'Failed ARI calls'                                      = if ($Tracking.Queries.Count -eq 0 -and $AriFailures.Count -eq 0) { 'Unknown: the ARI calls were not recorded' } else { $AriFailures.Count }
        'Failed calls of this check'                            = $CheckFailures.Count
        'ARI REST calls checked'                                = [string][int]$Tracking.RestCalls + $(if ($SkipAPIs) { ' (REST inventory was skipped: SkipAPIs, Automation or Cloud Shell)' })
        'Resources that appeared or disappeared during the run' = if ($Comparison.ChangesKnown) { $Comparison.Changes.Count } else { 'Unknown: the snapshots are incomplete or do not cover the same subscriptions' }
        'Scope'                                                 = $Scope
        'First snapshot (UTC)'                                  = (& $Time $Before.StartTime) + ' to ' + (& $Time $Before.EndTime)
        'Second snapshot (UTC)'                                 = (& $Time $After.StartTime) + ' to ' + (& $Time $After.EndTime)
    }

    <######################################################## LIMITS #######################################################################>

    $Limits = @(
        'This sheet covers what the signed-in identity can see in Resource Graph. It does not cover every resource that exists.'
        'The comparison per resource type uses only the resources that Resource Graph returned. Match does not prove that every resource was returned.'
        'Resource Graph silently leaves out resources that the identity cannot read. This check cannot list or count them.'
        'Resource Graph does not have every resource type, child resource or data plane object, for example blobs, secrets and database contents.'
        'Resource Graph can lag behind Azure Resource Manager for a short time after a change.'
        'Compared tables: ' + ($After.Tables.Table -join ', ') + '. From recoveryservicesresources only protected items and backup policies are compared.'
        'Subscriptions, resource groups, role assignments, policies, Advisor and Defender data and costs are not compared.'
        'A call that succeeds but returns less data because of missing permissions cannot be detected as failed.'
        'Property changes during the run are not recorded. Resources created and deleted between the two snapshots can be missed.'
        if (![string]::IsNullOrEmpty($ResourceGroup) -and (![string]::IsNullOrEmpty($TagKey) -or ![string]::IsNullOrEmpty($TagValue))) { 'ARI ignores the tag filter when a resource group is given. This check does the same.' }
        elseif (![string]::IsNullOrEmpty($TagKey) -or ![string]::IsNullOrEmpty($TagValue)) { 'ARI does not apply the tag filter to desktopvirtualizationresources. This check does the same.' }
        if ($AzureEnvironment -eq 'AzureUSGovernment') { 'ARI does not read support tickets in this cloud.' }
    )

    $Checks = @(
        foreach ($Message in $Contract.Blocking) { 'BLOCKING: ' + $Message }
        foreach ($Message in $Contract.Warnings) { 'WARNING: ' + $Message }
        if ($Contract.Blocking.Count + $Contract.Warnings.Count -eq 0) { 'OK: the ARI internals used by this check are as expected.' }
    )

    # No detail found is only a No when the detail of the type is usable
    $UnknownTypes = @($NotComparable.Type)
    $Changes = @($Comparison.Changes | Select-Object -Property Change, Type, Name, ID, @{ Name = 'InDetail'; Expression = { if ($_.InDetail) { 'Yes' } elseif ($_.Type -in $UnknownTypes) { 'Unknown' } else { 'No' } } })

    $Order = @{ 'Not collected by ARI' = 0; 'Excluded by ARI' = 1; 'Summary only, no detail' = 2; 'Count differs' = 3; 'Cannot compare' = 4; 'Changed during run' = 5; 'Match' = 6 }

    return [PSCustomObject]@{
        Result        = $Result
        Summary       = $Summary
        Limits        = $Limits
        Checks        = $Checks
        Types         = @($Comparison.Types | Sort-Object -Property @{ Expression = { $Order[$_.Status] } }, @{ Expression = { $_.ArgCount }; Descending = $true }, Type)
        Failures      = $Failures
        Subscriptions = $SubscriptionRows
        Changes       = $Changes
        ChangesKnown  = $Comparison.ChangesKnown
        SkipAPIs      = [bool]$SkipAPIs
    }
}
