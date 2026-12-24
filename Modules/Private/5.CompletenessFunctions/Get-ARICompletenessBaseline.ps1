<#
.Synopsis
Takes a snapshot of the resource IDs that Resource Graph returns for the ARI scope.

.DESCRIPTION
Invoke-ARI takes one snapshot before and one after its extraction. Comparing both shows resources
that were created or deleted while ARI was reading. Only read queries are used and an error never
stops ARI: it is returned with the snapshot.

.Link
https://github.com/microsoft/ARI/Modules/Private/5.CompletenessFunctions/Get-ARICompletenessBaseline.ps1

.COMPONENT
This PowerShell Module is part of Azure Resource Inventory (ARI).

.NOTES
Version: 3.6.17
First Release Date: 23rd Dec, 2026
Authors: ARI Contributors
#>

function Get-ARICompletenessBaseline {
    Param($Subscriptions, $SubscriptionID, $ResourceGroup, $ManagementGroup, $TagKey, $TagValue, $AzureEnvironment, $RetryDelaySeconds = 5)

    Write-Debug ((get-date -Format 'yyyy-MM-dd_HH_mm_ss')+' - '+'Taking completeness snapshot.')

    $Baseline = [PSCustomObject]@{
        StartTime             = (Get-Date).ToUniversalTime()
        EndTime               = $null
        Items                 = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
        Tables                = [System.Collections.Generic.List[object]]::new()
        SubscriptionIds       = @()
        VisibleSubscriptions  = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        VisibilityError       = ''
        Error                 = ''
    }

    try
        {
            # ARI narrows the subscriptions with the same function
            if (![string]::IsNullOrEmpty($ManagementGroup))
                {
                    $AllIds = @($Subscriptions.id | Where-Object { $_ })
                    $Subscriptions = Get-ARIManagementGroups -ManagementGroup $ManagementGroup -Subscriptions $Subscriptions
                }
            $Baseline.SubscriptionIds = @($Subscriptions.id | Where-Object { $_ })

            if (![string]::IsNullOrEmpty($ManagementGroup))
                {
                    # That function reads only the first 1000 subscriptions and selects them by display name, which is
                    # not unique. Read all pages here and compare the IDs.
                    $Search = Invoke-ARICompletenessSearch -Query (Get-ARICompletenessMemberQuery -ManagementGroup $ManagementGroup) -SubscriptionIds $AllIds -RetryDelaySeconds $RetryDelaySeconds
                    if (!$Search.Complete) { throw ('The subscriptions of the management group could not be confirmed: ' + $Search.Status + ' ' + $Search.Error) }
                    $Lost = @($Search.Rows.subscriptionId | Where-Object { $_ -and $_ -notin $Baseline.SubscriptionIds } | Sort-Object -Unique)
                    if ($Lost.Count -gt 0) { throw ('ARI left out ' + $Lost.Count + ' subscriptions of the management group. ARI reads only the first 1000.') }
                    $Foreign = @($Baseline.SubscriptionIds | Where-Object { $_ -notin $Search.Rows.subscriptionId })
                    if ($Foreign.Count -gt 0) { throw ('ARI also read ' + $Foreign.Count + ' subscriptions outside the management group. ARI selects them by display name, which is not unique.') }
                }

            $Queries = Get-ARICompletenessQuery -SubscriptionID $SubscriptionID -ResourceGroup $ResourceGroup -ManagementGroup $ManagementGroup -TagKey $TagKey -TagValue $TagValue -AzureEnvironment $AzureEnvironment
            foreach ($Query in $Queries)
                {
                    $Search = Invoke-ARICompletenessSearch -Query $Query.Query -SubscriptionIds $Baseline.SubscriptionIds -RetryDelaySeconds $RetryDelaySeconds
                    foreach ($Row in $Search.Rows)
                        {
                            if ([string]::IsNullOrEmpty($Row.id) -or $Baseline.Items.ContainsKey($Row.id)) { continue }
                            $Baseline.Items[$Row.id] = [PSCustomObject]@{
                                id             = [string]$Row.id
                                name           = [string]$Row.name
                                type           = ([string]$Row.type).ToLowerInvariant()
                                kind           = [string]$Row.kind
                                subscriptionId = [string]$Row.subscriptionId
                                table          = $Query.Table
                            }
                        }
                    $Baseline.Tables.Add([PSCustomObject]@{ Table = $Query.Table; LoopName = $Query.LoopName; AriFilter = $Query.AriFilter; Complete = $Search.Complete; Status = $Search.Status; Error = $Search.Error })
                }

            # An empty subscription and a subscription the identity cannot read both return zero resources
            $Search = Invoke-ARICompletenessSearch -Query "resourcecontainers | where type =~ 'microsoft.resources/subscriptions' | project id,subscriptionId | order by id asc" -SubscriptionIds $Baseline.SubscriptionIds -RetryDelaySeconds $RetryDelaySeconds
            foreach ($Row in $Search.Rows) { [void]$Baseline.VisibleSubscriptions.Add([string]$Row.subscriptionId) }
            if (!$Search.Complete) { $Baseline.VisibilityError = ($Search.Status + ' ' + $Search.Error).Trim() }
        }
    catch
        {
            $Baseline.Error = ($_.Exception.Message -replace '\s+', ' ').Trim()
            Write-Debug ((get-date -Format 'yyyy-MM-dd_HH_mm_ss')+' - '+'Completeness snapshot error: ' + $Baseline.Error)
        }

    $Baseline.EndTime = (Get-Date).ToUniversalTime()
    return $Baseline
}
