<#
.Synopsis
Checks that the ARI internals used by the comparison still look as expected.

.DESCRIPTION
The comparison depends on the Resource Graph loop names, the type exclusion clause, the cache files
and the structure of the inventory modules. Blocking problems make every type 'Cannot compare'.
Other problems are reported and make the result incomplete.

.Link
https://github.com/microsoft/ARI/Modules/Private/5.CompletenessFunctions/Test-ARICompletenessContract.ps1

.COMPONENT
This PowerShell Module is part of Azure Resource Inventory (ARI).

.NOTES
Version: 3.6.17
First Release Date: 23rd Dec, 2026
Authors: ARI Contributors
#>

function Test-ARICompletenessContract {
    Param($Tracking, $Baseline, $ModuleMap, $Detail, $ExtractedTypes, $SkipAPIs)

    $Blocking = [System.Collections.Generic.List[string]]::new()
    $Warnings = [System.Collections.Generic.List[string]]::new()
    $ExcludedTypes = @()
    $ScopeDiffers = $false

    if (!$Tracking -or $Tracking.Queries.Count -eq 0)
        {
            $Blocking.Add('No ARI Resource Graph query was recorded. Invoke-ARIInventoryLoop may have changed.')
        }
    else
        {
            foreach ($Table in $Baseline.Tables)
                {
                    $Query = $Tracking.Queries | Where-Object { $_.LoopName -eq $Table.LoopName } | Select-Object -First 1
                    if (!$Query)
                        {
                            $Blocking.Add("ARI did not run the expected Resource Graph loop '$($Table.LoopName)'.")
                            continue
                        }
                    if ($Query.Query -notmatch ('^\s*' + $Table.Table + '\b'))
                        {
                            $Blocking.Add("The ARI loop '$($Table.LoopName)' no longer reads the table '$($Table.Table)'.")
                        }
                    # The filter has to be complete: the next thing after it is another operator or the end
                    if ($Table.AriFilter -and $Query.Query -notmatch ([regex]::Escape($Table.AriFilter) + '\s*(\||$)'))
                        {
                            $ScopeDiffers = $true
                            $Blocking.Add("The ARI loop '$($Table.LoopName)' does not apply the requested scope. Expected in its query: $($Table.AriFilter)")
                        }
                    if (Compare-Object -ReferenceObject @(@($Query.Subscriptions) + '') -DifferenceObject @(@($Baseline.SubscriptionIds) + ''))
                        {
                            $Blocking.Add("The ARI loop '$($Table.LoopName)' used other subscriptions than the comparison.")
                        }
                }

            $MainQuery = $Tracking.Queries | Where-Object { $_.LoopName -eq 'Resources' } | Select-Object -First 1
            $Clause = [regex]::Match([string]$MainQuery.Query, 'where\s+type\s+!in~?\s*\(([^)]*)\)', 'IgnoreCase')
            if ($Clause.Success)
                {
                    $ExcludedTypes = @([regex]::Matches($Clause.Groups[1].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value.ToLowerInvariant() })
                }
            elseif ($MainQuery)
                {
                    $Warnings.Add("The list of types that ARI excludes was not found in its query. Excluded types are shown as 'Not collected by ARI'.")
                }
        }

    if (@($ModuleMap).Count -eq 0) { $Blocking.Add('No inventory module was found.') }
    foreach ($Module in $ModuleMap)
        {
            if ($Module.Problem) { $Warnings.Add("Module '$($Module.Module)' does not have the expected structure: $($Module.Problem).") }
        }

    foreach ($Message in $Detail.Errors) { $Blocking.Add($Message) }
    foreach ($Name in $Detail.ModulesWithoutId) { $Warnings.Add("Module '$Name' wrote rows without a resource ID. Its types cannot be compared.") }
    foreach ($Name in $Detail.MissingWorksheets) { $Warnings.Add("Module '$Name' produced rows, but its worksheet is not in the workbook.") }

    $DetailTypes = @($ModuleMap.DetailTypes)
    if ($Detail.CacheFiles -eq 0 -and @($ExtractedTypes | Where-Object { $_ -in $DetailTypes }).Count -gt 0)
        {
            $Blocking.Add('ARI read supported resources but no report cache file was found.')
        }

    if ($Tracking -and !$SkipAPIs -and $Tracking.RestCalls -eq 0 -and @($Tracking.Failures | Where-Object { $_.Call -like 'Access token*' }).Count -eq 0)
        {
            $Warnings.Add('No REST call was recorded, so failed REST calls cannot be detected.')
        }

    return [PSCustomObject]@{ Blocking = $Blocking; Warnings = $Warnings; ExcludedTypes = $ExcludedTypes; ScopeDiffers = $ScopeDiffers }
}
