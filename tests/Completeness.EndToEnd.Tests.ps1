<#
Runs the real Invoke-ARI, with its real processing jobs and Excel output, against a simulated Azure.
Nothing connects to Azure: Az cmdlets are replaced and REST calls are sent to 127.0.0.1.
The scenarios are independent and have tags, so they can run in parallel processes:
Invoke-Pester -Path ./tests/Completeness.EndToEnd.Tests.ps1 -TagFilter Gaps
Needs Pester 5, ImportExcel and the modules in the ARI manifest (ARI's own jobs load the manifest).
#>

BeforeDiscovery {
    $Manifest = Import-PowerShellDataFile (Join-Path (Split-Path $PSScriptRoot -Parent) 'AzureResourceInventory.psd1')
    $MissingModules = @($Manifest.RequiredModules | Where-Object { !(Get-Module -ListAvailable -Name $_) })
}

BeforeAll {
    Import-Module ImportExcel
    . (Join-Path $PSScriptRoot 'CompletenessTestHelper.ps1')

    function Get-Row { Param($Sheet, $First) $Sheet.Rows | Where-Object { $_[0] -eq $First } | Select-Object -First 1 }

    # ARI expects that errors do not stop it. Pester runs tests inside a try block, where they would,
    # so ARI gets its own runspace, like in a normal session.
    function Invoke-SimulatedARI {
        Param([scriptblock]$Setup = {}, $Rules = @(), $Arguments = @{ Completeness = $true })

        $Folder = Join-Path $TestDrive ([guid]::NewGuid())
        $Server = Start-FakeRestServer -Rules $Rules
        $PowerShell = [powershell]::Create()
        try
            {
                $Script = {
                    Param($TestRoot, $Setup, $Url, $Folder, $Arguments)
                    Import-Module ImportExcel
                    . (Join-Path $TestRoot 'CompletenessTestHelper.ps1')
                    Reset-FakeAzure
                    . ([scriptblock]::Create($Setup))
                    $Module = Import-Module (Join-Path (Split-Path $TestRoot -Parent) 'AzureResourceInventory.psm1') -Force -PassThru
                    & $Module {
                        Param($Url)
                        $script:TestUrl = $Url
                        # Same function, but every URI points to the local listener
                        $script:RealRest = (Get-Command Invoke-ARIRestParallel).ScriptBlock
                        function script:Invoke-ARIRestParallel {
                            Param($Requests, $Header)
                            foreach ($Request in $Requests) { $Request.Uri = $Request.Uri -replace '^https://[^/]+', $script:TestUrl }
                            & $script:RealRest -Requests $Requests -Header $Header -MaxAttempts 1
                        }
                        function script:Invoke-RestMethod { throw 'Simulated: no network' }
                        function script:Connect-ARILoginSession { '00000000-0000-0000-0000-000000000000' }
                    } $Url
                    $null = Invoke-ARI -TenantID '00000000-0000-0000-0000-000000000000' -ReportDir $Folder -NoAutoUpdate -Lite -SkipDiagram @Arguments
                    $global:FakeAzure.Queries
                }
                $null = $PowerShell.AddScript($Script.ToString()).AddArgument($PSScriptRoot).AddArgument($Setup.ToString()).AddArgument($Server.Url).AddArgument($Folder).AddArgument($Arguments)
                $Queries = @($PowerShell.Invoke())
                $Sheet = Read-CompletenessSheet -File (Get-ChildItem $Folder -Filter *.xlsx).FullName
                Add-Member -InputObject $Sheet -NotePropertyName Queries -NotePropertyValue $Queries
                Add-Member -InputObject $Sheet -NotePropertyName Errors -NotePropertyValue @($PowerShell.Streams.Error | ForEach-Object { [string]$_ + ' @ ' + $_.InvocationInfo.ScriptName + ':' + $_.InvocationInfo.ScriptLineNumber })
                $Sheet
            }
        finally
            {
                $PowerShell.Dispose()
                Stop-FakeRestServer $Server
            }
    }

    $SampleResources = @'
        $global:FakeAzure.Tables['resources'] = @(
            1..2 | ForEach-Object { New-FakeResource -Type 'microsoft.storage/storageaccounts' -Name "store$_" }
            New-FakeResource -Type 'microsoft.network/routetables' -Name 'routes1' -Properties @{ routes = @(1..3 | ForEach-Object { [PSCustomObject]@{ name = "route$_"; properties = [PSCustomObject]@{ addressPrefix = 'test'; nextHopType = 'None' } } }) }
            New-FakeResource -Type 'microsoft.automation/automationaccounts' -Name 'auto1' -Properties @{ creationTime = '2020-01-01T00:00:00Z' }
            New-FakeResource -Type 'microsoft.automation/automationaccounts/runbooks' -Name 'auto1/book1' -Properties @{ lastModifiedTime = '2020-01-01T00:00:00Z' }
            New-FakeResource -Type 'microsoft.cognitiveservices/accounts' -Name 'ai1' -Kind 'OpenAI'
            New-FakeResource -Type 'microsoft.cdn/profiles' -Name 'cdn1'
            New-FakeResource -Type 'microsoft.logic/workflows' -Name 'flow1'
        )
'@
}

AfterAll {
    Remove-Item Function:\Search-AzGraph, Function:\Get-AzSubscription, Function:\Get-AzContext, Function:\Get-AzAccessToken, Function:\Get-AzComputeResourceSku -ErrorAction SilentlyContinue
}

Describe 'Invoke-ARI -Completeness' -Skip:($MissingModules.Count -gt 0) {
    It 'compares the finished report, finds the gaps and lists a blocked API' -Tag 'Gaps' {
        # store-late appears when ARI has already read the table
        $Setup = [scriptblock]::Create($SampleResources + {
            $global:FakeAzure.OnQuery = {
                Param($Query)
                if ($Query -match '^networkresources' -and $Query -match 'extendedLocation')
                    { $global:FakeAzure.Tables['resources'] += New-FakeResource -Type 'microsoft.storage/storageaccounts' -Name 'store-late' }
            }
        })
        $Sheet = Invoke-SimulatedARI -Setup $Setup -Rules @(@{ Match = 'blobServices'; Status = 403; Body = '{}' })

        if ($env:ARI_TEST_DUMP) { $Sheet.Text, ($Sheet.Errors -join "`n") | Set-Content $env:ARI_TEST_DUMP }
        @($Sheet.Errors | Where-Object { $_ -match 'Completeness' }) | Should -BeNullOrEmpty
        $Sheet.Text | Should -Match 'OK: the ARI internals used by this check are as expected'
        (Get-Row $Sheet 'Result')[1] | Should -Be 'INCOMPLETE: 3 ARI calls failed; 1 types changed during the run and lack detail. GAPS FOUND as well: see Resource types'
        (Get-Row $Sheet 'microsoft.network/routetables')[1..4] | Should -Be 1, 1, 0, 'Match'
        (Get-Row $Sheet 'microsoft.automation/automationaccounts')[4] | Should -Be 'Match'
        (Get-Row $Sheet 'microsoft.storage/storageaccounts')[1..4] | Should -Be 3, 2, 1, 'Changed during run'
        (Get-Row $Sheet 'microsoft.cognitiveservices/accounts')[4] | Should -Be 'Summary only, no detail'
        (Get-Row $Sheet 'microsoft.cdn/profiles')[4] | Should -Be 'Summary only, no detail'
        (Get-Row $Sheet 'microsoft.logic/workflows')[4] | Should -Be 'Excluded by ARI'
        (Get-Row $Sheet 'Missed types (no detail in ARI)')[1] | Should -Be 3
        (Get-Row $Sheet 'Blob service properties')[2..3] | Should -Be '403', 2
        (Get-Row $Sheet 'Advisor retirement metadata')[6] | Should -Be 'Simulated: no network'
        (Get-Row $Sheet 'Failed ARI calls')[1] | Should -Be 3
        $Sheet.Worksheets | Should -Contain 'Overview'
    }

    It 'reports an empty subscription without calling it complete' -Tag 'Empty' {
        $Sheet = Invoke-SimulatedARI
        (Get-Row $Sheet 'Result')[1] | Should -Match 'INCOMPLETE|NOTHING TO COMPARE'
        (Get-Row $Sheet 'Resources visible in Resource Graph')[1] | Should -Be 0
        (Get-Row $Sheet 'sub-a')[4] | Should -BeLike 'Visible, zero resources returned*'
    }

    It 'reports missing tokens and a Resource Graph query that fails in ARI' -Tag 'Failures' {
        $Setup = [scriptblock]::Create($SampleResources + {
            $global:FakeAzure.TokenError = 'Simulated token failure'
            $global:FakeAzure.Failures['resources'] = { Param($Query) if ($Query -match 'extendedLocation') { 'AuthorizationFailed: simulated' } }
        })
        $Sheet = Invoke-SimulatedARI -Setup $Setup
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'INCOMPLETE*'
        (Get-Row $Sheet 'Access token for REST inventory')[6] | Should -Be 'Simulated token failure'
        (Get-Row $Sheet 'Resource Graph: Resources')[6] | Should -Be 'AuthorizationFailed: simulated'
        (Get-Row $Sheet 'microsoft.storage/storageaccounts')[4] | Should -Be 'Cannot compare'
    }

    It 'does not compare a run with a tag value and no tag key' -Tag 'Scope' {
        $Sheet = Invoke-SimulatedARI -Setup ([scriptblock]::Create($SampleResources)) -Arguments @{ Completeness = $true; TagValue = 'prod' }
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'INCOMPLETE: ARI does not apply the requested scope as expected*'
        (Get-Row $Sheet 'microsoft.storage/storageaccounts')[4] | Should -Be 'Cannot compare'
        $Sheet.Text | Should -Not -Match '\| Match \|'
    }

    It 'changes nothing without the switch' -Tag 'Off' {
        $Sheet = Invoke-SimulatedARI -Setup ([scriptblock]::Create($SampleResources)) -Arguments @{}
        $Sheet.Worksheets | Should -Not -Contain 'Completeness'
        $Sheet.Worksheets | Should -Contain 'Storage Accounts'
        $Sheet.Queries.Count | Should -BeGreaterThan 5
        # The comparison queries have a short projection that ARI never uses
        @($Sheet.Queries | Where-Object { $_ -match 'project id,name,type,kind,subscriptionId \|' }).Count | Should -Be 0
    }
}
