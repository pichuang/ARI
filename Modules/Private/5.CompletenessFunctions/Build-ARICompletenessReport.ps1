<#
.Synopsis
Writes the Completeness worksheet.

.DESCRIPTION
Writes values cell by cell, so a resource name that starts with '=' stays text. When ErrorMessage is
given, the worksheet only says that the check failed.

.Link
https://github.com/microsoft/ARI/Modules/Private/5.CompletenessFunctions/Build-ARICompletenessReport.ps1

.COMPONENT
This PowerShell Module is part of Azure Resource Inventory (ARI).

.NOTES
Version: 3.6.17
First Release Date: 23rd Dec, 2026
Authors: ARI Contributors
#>

function Build-ARICompletenessReport {
    Param($File, $Data, $ErrorMessage, $MaxChanges = 1000)

    $Excel = if (Test-Path -LiteralPath $File) { Open-ExcelPackage -Path $File } else { Open-ExcelPackage -Path $File -Create }
    try
        {
            # The pivot tables of Overview name a table as their source. EPPlus reads that as an empty range and writes it
            # back, and Excel then reports the workbook as damaged. With the range of the table, it writes the name again.
            foreach ($Pivot in $Excel.Workbook.Worksheets.PivotTables)
                {
                    $Source = $Pivot.CacheDefinition.CacheDefinitionXml.SelectSingleNode("//*[local-name()='worksheetSource']")
                    if (!$Source -or !$Source.GetAttribute('name') -or !$Source.GetAttribute('sheet')) { continue }
                    $Table = $Excel.Workbook.Worksheets[$Source.GetAttribute('sheet')].Tables[$Source.GetAttribute('name')]
                    # The indexer moves the range object itself, and the pivot table keeps that object
                    if ($Table) { $null = $Pivot.CacheDefinition.SourceRange[$Table.Address.Address] }
                }

            if ($Excel.Workbook.Worksheets['Completeness']) { $Excel.Workbook.Worksheets.Delete('Completeness') }
            $Sheet = $Excel.Workbook.Worksheets.Add('Completeness')

            $Position = @{ Row = 1 }
            $Title = {
                Param($Text)
                if ($Position.Row -gt 1) { $Position.Row++ }
                $Cell = $Sheet.Cells[$Position.Row, 1]
                $Cell.Value = $Text
                $Cell.Style.Font.Bold = $true
                $Cell.Style.Font.Size = 14
                $Position.Row++
            }
            $Line = {
                Param($Text)
                $Sheet.Cells[$Position.Row, 1].Value = $Text
                $Position.Row++
            }
            $Header = {
                Param($Names)
                $Column = 1
                foreach ($Name in $Names) { $Sheet.Cells[$Position.Row, $Column].Value = $Name; $Column++ }
                $Range = $Sheet.Cells[$Position.Row, 1, $Position.Row, @($Names).Count]
                $Range.Style.Font.Bold = $true
                $Range.Style.Fill.PatternType = 'Solid'
                $Range.Style.Fill.BackgroundColor.SetColor([System.Drawing.Color]::LightGray)
                $Position.Row++
            }
            $Values = {
                Param($Items)
                $Column = 1
                # Excel reports a cell with more than 32767 characters as damaged
                foreach ($Item in $Items) { if ($Item -is [string] -and $Item.Length -gt 32000) { $Item = $Item.Substring(0, 32000) + '...' }; if ($null -ne $Item) { $Sheet.Cells[$Position.Row, $Column].Value = $Item }; $Column++ }
                $Position.Row++
            }

            if ($ErrorMessage)
                {
                    & $Title 'Completeness'
                    & $Values @('Result', 'FAILED: the completeness check did not finish. Nothing in this report says whether the inventory is complete.')
                    & $Values @('Error', $ErrorMessage)
                }
            else
                {
                    & $Title 'Completeness'
                    foreach ($Key in $Data.Summary.Keys) { & $Values @($Key, $Data.Summary[$Key]) }
                    $Sheet.Cells[2, 1, ($Position.Row - 1), 1].Style.Font.Bold = $true

                    & $Title 'What this check does not cover'
                    foreach ($Text in $Data.Limits) { & $Line $Text }

                    & $Title 'Checks of ARI internals'
                    foreach ($Text in $Data.Checks) { & $Line $Text }

                    & $Title 'Resource types'
                    & $Header @('Resource Type', 'Resource Graph Count', 'ARI Detail Count', 'Difference', 'Status', 'ARI Worksheets', 'Notes')
                    foreach ($Row in $Data.Types)
                        {
                            $Color = switch ($Row.Status)
                                {
                                    'Match'                 { $null }
                                    'Changed during run'    { $null }
                                    'Cannot compare'        { [System.Drawing.Color]::Yellow }
                                    'Count differs'         { [System.Drawing.Color]::Yellow }
                                    default                 { [System.Drawing.Color]::LightPink }
                                }
                            if ($Color)
                                {
                                    $Cell = $Sheet.Cells[$Position.Row, 5]
                                    $Cell.Style.Fill.PatternType = 'Solid'
                                    $Cell.Style.Fill.BackgroundColor.SetColor($Color)
                                }
                            & $Values @($Row.Type, $Row.ArgCount, $Row.DetailCount, $Row.Difference, $Row.Status, $Row.Worksheets, $Row.Notes)
                        }
                    if (@($Data.Types).Count -eq 0) { & $Line 'No resource type to list. See Result, Failed calls and Subscriptions before you read this as an empty scope.' }

                    & $Title 'Failed calls'
                    if (@($Data.Failures).Count -gt 0)
                        {
                            & $Header @('Call', 'Subscription', 'Status', 'Failed Calls', 'Source', 'Affected Worksheets', 'Error')
                            foreach ($Row in $Data.Failures) { & $Values @($Row.Call, $Row.Subscription, $Row.Status, $Row.Count, $Row.Source, $Row.Table, $Row.Error) }
                        }
                    else { & $Line 'No failed call was recorded.' }
                    if ($Data.SkipAPIs) { & $Line 'The REST inventory was skipped. Outages, Managed Identity, AdvisorScore, Reservation Advisor and Policy data from REST were not requested.' }

                    & $Title 'Subscriptions'
                    & $Header @('Subscription', 'Subscription ID', 'Resource Graph Count', 'With ARI Detail', 'State')
                    foreach ($Row in $Data.Subscriptions) { & $Values @($Row.Name, $Row.ID, $Row.ArgCount, $Row.DetailCount, $Row.State) }

                    & $Title 'Changes during the run'
                    if (!$Data.ChangesKnown) { & $Line 'Unknown for at least one table or subscription, because the snapshots are incomplete or do not cover the same subscriptions.' }
                    if (@($Data.Changes).Count -gt 0)
                        {
                            & $Header @('Change', 'Resource Type', 'Name', 'In ARI Detail', 'Resource ID')
                            foreach ($Row in ($Data.Changes | Select-Object -First $MaxChanges)) { & $Values @($Row.Change, $Row.Type, $Row.Name, $Row.InDetail, $Row.ID) }
                            if ($Data.Changes.Count -gt $MaxChanges) { & $Line ('Only the first ' + $MaxChanges + ' of ' + $Data.Changes.Count + ' changes are listed.') }
                        }
                    elseif ($Data.ChangesKnown) { & $Line 'No resource appeared or disappeared between the two snapshots.' }
                }

            $Column = 1
            foreach ($Width in 58, 40, 22, 18, 26, 45, 90) { $Sheet.Column($Column).Width = $Width; $Column++ }
            $Sheet.Cells[$Sheet.Dimension.Address].Style.HorizontalAlignment = 'Left'
            $Sheet.TabColor = [System.Drawing.Color]::DarkBlue
            if ($Excel.Workbook.Worksheets['Overview']) { $Excel.Workbook.Worksheets.MoveAfter('Completeness', 'Overview') }

            Close-ExcelPackage $Excel
        }
    catch
        {
            $Excel.Dispose()
            throw
        }
}
