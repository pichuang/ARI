<#
.Synopsis
Runs one Resource Graph query and reports whether the result is complete.

.DESCRIPTION
Reads every page for every batch of subscriptions. Throttled and transient errors are retried.
The caller always learns about an error: Complete is false and Error has the reason, so a failed
query cannot be mistaken for an empty result.

Resource Graph can truncate a result without a skip token, and Search-AzGraph does not return the
resultTruncated value. Pages can also skip a row when several rows have the same ID, for example after a
tag filter. Every read is therefore checked against a separate count of the distinct IDs. A difference can
also come from a resource that changed meanwhile, so the read is repeated before it is reported.
The query must return the column id.

.Link
https://github.com/microsoft/ARI/Modules/Private/5.CompletenessFunctions/Invoke-ARICompletenessSearch.ps1

.COMPONENT
This PowerShell Module is part of Azure Resource Inventory (ARI).

.NOTES
Version: 3.6.17
First Release Date: 23rd Dec, 2026
Authors: ARI Contributors
#>

# Sends one request. Error is empty only when Resource Graph answered.
function Invoke-ARICompletenessRequest {
    Param($Arguments, $MaxAttempts, $RetryDelaySeconds)

    for ($Attempt = 1; $true; $Attempt++)
        {
            try
                {
                    $Response = Search-AzGraph @Arguments -ErrorAction Stop -Debug:$false
                    if ($null -eq $Response) { return @{ Status = 'No answer'; Error = 'Search-AzGraph returned neither a result nor an error.' } }
                    return @{ Rows = @(foreach ($Row in $Response) { if ($null -ne $Row) { $Row } }); SkipToken = $Response.SkipToken; Status = ''; Error = '' }
                }
            catch
                {
                    $Code = [int]$_.Exception.Response.StatusCode
                    $Message = ($_.Exception.Message -replace '\s+', ' ').Trim()
                    if (!$Message) { $Message = 'Unknown error' }
                    $Transient = $Code -in 429, 500, 502, 503, 504 -or $Message -match '\b429\b|throttl|RateLimit|Too ?Many ?Requests|timed? ?out'
                    if (!$Transient -or $Attempt -ge $MaxAttempts)
                        {
                            Write-Debug ((get-date -Format 'yyyy-MM-dd_HH_mm_ss')+' - '+'Completeness query error: ' + $Message)
                            return @{ Status = $(if ($Code) { [string]$Code } else { 'No HTTP status' }); Error = $Message }
                        }
                    Start-Sleep -Seconds ($RetryDelaySeconds * $Attempt)
                }
        }
}

function Invoke-ARICompletenessSearch {
    Param($Query, $SubscriptionIds, $MaxAttempts = 4, $RetryDelaySeconds = 5, $MaxReads = 3)

    $Result = [PSCustomObject]@{
        Rows     = [System.Collections.Generic.List[object]]::new()
        Complete = $false
        Status   = ''
        Error    = ''
    }

    $Ids = @($SubscriptionIds | Where-Object { $_ })
    if ($Ids.Count -eq 0)
        {
            $Result.Status = 'Not sent'
            $Result.Error = 'There is no subscription in scope. The identity may have no access.'
            return $Result
        }

    $Retry = @{ MaxAttempts = $MaxAttempts; RetryDelaySeconds = $RetryDelaySeconds }
    for ($Start = 0; $Start -lt $Ids.Count; $Start += 200)
        {
            $Batch = @($Ids[$Start..([math]::Min($Start + 199, $Ids.Count - 1))])
            for ($Read = 1; $true; $Read++)
                {
                    $BatchRows = [System.Collections.Generic.List[object]]::new()
                    $Arguments = @{ Query = $Query; First = 1000; Subscription = $Batch }
                    do
                        {
                            $Page = Invoke-ARICompletenessRequest -Arguments $Arguments @Retry
                            if ($Page.Error) { break }
                            $BatchRows.AddRange([object[]]$Page.Rows)
                            $Arguments.SkipToken = $Page.SkipToken
                        }
                    while ($Page.SkipToken)

                    $Problem = $Page
                    if (!$Page.Error)
                        {
                            $Problem = Invoke-ARICompletenessRequest -Arguments @{ Query = $Query + ' | extend id = tolower(id) | distinct id | summarize Total = count()'; First = 1; Subscription = $Batch } @Retry
                            if (!$Problem.Error)
                                {
                                    $Total = @($Problem.Rows)[0].Total
                                    $Received = [System.Collections.Generic.HashSet[string]]::new([string[]]@($BatchRows | ForEach-Object { [string]$_.id }), [System.StringComparer]::OrdinalIgnoreCase).Count
                                    if ($null -ne $Total -and $Total -eq $Received) { $Problem = $null }
                                    elseif ($Read -lt $MaxReads) { continue }
                                    else
                                        {
                                            $Problem = @{ Status = 'Not confirmed'; Error = 'Resource Graph returned ' + $Received + ' distinct IDs but counts ' + $(if ($null -eq $Total) { 'an unknown number' } else { $Total }) + '. The result is truncated or keeps changing.' }
                                        }
                                }
                        }
                    break
                }

            $Result.Rows.AddRange($BatchRows)
            if ($Problem)
                {
                    $Result.Status = $Problem.Status
                    $Result.Error = $Problem.Error
                    return $Result
                }
        }

    $Result.Complete = $true
    return $Result
}
