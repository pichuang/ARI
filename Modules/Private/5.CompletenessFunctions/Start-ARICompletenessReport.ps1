<#
.Synopsis
Runs the comparison and adds the Completeness worksheet to the report.

.DESCRIPTION
Last step of a run with -Completeness. It must run before the report cache is cleared. An error in
this check never stops ARI, but it is written to the worksheet and shown as a warning.

.Link
https://github.com/microsoft/ARI/Modules/Private/5.CompletenessFunctions/Start-ARICompletenessReport.ps1

.COMPONENT
This PowerShell Module is part of Azure Resource Inventory (ARI).

.NOTES
Version: 3.6.17
First Release Date: 23rd Dec, 2026
Authors: ARI Contributors
#>

function Start-ARICompletenessReport {
    Param($File, $ReportCache, $Resources, $Before, $After, $Subscriptions, $SubscriptionID, $ResourceGroup, $ManagementGroup, $TagKey, $TagValue, $SkipAPIs, $AzureEnvironment, $InventoryModulesPath)

    Write-Debug ((get-date -Format 'yyyy-MM-dd_HH_mm_ss')+' - '+'Generating Completeness Sheet.')

    try
        {
            $Tracking = $script:ARICompletenessTracking

            $WorksheetNames = @()
            if (Test-Path -LiteralPath $File)
                {
                    $Excel = Open-ExcelPackage -Path $File -ErrorAction Stop
                    $WorksheetNames = @($Excel.Workbook.Worksheets.Name)
                    Close-ExcelPackage $Excel -NoSave
                }

            $ModuleMap = @(Get-ARICompletenessModuleMap -InventoryModulesPath $InventoryModulesPath)
            $Detail = Get-ARICompletenessDetail -ReportCache $ReportCache -ModuleMap $ModuleMap -WorksheetNames $WorksheetNames
            $ExtractedTypes = @($Resources | ForEach-Object { if ($_.type -is [string]) { $_.type.ToLowerInvariant() } } | Sort-Object -Unique)

            $Contract = Test-ARICompletenessContract -Tracking $Tracking -Baseline $After -ModuleMap $ModuleMap -Detail $Detail -ExtractedTypes $ExtractedTypes -SkipAPIs $SkipAPIs
            $Comparison = Compare-ARICompleteness -Before $Before -After $After -ExtractedResources $Resources -Detail $Detail -ModuleMap $ModuleMap -Contract $Contract -Tracking $Tracking
            $Data = Get-ARICompletenessReportData -Before $Before -After $After -Comparison $Comparison -Contract $Contract -Tracking $Tracking -Detail $Detail -Subscriptions $Subscriptions -SubscriptionID $SubscriptionID -ResourceGroup $ResourceGroup -ManagementGroup $ManagementGroup -TagKey $TagKey -TagValue $TagValue -SkipAPIs $SkipAPIs -AzureEnvironment $AzureEnvironment

            Build-ARICompletenessReport -File $File -Data $Data

            Write-Host 'Completeness: ' -ForegroundColor Green -NoNewline
            Write-Host $Data.Result -ForegroundColor Cyan
        }
    catch
        {
            $Message = $_.Exception.Message
            Write-Warning ('The completeness check failed: ' + $Message)
            try { Build-ARICompletenessReport -File $File -ErrorMessage $Message }
            catch { Write-Warning ('The Completeness worksheet could not be written: ' + $_.Exception.Message) }
        }
    finally
        {
            Initialize-ARICompleteness -Enabled $false
        }
}
