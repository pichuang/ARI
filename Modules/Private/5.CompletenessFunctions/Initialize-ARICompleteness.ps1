<#
.Synopsis
Turns completeness tracking on or off for one ARI run.

.DESCRIPTION
Resets the list of tracked calls. While tracking is off, Add-ARICompletenessRecord returns
immediately, so runs without -Completeness behave as before.

.Link
https://github.com/microsoft/ARI/Modules/Private/5.CompletenessFunctions/Initialize-ARICompleteness.ps1

.COMPONENT
This PowerShell Module is part of Azure Resource Inventory (ARI).

.NOTES
Version: 3.6.17
First Release Date: 23rd Dec, 2026
Authors: ARI Contributors
#>

function Initialize-ARICompleteness {
    Param([bool]$Enabled)

    $script:ARICompletenessTracking = if ($Enabled)
        {
            @{
                RestCalls = 0
                Queries   = [System.Collections.Generic.List[object]]::new()
                Failures  = [System.Collections.Generic.List[object]]::new()
            }
        }
}
