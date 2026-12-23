<#
.Synopsis
Records ARI calls and their failures for the Completeness worksheet.

.DESCRIPTION
Called from the places where ARI writes an error to the debug stream and carries on with empty
data. It only stores information in memory and does nothing unless tracking was enabled by
Initialize-ARICompleteness.

Kind 'Rest'  : one REST response of Invoke-ARIRestParallel.
Kind 'Graph' : one Resource Graph query of Invoke-ARIInventoryLoop.
Kind 'Error' : any other failed call, such as a token that could not be acquired.

.Link
https://github.com/microsoft/ARI/Modules/Private/5.CompletenessFunctions/Add-ARICompletenessRecord.ps1

.COMPONENT
This PowerShell Module is part of Azure Resource Inventory (ARI).

.NOTES
Version: 3.6.17
First Release Date: 23rd Dec, 2026
Authors: ARI Contributors
#>

function Add-ARICompletenessRecord {
    Param(
        [ValidateSet('Rest', 'Graph', 'Error')]$Kind,
        $Uri, $StatusCode, $ErrorMessage, $Response,
        $LoopName, $Query, $Subscriptions,
        $Call, $Table, $ErrorRecord
    )

    if (!$script:ARICompletenessTracking) { return }
    $Tracking = $script:ARICompletenessTracking

    $NewFailure = {
        Param($Call, $Subscription, $Status, $Message, $Table)
        $Tracking.Failures.Add([PSCustomObject]@{
            Source       = 'ARI'
            Call         = [string]$Call
            Subscription = [string]$Subscription
            Status       = [string]$Status
            Error        = ([string]$Message -replace '\s+', ' ').Trim()
            Table        = [string]$Table
        })
    }

    $GetStatus = {
        Param($Record)
        $Code = [int]$Record.Exception.Response.StatusCode
        if ($Code) { $Code } else { 'No HTTP status' }
    }

    if ($Kind -eq 'Rest')
        {
            $Tracking.RestCalls++
            if ([string]::IsNullOrEmpty($ErrorMessage))
                {
                    # A proxy or a sign-in page can answer 200 with HTML. ARI then finds no 'value' and shows no data.
                    if (($Response -is [string] -and ![string]::IsNullOrWhiteSpace($Response)) -or $Response -is [System.Xml.XmlNode])
                        {
                            $StatusCode = 'Not JSON'
                            $ErrorMessage = 'The response is not JSON. A proxy, firewall or sign-in page may have answered instead of Azure.'
                        }
                    # ARI follows nextLink for Advisor recommendations only
                    elseif ($Response.nextLink -and $Uri -notmatch '/Microsoft\.Advisor/recommendations')
                        {
                            $StatusCode = 'Truncated'
                            $ErrorMessage = 'The response has more pages and ARI reads only the first one.'
                        }
                    else { return }
                }
            $Info = Get-ARICompletenessCallInfo -Uri $Uri
            $Status = if ($StatusCode) { $StatusCode } else { 'No HTTP status' }
            & $NewFailure $Info.Call $Info.Subscription $Status $ErrorMessage $Info.Table
        }
    elseif ($Kind -eq 'Graph')
        {
            $Tracking.Queries.Add([PSCustomObject]@{
                LoopName      = $LoopName
                Query         = $Query
                Subscriptions = @($Subscriptions | Where-Object { $_ })
                Failed        = @($ErrorRecord | Where-Object { $_ }).Count -gt 0
            })
            $Table = switch ($LoopName)
                {
                    'Resources'                         { 'Subscriptions and all resource worksheets' }
                    'Network Resources'                 { 'Subscriptions and network worksheets' }
                    'SupportTickets'                    { 'Support Tickets' }
                    'Backup Items'                      { 'Backup' }
                    'Virtual Desktop'                   { 'AVD' }
                    'Subscriptions and Resource Groups' { 'Diagrams' }
                    'Advisories'                        { 'Advisor' }
                    'Security Center'                   { 'SecurityCenter' }
                    'Retirements'                       { 'Retiring Feature and Retiring Date columns' }
                    default                             { 'Unknown: this query is not mapped to a worksheet' }
                }
            foreach ($Record in $ErrorRecord)
                {
                    & $NewFailure ('Resource Graph: ' + $LoopName) 'All in scope' (& $GetStatus $Record) $Record.Exception.Message $Table
                }
        }
    else
        {
            foreach ($Record in $ErrorRecord)
                {
                    & $NewFailure $Call 'All in scope' (& $GetStatus $Record) $Record.Exception.Message $Table
                }
        }
}
