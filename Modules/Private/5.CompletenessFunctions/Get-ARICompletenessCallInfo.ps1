<#
.Synopsis
Names a REST call and the worksheets that depend on it.

.DESCRIPTION
Maps a request URI used by ARI to a short call name, its subscription and the affected
worksheets. Query strings are never returned. Calls that are not mapped are still reported.

.Link
https://github.com/microsoft/ARI/Modules/Private/5.CompletenessFunctions/Get-ARICompletenessCallInfo.ps1

.COMPONENT
This PowerShell Module is part of Azure Resource Inventory (ARI).

.NOTES
Version: 3.6.17
First Release Date: 23rd Dec, 2026
Authors: ARI Contributors
#>

function Get-ARICompletenessCallInfo {
    Param([string]$Uri)

    $Path = $Uri -replace '\?.*$', ''
    $Subscription = if ($Path -match '/subscriptions/([^/]+)') { $Matches[1] } else { '' }

    $Call, $Table = switch -Regex ($Path)
        {
            '/Microsoft\.ResourceHealth/events'                     { 'Resource Health events', 'Outages'; break }
            '/Microsoft\.ManagedIdentity/userAssignedIdentities'    { 'User assigned identities', 'Managed Identity'; break }
            '/Microsoft\.Advisor/advisorScore'                      { 'Advisor score', 'AdvisorScore'; break }
            '/Microsoft\.Consumption/reservationRecommendations'    { 'Reservation recommendations', 'Reservation Advisor'; break }
            '/Microsoft\.Advisor/recommendations'                   { 'Advisor cost recommendations', 'Advisor (Resource Graph rows are kept instead)'; break }
            '/Microsoft\.Advisor/metadata'                          { 'Advisor retirement metadata', 'Retiring Feature and Retiring Date columns'; break }
            '/Microsoft\.PolicyInsights/policyStates'               { 'Policy states summary', 'Policy (all policy data of the subscription)'; break }
            '/Microsoft\.Authorization/policySetDefinitions'        { 'Policy set definitions', 'Policy (all policy data of the subscription)'; break }
            '/Microsoft\.Authorization/policyDefinitions'           { 'Policy definitions', 'Policy (all policy data of the subscription)'; break }
            '/Microsoft\.Compute/locations/[^/]+/usages'            { 'Compute usages', 'Quota Usage; quota columns of Virtual Machines, VM Scale Sets and AKS'; break }
            '/Microsoft\.Insights/metrics'                          { 'Storage used capacity metric', 'Storage Accounts (used capacity)'; break }
            '/blobServices/default'                                 { 'Blob service properties', 'Storage Accounts (blob settings)'; break }
            '/fileServices/default'                                 { 'File service properties', 'Storage Accounts (file settings)'; break }
            default                                                 { $Path, 'Unknown: this call is not mapped to a worksheet' }
        }

    return [PSCustomObject]@{ Call = $Call; Subscription = $Subscription; Table = $Table }
}
