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

Describe 'Inventory module map' {
    BeforeAll {
        $Map = InModuleScope AzureResourceInventory { Get-ARICompletenessModuleMap }
    }

    It 'understands every inventory module of this repository' {
        $Count = @(Get-ChildItem (Join-Path (Split-Path $PSScriptRoot -Parent) 'Modules/Public/InventoryModules/*/*.ps1')).Count
        @($Map).Count | Should -Be $Count
        @($Map | Where-Object Problem | ForEach-Object { $_.Module + ': ' + $_.Problem }) | Should -BeNullOrEmpty
    }

    It 'separates types with detail from types that only enrich other rows' {
        $Firewall = $Map | Where-Object Module -eq 'AzureFirewall'
        $Firewall.DetailTypes | Should -Be 'microsoft.network/azurefirewalls'
        $Firewall.ReadTypes | Should -Contain 'microsoft.network/firewallpolicies'
    }

    It 'finds both types of a module that writes two kinds of rows, and a worksheet name held in a variable' {
        ($Map | Where-Object Module -eq 'AutomationAccounts').DetailTypes | Sort-Object | Should -Be 'microsoft.automation/automationaccounts', 'microsoft.automation/automationaccounts/runbooks'
        ($Map | Where-Object Module -eq 'VirtualMachine').Worksheet | Should -Be 'Virtual Machines'
    }

    It 'reports a module that does not have the expected structure' {
        $Folder = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'Modules/Test') -Force
        'If ($Task -eq "Processing") { $a = $Resources | Where-Object { $_.TYPE -eq "microsoft.test/things" }; foreach ($1 in $a) { @{ "Name" = $1.name } } }' | Set-Content (Join-Path $Folder 'Broken.ps1')
        $Result = InModuleScope AzureResourceInventory -Parameters @{ Path = $Folder.Parent.FullName } { Param($Path) Get-ARICompletenessModuleMap -InventoryModulesPath $Path }
        $Result.Problem | Should -Match "no 'ID' field"
        $Result.Problem | Should -Match 'worksheet name'
    }
}

Describe 'Comparison queries' {
    It 'has no type exclusion and uses the ARI filter precedence' {
        InModuleScope AzureResourceInventory {
            $Queries = Get-ARICompletenessQuery -SubscriptionID 'x' -ResourceGroup 'rg-1', 'rg-2' -TagKey 'env' -AzureEnvironment 'AzureCloud'
            $Queries.Table | Should -Be 'resources', 'networkresources', 'supportresources', 'recoveryservicesresources', 'desktopvirtualizationresources'
            $Queries[0].Query | Should -BeLike "*resourceGroup in~ ('rg-1','rg-2')*"
            $Queries.Query -join ' ' | Should -Not -Match '!in|tagKey'
        }
    }

    It 'matches every given tag and escapes quotes' {
        InModuleScope AzureResourceInventory {
            $Queries = Get-ARICompletenessQuery -TagKey 'env', "o'wner" -TagValue 'prod' -AzureEnvironment 'AzureCloud'
            $Queries[0].Query | Should -BeLike "*where tagKey in~ ('env','o\'wner') and tagValue in~ ('prod')*"
            $Queries[4].Query | Should -Not -Match 'tagKey'
        }
    }

    It 'filters by management group' {
        InModuleScope AzureResourceInventory {
            $Queries = Get-ARICompletenessQuery -ManagementGroup 'mg-1' -AzureEnvironment 'AzureUSGovernment'
            $Queries[0].Query | Should -BeLike "*tostring(managementGroupParent.name) in~ ('mg-1')*"
            $Queries.Table | Should -Not -Contain 'supportresources'
        }
    }

    It 'keeps spaces and pipes in a tag value' {
        InModuleScope AzureResourceInventory {
            (Get-ARICompletenessQuery -TagValue 'a  | b')[0].Query | Should -BeLike "*tagValue in~ ('a  | b')*"
        }
    }

    It 'uses only read queries' {
        $Text = Get-ChildItem (Join-Path (Split-Path $PSScriptRoot -Parent) 'Modules/Private/5.CompletenessFunctions/*.ps1') | Get-Content -Raw
        $Text -join "`n" | Should -Not -Match '\b(New|Set|Remove|Update|Add|Start|Stop|Invoke)-Az|Invoke-RestMethod|Invoke-WebRequest'
    }
}

