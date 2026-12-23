<#
Unit tests of the Completeness worksheet. Simulated data only, no Azure connection.
Run: Invoke-Pester -Path ./tests
Needs Pester 5 and ImportExcel.
#>

BeforeAll {
    $RepoRoot = Split-Path $PSScriptRoot -Parent
    Import-Module ImportExcel
    . (Join-Path $PSScriptRoot 'CompletenessTestHelper.ps1')
    # The .psm1 is loaded instead of the manifest, so no Az module is needed
    Import-Module (Join-Path $RepoRoot 'AzureResourceInventory.psm1') -Force
}

AfterAll {
    Remove-Module AzureResourceInventory -Force -ErrorAction SilentlyContinue
    Remove-Item Function:\Search-AzGraph, Function:\Get-AzSubscription, Function:\Get-AzContext, Function:\Get-AzAccessToken, Function:\Get-AzComputeResourceSku -ErrorAction SilentlyContinue
}

Describe 'Tracking of failed ARI calls' {
    BeforeEach {
        Reset-FakeAzure
        InModuleScope AzureResourceInventory { Initialize-ARICompleteness -Enabled $true }
    }
    AfterEach { Stop-FakeRestServer $Server; $Server = $null }

    It 'records status, subscription and worksheet of blocked, throttled and non-JSON REST calls' {
        $Server = Start-FakeRestServer -Rules @(
            @{ Match = 'userAssignedIdentities'; Status = 403; Body = '{"error":{"code":"AuthorizationFailed"}}' }
            @{ Match = 'advisorScore'; Status = 429; Body = '{}'; RetryAfter = 1 }
            @{ Match = 'events'; Status = 200; Body = '<html><body>Blocked</body></html>'; Type = 'text/html' }
            @{ Match = 'policyDefinitions'; Status = 200; Body = '{"value":[{"id":"1"}],"nextLink":"https://example.invalid/next"}' }
            @{ Match = 'reservationRecommendations'; Status = 204; Body = '' }
        )
        $Failures = InModuleScope AzureResourceInventory -Parameters @{ Url = $Server.Url } {
            Param($Url)
            $Base = "$Url/subscriptions/$global:FakeSubscriptionA/providers/"
            $Requests = foreach ($Path in 'Microsoft.ManagedIdentity/userAssignedIdentities?a=secret', 'Microsoft.Advisor/advisorScore', 'Microsoft.ResourceHealth/events', 'Microsoft.Authorization/policyDefinitions', 'Microsoft.Consumption/reservationRecommendations', 'Microsoft.Authorization/policySetDefinitions')
                { [PSCustomObject]@{ Key = $Path; Uri = $Base + $Path } }
            $Responses = Invoke-ARIRestParallel -Requests $Requests -Header @{} -MaxAttempts 2
            $Responses.Count | Should -Be 6
            $script:ARICompletenessTracking.RestCalls | Should -Be 6
            $script:ARICompletenessTracking.Failures
        }
        $Failures.Count | Should -Be 4
        $Identity = $Failures | Where-Object Call -eq 'User assigned identities'
        $Identity.Status | Should -Be '403'
        $Identity.Subscription | Should -Be $global:FakeSubscriptionA
        $Identity.Table | Should -Be 'Managed Identity'
        ($Failures | Where-Object Call -eq 'Advisor score').Status | Should -Be '429'
        ($Failures | Where-Object Call -eq 'Resource Health events').Status | Should -Be 'Not JSON'
        ($Failures | Where-Object Call -eq 'Policy definitions').Status | Should -Be 'Truncated'
        $Failures | ConvertTo-Json | Should -Not -Match 'a=secret'
    }

    It 'records a call that gets no HTTP answer' {
        $Failures = InModuleScope AzureResourceInventory {
            $null = Invoke-ARIRestParallel -Requests @([PSCustomObject]@{ Key = 'a'; Uri = "http://127.0.0.1:1/subscriptions/$global:FakeSubscriptionA/providers/Microsoft.Advisor/advisorScore" }) -Header @{}
            $script:ARICompletenessTracking.Failures
        }
        $Failures.Status | Should -Be 'No HTTP status'
        $Failures.Error | Should -Not -BeNullOrEmpty
    }

    It 'records the early return of <Function> when no token is available' -ForEach @(
        @{ Function = 'Get-ARIAPIResources'; Arguments = @{ AzureEnvironment = 'AzureCloud' } }
        @{ Function = 'Get-AriVMQuotas'; Arguments = @{} }
        @{ Function = 'Get-AriStorageSpace'; Arguments = @{} }
        @{ Function = 'Get-ARIStorageServiceProperty'; Arguments = @{} }
        @{ Function = 'Get-ARIUnsupportedData'; Arguments = @{} }
    ) {
        $global:FakeAzure.TokenError = 'Simulated token failure'
        $Failures = InModuleScope AzureResourceInventory -Parameters @{ Function = $Function; Arguments = $Arguments } {
            Param($Function, $Arguments)
            $null = & $Function @Arguments
            $script:ARICompletenessTracking.Failures
        }
        @($Failures).Count | Should -Be 1
        $Failures.Call | Should -BeLike 'Access token*'
        $Failures.Error | Should -Be 'Simulated token failure'
    }

    It 'records a block page instead of the Advisor retirement metadata' {
        Mock -ModuleName AzureResourceInventory Invoke-RestMethod { '<html><body>Blocked</body></html>' }
        $Failures = InModuleScope AzureResourceInventory {
            try { $null = Get-ARIUnsupportedData 2>$null } catch { }
            $script:ARICompletenessTracking.Failures
        }
        @($Failures).Count | Should -Be 1
        $Failures.Call | Should -Be 'Advisor retirement metadata'
        $Failures.Status | Should -Be 'Not JSON'
    }

    It 'records a Resource Graph query that fails after the ARI fallback' {
        $global:FakeAzure.Failures['resources'] = { 'Too Many Requests' }
        InModuleScope AzureResourceInventory {
            # A normal session continues after this error. Do not depend on the preference of the test run.
            $ErrorActionPreference = 'Continue'
            $Rows = Invoke-ARIInventoryLoop -GraphQuery 'resources' -FSubscri @($global:FakeSubscriptionA) -LoopName 'Resources' 2>$null
            @($Rows).Count | Should -Be 0
            $script:ARICompletenessTracking.Queries[0].Failed | Should -BeTrue
            $script:ARICompletenessTracking.Failures[0].Call | Should -Be 'Resource Graph: Resources'
        }
    }

    It 'does not record a query that succeeds with the ARI fallback' {
        $global:FakeAzure.Tables['resources'] = New-FakeResource -Type 'microsoft.test/things' -Name 'a'
        $global:FakeAzure.Failures['resources'] = { Param($Query, $Attempt) if ($Attempt -eq 1) { 'Response too large' } }
        InModuleScope AzureResourceInventory {
            @(Invoke-ARIInventoryLoop -GraphQuery 'resources' -FSubscri @($global:FakeSubscriptionA) -LoopName 'Resources').Count | Should -Be 1
            $script:ARICompletenessTracking.Queries[0].Failed | Should -BeFalse
            $script:ARICompletenessTracking.Failures.Count | Should -Be 0
        }
    }

    It 'stores nothing when tracking is off' {
        InModuleScope AzureResourceInventory {
            Initialize-ARICompleteness -Enabled $false
            Add-ARICompletenessRecord -Kind 'Rest' -Uri 'https://example.invalid/' -StatusCode 500 -ErrorMessage 'x'
            $script:ARICompletenessTracking | Should -BeNullOrEmpty
        }
    }
}
