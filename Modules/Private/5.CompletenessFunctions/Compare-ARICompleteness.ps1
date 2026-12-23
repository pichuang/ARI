<#
.Synopsis
Compares the ARI detail rows with Resource Graph per resource type.

.DESCRIPTION
Works on sets of resource IDs, so two sets of the same size with other members do not match.
Has no side effects and makes no calls.

.Link
https://github.com/microsoft/ARI/Modules/Private/5.CompletenessFunctions/Compare-ARICompleteness.ps1

.COMPONENT
This PowerShell Module is part of Azure Resource Inventory (ARI).

.NOTES
Version: 3.6.17
First Release Date: 23rd Dec, 2026
Authors: ARI Contributors
#>

function Compare-ARICompleteness {
    Param($Before, $After, $ExtractedResources, $Detail, $ModuleMap, $Contract, $Tracking)

    # Types that ARI reads through REST and that the compared Resource Graph tables do not have
    $RestOnlyTypes = 'microsoft.advisor/advisorscore', 'microsoft.resourcehealth/events', 'microsoft.consumption/reservationrecommendations'

    $NewSet = { ,[System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase) }
    $Types = @{}
    $GetType = {
        Param($Name)
        if (!$Types.ContainsKey($Name))
            {
                $Types[$Name] = @{ Arg = & $NewSet; Detail = & $NewSet; Extracted = & $NewSet; Before = & $NewSet; Tables = & $NewSet }
            }
        $Types[$Name]
    }

    $KnownTypes = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($Item in $After.Items.Values)
        {
            $Entry = & $GetType $Item.type
            [void]$Entry.Arg.Add($Item.id)
            [void]$Entry.Tables.Add($Item.table)
            $KnownTypes[$Item.id] = $Item.type
        }
    foreach ($Item in $Before.Items.Values)
        {
            $Entry = & $GetType $Item.type
            [void]$Entry.Before.Add($Item.id)
            [void]$Entry.Tables.Add($Item.table)
            $KnownTypes[$Item.id] = $Item.type
        }
    foreach ($Item in $ExtractedResources)
        {
            # ARI adds its own objects, such as ARI/VM/SKU, which have no ID
            if ($Item.id -isnot [string] -or $Item.type -isnot [string]) { continue }
            $Name = $Item.type.ToLowerInvariant()
            [void](& $GetType $Name).Extracted.Add($Item.id)
            $KnownTypes[$Item.id] = $Name
        }
    foreach ($Id in $Detail.Ids)
        {
            $Name = $KnownTypes[$Id]
            if (!$Name) { $Name = Get-ARICompletenessIdType -Id $Id }
            if (!$Name) { $Name = 'unknown' }
            [void](& $GetType $Name).Detail.Add($Id)
        }

    $TableState = @{}
    foreach ($Table in $After.Tables)
        {
            $TableState[$Table.Table] = @{
                After  = $Table.Complete
                Before = [bool]($Before.Tables | Where-Object { $_.Table -eq $Table.Table }).Complete
                Error  = ($Table.Status + ' ' + $Table.Error).Trim()
                Loop   = $Table.LoopName
            }
        }
    $AllAfterComplete = !$After.Error -and $After.Tables.Count -gt 0 -and @($After.Tables | Where-Object { !$_.Complete }).Count -eq 0

    # A resource only appears or disappears when its subscription was in scope and visible in both snapshots
    $BeforeIds = & $NewSet
    $AfterIds = & $NewSet
    foreach ($Id in $Before.SubscriptionIds) { [void]$BeforeIds.Add([string]$Id) }
    foreach ($Id in $After.SubscriptionIds) { [void]$AfterIds.Add([string]$Id) }
    $SnapshotsRead = !$Before.Error -and !$After.Error -and !$Before.VisibilityError -and !$After.VisibilityError
    $ScopeChanged = $SnapshotsRead -and (!$BeforeIds.SetEquals($AfterIds) -or !$Before.VisibleSubscriptions.SetEquals($After.VisibleSubscriptions))
    $SameSubscriptions = & $NewSet
    if ($SnapshotsRead)
        {
            foreach ($Id in $BeforeIds)
                {
                    if ($AfterIds.Contains($Id) -and $Before.VisibleSubscriptions.Contains($Id) -and $After.VisibleSubscriptions.Contains($Id)) { [void]$SameSubscriptions.Add($Id) }
                }
        }
    $SubscriptionsKnown = $SnapshotsRead -and $SameSubscriptions.SetEquals($BeforeIds) -and $SameSubscriptions.SetEquals($AfterIds)
    $ChangesKnown = $SubscriptionsKnown -and $AllAfterComplete -and $Before.Tables.Count -gt 0 -and @($Before.Tables | Where-Object { !$_.Complete }).Count -eq 0

    # Only tables read completely in both snapshots can show changes
    $Changes = [System.Collections.Generic.List[object]]::new()
    $Changed = & $NewSet
    foreach ($Pair in @(@{ From = $Before; To = $After; Text = 'Appeared during the run' }, @{ From = $After; To = $Before; Text = 'Disappeared during the run' }))
        {
            foreach ($Item in $Pair.To.Items.Values)
                {
                    $State = $TableState[$Item.table]
                    if (!$State.After -or !$State.Before -or $Pair.From.Items.ContainsKey($Item.id) -or !$SameSubscriptions.Contains($Item.subscriptionId)) { continue }
                    [void]$Changed.Add($Item.id)
                    $Changes.Add([PSCustomObject]@{ Change = $Pair.Text; Type = $Item.type; Name = $Item.name; InDetail = $Detail.Ids.Contains($Item.id); ID = $Item.id })
                }
        }

    $GetNames = {
        Param($Ids)
        $Names = foreach ($Id in ($Ids | Sort-Object | Select-Object -First 5))
            {
                $Item = $After.Items[$Id]
                if ($Item.kind) { $Item.name + ' [' + $Item.kind + ']' } elseif ($Item) { $Item.name } else { $Id.Split('/')[-1] }
            }
        ($Names -join ', ') + $(if (@($Ids).Count -gt 5) { ', ...' })
    }

    $FailedLoops = @($Tracking.Queries | Where-Object { $_.Failed } | ForEach-Object { $_.LoopName })

    $Rows = foreach ($Name in ($Types.Keys | Sort-Object))
        {
            $Entry = $Types[$Name]
            $Writers = @($ModuleMap | Where-Object { $Name -in $_.DetailTypes })
            $Readers = @($ModuleMap | Where-Object { $Name -in $_.ReadTypes })
            # When a type is in several tables, the table with the worst state decides
            $State = @($Entry.Tables | ForEach-Object { $TableState[$_] } | Sort-Object { if (!$_.After) { 0 } elseif ($_.Loop -in $FailedLoops) { 1 } elseif (!$_.Before) { 2 } else { 3 } })[0]
            $Missing = @($Entry.Arg | Where-Object { !$Entry.Detail.Contains($_) })
            $Extra = @($Entry.Detail | Where-Object { !$Entry.Arg.Contains($_) })
            $StableMissing = @($Missing | Where-Object { !$Changed.Contains($_) })
            $StableExtra = @($Extra | Where-Object { !$Changed.Contains($_) })
            # A module without a traceable 'ID' field has no DetailTypes, so its ReadTypes are used
            # Resource Graph cannot tell whether these exist when their subscription is not confirmed
            $UnconfirmedExtra = @($StableExtra | Where-Object { $_ -match '^/subscriptions/([^/]+)' -and $AfterIds.Contains($Matches[1]) -and ($After.VisibilityError -or !$After.VisibleSubscriptions.Contains($Matches[1])) })
            $NoIdModules = @($ModuleMap | Where-Object { $_.Module -in $Detail.ModulesWithoutId -and $Name -in $(if (@($_.DetailTypes).Count -gt 0) { $_.DetailTypes } else { $_.ReadTypes }) })
            $Notes = [System.Collections.Generic.List[string]]::new()

            $ArgCount = $Entry.Arg.Count
            $DetailCount = $Entry.Detail.Count

            if ($Contract.Blocking.Count -gt 0)
                {
                    $Status = 'Cannot compare'
                    $DetailCount = $null
                    $Notes.Add('The comparison is blocked. See Checks.')
                }
            elseif ($Name -in $RestOnlyTypes)
                {
                    $Status = 'Cannot compare'
                    $ArgCount = $null
                    $Notes.Add('ARI reads this through REST. The compared Resource Graph tables do not have it.')
                }
            elseif ($After.Error -or ($State -and !$State.After) -or (!$State -and !$AllAfterComplete))
                {
                    $Status = 'Cannot compare'
                    $ArgCount = $null
                    $Reason = if ($After.Error) { $After.Error } elseif ($State) { $State.Error } else { 'at least one table was not read' }
                    $Notes.Add('The Resource Graph comparison query failed: ' + $Reason)
                }
            elseif ($State -and $State.Loop -in $FailedLoops)
                {
                    $Status = 'Cannot compare'
                    $DetailCount = $null
                    $Notes.Add("ARI's own query for this table failed, so its data can be partial or missing.")
                }
            elseif ($NoIdModules.Count -gt 0)
                {
                    $Status = 'Cannot compare'
                    $DetailCount = $null
                    $Notes.Add('Rows without a resource ID in module ' + ($NoIdModules.Module -join ', ') + '.')
                }
            elseif ($ArgCount -eq 0 -and $DetailCount -eq 0 -and $Entry.Extracted.Count -eq 0)
                {
                    # Only in the first snapshot
                    if (@($Entry.Before | Where-Object { !$Changed.Contains($_) }).Count -eq 0) { $Status = 'Changed during run' }
                    else
                        {
                            $Status = 'Cannot compare'
                            $ArgCount = $null
                            $Notes.Add('Only in the first snapshot, but the snapshots do not cover the same subscriptions or tables.')
                        }
                }
            elseif ($Missing.Count -eq 0 -and $Extra.Count -eq 0 -and $ArgCount -gt 0) { $Status = 'Match' }
            elseif ($Name -in $Contract.ExcludedTypes -and $DetailCount -eq 0)
                {
                    $Status = 'Excluded by ARI'
                    $Notes.Add('The ARI query filters this type out. No worksheet counts it.')
                }
            elseif ($StableMissing.Count -eq 0 -and $UnconfirmedExtra.Count -gt 0 -and $UnconfirmedExtra.Count -eq $StableExtra.Count)
                {
                    $Status = 'Cannot compare'
                    $ArgCount = $null
                    $Notes.Add('ARI has detail that Resource Graph did not return, but the subscription could not be confirmed.')
                }
            elseif ($StableMissing.Count -eq 0 -and $StableExtra.Count -eq 0) { $Status = 'Changed during run' }
            elseif ($DetailCount -eq 0 -and $Entry.Extracted.Count -gt 0)
                {
                    $Status = 'Summary only, no detail'
                    if ($Writers.Count -gt 0)
                        {
                            $Notes.Add('ARI read ' + $Entry.Extracted.Count + ' and module ' + ($Writers.Module -join ', ') + ' should write detail, but no row was found. A filter in the module or a failed processing job can cause this.')
                        }
                    elseif ($Readers.Count -gt 0)
                        {
                            $Notes.Add('Only used to enrich the rows of module ' + ($Readers.Module -join ', ') + '.')
                        }
                    else { $Notes.Add('No ARI module writes detail for this type.') }
                }
            elseif ($DetailCount -eq 0)
                {
                    $Status = 'Not collected by ARI'
                    $Notes.Add('Resource Graph returns this type, but it is not in the data that ARI read.')
                }
            else
                {
                    $Status = 'Count differs'
                    if ($StableMissing.Count -gt 0) { $Notes.Add('Not in detail (' + $StableMissing.Count + '): ' + (& $GetNames $StableMissing) + '.') }
                    if ($StableExtra.Count -gt 0) { $Notes.Add('In detail but not in Resource Graph (' + $StableExtra.Count + '): ' + (& $GetNames $StableExtra) + '. Data that ARI reads through REST covers the whole subscription and ignores resource group and tag filters.') }
                }

            if ($Status -in 'Count differs', 'Summary only, no detail')
                {
                    $Filter = @($Writers | ForEach-Object { $_.Filters[$Name] } | Where-Object { $_ } | Sort-Object -Unique) -join ' | '
                    if ($Filter.Length -gt 300) { $Filter = $Filter.Substring(0, 300) + '...' }
                    if ($Filter) { $Notes.Add('Module filter: ' + $Filter) }
                }
            if ($Status -eq 'Match' -and $After.VisibilityError) { $Notes.Add('Only for the resources that were returned: the visibility of the subscriptions is unknown.') }
            if ($Status -notin 'Match', 'Cannot compare')
                {
                    $ChangedCount = @(@($Missing) + @($Extra) | Where-Object { $Changed.Contains($_) }).Count
                    if ($ChangedCount -gt 0) { $Notes.Add([string]$ChangedCount + ' of the differences appeared or disappeared during the run.') }
                    if ($State -and !$State.Before) { $Notes.Add('Changes during the run are unknown because the first snapshot failed.') }
                    elseif (!$SubscriptionsKnown) { $Notes.Add('Changes during the run are unknown for at least one subscription.') }
                }

            $Worksheets = @($Writers.Worksheet | Where-Object { $_ } | Sort-Object -Unique)
            [PSCustomObject]@{
                Type        = $Name
                ArgCount    = $ArgCount
                DetailCount = $DetailCount
                Difference  = if ($null -ne $ArgCount -and $null -ne $DetailCount) { $ArgCount - $DetailCount } else { $null }
                Status      = $Status
                Worksheets  = if ($Worksheets.Count -gt 5) { ($Worksheets[0..4] -join ', ') + ', ...' } else { $Worksheets -join ', ' }
                Notes       = $Notes -join ' '
                Matched     = $Entry.Arg.Count - $Missing.Count
            }
        }

    return [PSCustomObject]@{ Types = @($Rows); Changes = $Changes; BaselineComplete = $AllAfterComplete; ChangesKnown = $ChangesKnown; ScopeChanged = $ScopeChanged }
}
