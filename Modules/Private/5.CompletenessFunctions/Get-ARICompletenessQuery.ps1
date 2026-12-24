<#
.Synopsis
Builds the Resource Graph queries of the completeness baseline.

.DESCRIPTION
Uses the same tables and the same filter precedence as Start-ARIGraphExtraction (resource group,
then tags, then management group) but none of its type exclusions. Several tag keys or values are
matched as a list. AriFilter is the filter text that the ARI query of the table must have to select the
same resources. Test-ARICompletenessContract looks for it, so a query that ARI builds differently (a tag
value without a key, several tag keys or values) is never compared.

.Link
https://github.com/microsoft/ARI/Modules/Private/5.CompletenessFunctions/Get-ARICompletenessQuery.ps1

.COMPONENT
This PowerShell Module is part of Azure Resource Inventory (ARI).

.NOTES
Version: 3.6.17
First Release Date: 23rd Dec, 2026
Authors: ARI Contributors
#>

function ConvertTo-ARICompletenessList {
    Param($Values)
    "('" + ((@($Values) | ForEach-Object { ([string]$_).Replace('\', '\\').Replace("'", "\'") }) -join "','") + "')"
}

# Subscriptions below a management group. Has one row per matching ancestor.
function Get-ARICompletenessMemberQuery {
    Param($ManagementGroup)
    "resourcecontainers | where type == 'microsoft.resources/subscriptions' | mv-expand managementGroupParent = properties.managementGroupAncestorsChain | where tostring(managementGroupParent.name) in~ " + (ConvertTo-ARICompletenessList $ManagementGroup) + ' | project id,subscriptionId | order by id asc'
}

function Get-ARICompletenessQuery {
    Param($SubscriptionID, $ResourceGroup, $ManagementGroup, $TagKey, $TagValue, $AzureEnvironment)

    $ToList = { Param($Values) ConvertTo-ARICompletenessList $Values }

    $RGFilter = ''
    $TagFilter = ''
    $MGFilter = ''
    $AriFilter = ''
    $AriEquals = { Param($Field, $Values) if (@($Values).Count -eq 1) { $Field + ' =~ ' + (& $ToList $Values).Trim('(', ')') } else { $Field + ' in~ ' + (& $ToList $Values) } }
    if (![string]::IsNullOrEmpty($ResourceGroup) -and ![string]::IsNullOrEmpty($SubscriptionID))
        {
            $RGFilter = '| where resourceGroup in~ ' + (& $ToList $ResourceGroup)
            $AriFilter = $RGFilter
        }
    elseif (![string]::IsNullOrEmpty($TagKey) -or ![string]::IsNullOrEmpty($TagValue))
        {
            $Conditions = @(
                if (![string]::IsNullOrEmpty($TagKey)) { 'tagKey in~ ' + (& $ToList $TagKey) }
                if (![string]::IsNullOrEmpty($TagValue)) { 'tagValue in~ ' + (& $ToList $TagValue) }
            )
            $TagFilter = '| where isnotempty(tags) | mvexpand tags | extend tagKey = tostring(bag_keys(tags)[0]) | extend tagValue = tostring(tags[tagKey]) | where ' + ($Conditions -join ' and ')
            $AriFilter = '| where ' + (@(
                if (![string]::IsNullOrEmpty($TagKey)) { & $AriEquals 'tagKey' $TagKey }
                if (![string]::IsNullOrEmpty($TagValue)) { & $AriEquals 'tagValue' $TagValue }
            ) -join ' and ')
        }
    elseif (![string]::IsNullOrEmpty($ManagementGroup))
        {
            $MGFilter = "| join kind=inner (resourcecontainers | where type == 'microsoft.resources/subscriptions' | mv-expand managementGroupParent = properties.managementGroupAncestorsChain | where tostring(managementGroupParent.name) in~ " + (& $ToList $ManagementGroup) + ' | project subscriptionId) on subscriptionId'
            $AriFilter = '| where ' + (& $AriEquals 'managementGroupParent.name' $ManagementGroup)
        }

    $BackupTypes = "| where type in~ ('microsoft.recoveryservices/vaults/backupfabrics/protectioncontainers/protecteditems','microsoft.recoveryservices/vaults/backuppolicies')"
    $Project = '| project id,name,type,kind,subscriptionId | order by id asc'

    $Tables = @(
        @{ Table = 'resources';                         LoopName = 'Resources';         Filter = "$RGFilter $TagFilter $MGFilter" }
        @{ Table = 'networkresources';                  LoopName = 'Network Resources'; Filter = "$RGFilter $TagFilter $MGFilter" }
        if ($AzureEnvironment -ne 'AzureUSGovernment')
            {
                @{ Table = 'supportresources';          LoopName = 'SupportTickets';    Filter = "$RGFilter $TagFilter $MGFilter" }
            }
        @{ Table = 'recoveryservicesresources';         LoopName = 'Backup Items';      Filter = "$RGFilter $TagFilter $BackupTypes $MGFilter" }
        # ARI does not apply the tag filter to this table
        @{ Table = 'desktopvirtualizationresources';    LoopName = 'Virtual Desktop';   Filter = "$RGFilter $MGFilter" }
    )

    foreach ($Item in $Tables)
        {
            [PSCustomObject]@{
                Table    = $Item.Table
                LoopName = $Item.LoopName
                AriFilter = if ($TagFilter -and $Item.Table -eq 'desktopvirtualizationresources') { '' } else { $AriFilter }
                Query    = $Item.Table + ' ' + $Item.Filter.Trim() + ' ' + $Project
            }
        }
}
