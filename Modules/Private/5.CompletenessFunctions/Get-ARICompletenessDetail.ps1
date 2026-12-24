<#
.Synopsis
Collects the resource IDs that ARI wrote as detail rows.

.DESCRIPTION
Reads the cache files that Start-ARIExcelJob used to build the worksheets. One resource can have
many rows, so distinct resource IDs are returned and never row counts. Rows only count when their
worksheet is in the workbook.

.Link
https://github.com/microsoft/ARI/Modules/Private/5.CompletenessFunctions/Get-ARICompletenessDetail.ps1

.COMPONENT
This PowerShell Module is part of Azure Resource Inventory (ARI).

.NOTES
Version: 3.6.17
First Release Date: 23rd Dec, 2026
Authors: ARI Contributors
#>

function Get-ARICompletenessDetail {
    Param($ReportCache, $ModuleMap, $WorksheetNames)

    $Detail = [PSCustomObject]@{
        Ids                 = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        CacheFiles          = 0
        Errors              = [System.Collections.Generic.List[string]]::new()
        ModulesWithoutId    = [System.Collections.Generic.List[string]]::new()
        MissingWorksheets   = [System.Collections.Generic.List[string]]::new()
    }

    foreach ($Group in ($ModuleMap | Group-Object -Property Folder))
        {
            $CacheFile = Join-Path $ReportCache ($Group.Name + '.json')
            if (!(Test-Path -Path $CacheFile -PathType Leaf)) { continue }
            try
                {
                    $CacheData = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $CacheFile).ProviderPath) | ConvertFrom-Json -ErrorAction Stop
                    $Detail.CacheFiles++
                }
            catch
                {
                    $Detail.Errors.Add('Cache file ' + $Group.Name + '.json could not be read: ' + $_.Exception.Message)
                    continue
                }

            foreach ($Module in $Group.Group)
                {
                    $Rows = @($CacheData.($Module.Module) | Where-Object { $null -ne $_ })
                    if ($Rows.Count -eq 0) { continue }
                    if ($Module.Worksheet -and $Module.Worksheet -notin $WorksheetNames)
                        {
                            $Detail.MissingWorksheets.Add($Module.Module)
                            continue
                        }
                    foreach ($Row in $Rows)
                        {
                            $Id = [string]$Row.ID
                            if ([string]::IsNullOrWhiteSpace($Id))
                                {
                                    if (!$Detail.ModulesWithoutId.Contains($Module.Module)) { $Detail.ModulesWithoutId.Add($Module.Module) }
                                    continue
                                }
                            if (!$Detail.Ids.Add($Id)) { continue }

                            # The Runbooks sheet lists an account through its runbooks: the row has the runbook ID only.
                            $ParentId = $Id -replace '/[^/]+/[^/]+$', ''
                            if ($Module.DetailTypes.Count -gt 1 -and (Get-ARICompletenessIdType -Id $ParentId) -in $Module.DetailTypes)
                                {
                                    [void]$Detail.Ids.Add($ParentId)
                                }
                        }
                }
        }

    return $Detail
}
