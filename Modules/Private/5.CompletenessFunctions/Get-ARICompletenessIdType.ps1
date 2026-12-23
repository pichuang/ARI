<#
.Synopsis
Returns the resource type of an Azure resource ID in lower case.

.DESCRIPTION
Uses the part after the last /providers/ segment. Returns an empty string for anything else.

.Link
https://github.com/microsoft/ARI/Modules/Private/5.CompletenessFunctions/Get-ARICompletenessIdType.ps1

.COMPONENT
This PowerShell Module is part of Azure Resource Inventory (ARI).

.NOTES
Version: 3.6.17
First Release Date: 23rd Dec, 2026
Authors: ARI Contributors
#>

function Get-ARICompletenessIdType {
    Param([string]$Id)

    $Position = $Id.LastIndexOf('/providers/', [System.StringComparison]::OrdinalIgnoreCase)
    if ($Position -lt 0) { return '' }

    $Parts = $Id.Substring($Position + 11).Split('/')
    if ($Parts.Count -lt 3) { return '' }

    $Type = $Parts[0]
    for ($Index = 1; $Index -lt $Parts.Count; $Index += 2) { $Type += '/' + $Parts[$Index] }
    return $Type.ToLowerInvariant()
}