Describe 'Resource Graph search' {
    BeforeEach { Reset-FakeAzure }

    It 'reads every page and more than 200 subscriptions' {
        $Ids = 1..250 | ForEach-Object { '00000000-0000-0000-0000-{0:d12}' -f $_ }
        $global:FakeAzure.PageSize = 40
        $global:FakeAzure.Tables['resources'] = foreach ($Id in $Ids) { New-FakeResource -Type 'microsoft.test/things' -Name 'a' -Subscription $Id }
        InModuleScope AzureResourceInventory -Parameters @{ Ids = $Ids } {
            Param($Ids)
            $Result = Invoke-ARICompletenessSearch -Query 'resources' -SubscriptionIds $Ids -RetryDelaySeconds 0
            $Result.Complete | Should -BeTrue
            $Result.Rows.Count | Should -Be 250
        }
    }

    It 'retries throttling and then succeeds' {
        $global:FakeAzure.Tables['resources'] = New-FakeResource -Type 'microsoft.test/things' -Name 'a'
        $global:FakeAzure.Failures['resources'] = { Param($Query, $Attempt) if ($Attempt -le 2) { 'Too Many Requests' } }
        InModuleScope AzureResourceInventory {
            $Result = Invoke-ARICompletenessSearch -Query 'resources' -SubscriptionIds $global:FakeSubscriptionA -RetryDelaySeconds 0
            $Result.Complete | Should -BeTrue
            $Result.Rows.Count | Should -Be 1
        }
    }

    It 'reports <Name> as an error and not as an empty result' -ForEach @(
        @{ Name = 'lasting throttling'; Message = 'Too Many Requests'; Attempts = 4 }
        @{ Name = 'missing permission'; Message = 'AuthorizationFailed: no permission'; Attempts = 1 }
    ) {
        $global:FakeAzure.Failures['resources'] = { $Message }.GetNewClosure()
        $Result = InModuleScope AzureResourceInventory { Invoke-ARICompletenessSearch -Query 'resources' -SubscriptionIds $global:FakeSubscriptionA -RetryDelaySeconds 0 }
        $Result.Complete | Should -BeFalse
        $Result.Error | Should -Be $Message
        $global:FakeAzure.Attempts['resources'] | Should -Be $Attempts
    }

    It 'reports <Total> rows that are cut to <Size> without a token' -ForEach @(@{ Total = 51; Size = 50 }, @{ Total = 1001; Size = 1000 }, @{ Total = 1; Size = 0 }) {
        $global:FakeAzure.NoToken = $true
        $global:FakeAzure.PageSize = $Size
        $global:FakeAzure.Tables['resources'] = 1..$Total | ForEach-Object { [PSCustomObject]@{ id = "id$_"; subscriptionId = $global:FakeSubscriptionA } }
        $Result = InModuleScope AzureResourceInventory { Invoke-ARICompletenessSearch -Query 'resources' -SubscriptionIds $global:FakeSubscriptionA -RetryDelaySeconds 0 }
        $Result.Complete | Should -BeFalse
        $Result.Status | Should -Be 'Not confirmed'
        $Result.Error | Should -BeLike "*returned $Size distinct IDs but counts $Total.*"
    }

    It 'accepts <Name>' -ForEach @(
        @{ Name = 'an empty table'; Ids = @() }
        @{ Name = 'exactly one full page'; Ids = 1..1000 }
        @{ Name = 'several rows with the same ID'; Ids = @(1, 1, 2, 2, 2) }
    ) {
        $global:FakeAzure.Tables['resources'] = $Ids | ForEach-Object { [PSCustomObject]@{ id = "id$_"; subscriptionId = $global:FakeSubscriptionA } }
        $Result = InModuleScope AzureResourceInventory { Invoke-ARICompletenessSearch -Query 'resources' -SubscriptionIds $global:FakeSubscriptionA -RetryDelaySeconds 0 }
        $Result.Complete | Should -BeTrue
        $Result.Rows.Count | Should -Be $Ids.Count
        $global:FakeAzure.Queries.Count | Should -Be 2
        $global:FakeAzure.Queries[1] | Should -Be 'resources | extend id = tolower(id) | distinct id | summarize Total = count()'
    }

    It 'detects a row that is skipped between pages, although the number of rows is right' {
        $global:FakeAzure.PageSize = 2
        $Row = { Param($Id) [PSCustomObject]@{ id = $Id; subscriptionId = $global:FakeSubscriptionA } }
        $global:FakeAzure.OnQuery = {
            Param($Query)
            # The pages show id1 twice and never id2. The count sees both.
            $Ids = if ($Query -match 'summarize') { 'id1', 'id1', 'id2' } else { 'id1', 'id1', 'id1' }
            $global:FakeAzure.Tables['resources'] = $Ids | ForEach-Object { & $Row $_ }
        }.GetNewClosure()
        $Result = InModuleScope AzureResourceInventory { Invoke-ARICompletenessSearch -Query 'resources' -SubscriptionIds $global:FakeSubscriptionA -RetryDelaySeconds 0 }
        $Result.Complete | Should -BeFalse
        $Result.Rows.Count | Should -Be 3
    }

    It 'reads again when a resource changes between read and count, without keeping rows twice' {
        $global:FakeAzure.CountOffset = 2
        $global:FakeAzure.Tables['resources'] = 1..3 | ForEach-Object { [PSCustomObject]@{ id = "id$_"; subscriptionId = $global:FakeSubscriptionA } }
        $Result = InModuleScope AzureResourceInventory { Invoke-ARICompletenessSearch -Query 'resources' -SubscriptionIds $global:FakeSubscriptionA -RetryDelaySeconds 0 }
        $Result.Complete | Should -BeTrue
        $Result.Rows.Count | Should -Be 3
        $global:FakeAzure.Queries.Count | Should -Be 6
    }

    It 'cannot detect a swapped ID when the counts are equal, as documented' {
        $global:FakeAzure.OnQuery = {
            Param($Query)
            $Id = if ($Query -match 'summarize') { 'new' } else { 'old' }
            $global:FakeAzure.Tables['resources'] = [PSCustomObject]@{ id = $Id; subscriptionId = $global:FakeSubscriptionA }
        }
        $Result = InModuleScope AzureResourceInventory { Invoke-ARICompletenessSearch -Query 'resources' -SubscriptionIds $global:FakeSubscriptionA -RetryDelaySeconds 0 }
        $Result.Complete | Should -BeTrue
        $Result.Rows.id | Should -Be 'old'
    }

    It 'reports a count query that fails' {
        $global:FakeAzure.Failures['resources'] = { Param($Query) if ($Query -match 'summarize') { 'Too Many Requests' } }
        $Result = InModuleScope AzureResourceInventory { Invoke-ARICompletenessSearch -Query 'resources' -SubscriptionIds $global:FakeSubscriptionA -RetryDelaySeconds 0 }
        $Result.Complete | Should -BeFalse
        $Result.Error | Should -Be 'Too Many Requests'
    }

    It 'does not send a query without a subscription' {
        $Result = InModuleScope AzureResourceInventory { Invoke-ARICompletenessSearch -Query 'resources' -SubscriptionIds @() }
        $Result.Complete | Should -BeFalse
        $global:FakeAzure.Queries.Count | Should -Be 0
    }
}

Describe 'Management group snapshot' {
    BeforeEach {
        Reset-FakeAzure
        $Ids = 1..1001 | ForEach-Object { '00000000-0000-0000-0000-{0:d12}' -f $_ }
        $global:FakeAzure.Subscriptions = foreach ($Id in $Ids) { [PSCustomObject]@{ id = $Id; name = "sub-$Id" } }
    }

    It 'does not compare when ARI leaves out subscriptions after the first 1000' {
        $Snapshot = InModuleScope AzureResourceInventory { Get-ARICompletenessBaseline -Subscriptions $global:FakeAzure.Subscriptions -ManagementGroup 'mg-1' -RetryDelaySeconds 0 }
        $Snapshot.Error | Should -BeLike 'ARI left out 1 subscriptions*'
        $Snapshot.Tables.Count | Should -Be 0
    }

    It 'takes the snapshot when ARI has every subscription' {
        $global:FakeAzure.Subscriptions = $global:FakeAzure.Subscriptions[0..999]
        $Snapshot = InModuleScope AzureResourceInventory { Get-ARICompletenessBaseline -Subscriptions $global:FakeAzure.Subscriptions -ManagementGroup 'mg-1' -RetryDelaySeconds 0 }
        $Snapshot.Error | Should -BeNullOrEmpty
        $Snapshot.SubscriptionIds.Count | Should -Be 1000
        $Snapshot.Tables.Count | Should -Be 5
    }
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
