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

Describe 'Scope of the real ARI queries' {
    BeforeAll {
        $ModuleMap = InModuleScope AzureResourceInventory { Get-ARICompletenessModuleMap }
        # Runs the real ARI extraction and the contract on the queries that it generated
        function Get-ScopeResult {
            Param($Scope)
            Reset-FakeAzure
            InModuleScope AzureResourceInventory -Parameters @{ Scope = $Scope; ModuleMap = $ModuleMap } {
                Param($Scope, $ModuleMap)
                Initialize-ARICompleteness -Enabled $true
                try
                    {
                        $Subscriptions = $global:FakeAzure.Subscriptions
                        $null = Start-ARIGraphExtraction -Subscriptions $Subscriptions -AzureEnvironment 'AzureCloud' @Scope
                        $Baseline = Get-ARICompletenessBaseline -Subscriptions $Subscriptions -AzureEnvironment 'AzureCloud' -RetryDelaySeconds 0 @Scope
                        $Contract = Test-ARICompletenessContract -Tracking $script:ARICompletenessTracking -Baseline $Baseline -ModuleMap $ModuleMap -Detail ([PSCustomObject]@{ Errors = @(); ModulesWithoutId = @(); MissingWorksheets = @(); CacheFiles = 1 }) -ExtractedTypes @() -SkipAPIs $true
                        [PSCustomObject]@{ Contract = $Contract; Baseline = $Baseline; Queries = $script:ARICompletenessTracking.Queries }
                    }
                finally { Initialize-ARICompleteness -Enabled $false }
            }
        }
    }

    It 'accepts <Name>' -ForEach @(
        @{ Name = 'no filter'; Scope = @{} }
        @{ Name = 'one tag key'; Scope = @{ TagKey = @('env') } }
        @{ Name = 'one tag key and value'; Scope = @{ TagKey = @('env'); TagValue = @('prod (eu) | x') } }
        @{ Name = 'several resource groups'; Scope = @{ SubscriptionID = @('x'); ResourceGroup = @('rg-1', 'rg-2') } }
        @{ Name = 'tags that both sides ignore because of a resource group'; Scope = @{ SubscriptionID = @('x'); ResourceGroup = @('rg-1'); TagValue = @('a', 'b') } }
        @{ Name = 'one management group'; Scope = @{ ManagementGroup = @('mg-1') } }
    ) {
        $Result = Get-ScopeResult $Scope
        $Result.Baseline.Error | Should -BeNullOrEmpty
        $Result.Contract.Blocking | Should -BeNullOrEmpty
        $Result.Contract.ScopeDiffers | Should -BeFalse
    }

    It 'blocks <Name>, which ARI filters differently' -ForEach @(
        @{ Name = 'a tag value without a key'; Scope = @{ TagValue = @('prod') }; Generated = "*extend tagValue = tostring(tags``[tagKey``])  and tagValue =~ 'prod'*" }
        @{ Name = 'several tag keys'; Scope = @{ TagKey = @('env', 'owner') }; Generated = "*where tagKey =~ 'env owner'*" }
        @{ Name = 'several tag values'; Scope = @{ TagKey = @('env'); TagValue = @('prod', 'test') }; Generated = "*and tagValue =~ 'prod test'*" }
        @{ Name = 'a backslash that ARI does not escape'; Scope = @{ TagKey = @('env'); TagValue = @('a\b') }; Generated = "*and tagValue =~ 'a\b'*" }
        @{ Name = 'several management groups'; Scope = @{ ManagementGroup = @('mg-1', 'mg-2') }; Generated = "*managementGroupParent.name =~ 'mg-1 mg-2'*" }
    ) {
        $Result = Get-ScopeResult $Scope
        ($Result.Queries | Where-Object LoopName -eq 'Resources').Query | Should -BeLike $Generated
        $Result.Contract.ScopeDiffers | Should -BeTrue
        $Result.Contract.Blocking -join ' ' | Should -Match 'does not apply the requested scope'
    }

    It 'stops ARI itself for several management groups' {
        Reset-FakeAzure
        $global:FakeAzure.Subscriptions = @([PSCustomObject]@{ id = $global:FakeSubscriptionA; name = 'sub-a'; group = 'mg-1' })
        { InModuleScope AzureResourceInventory { Get-ARIManagementGroups -ManagementGroup 'mg-1', 'mg-2' -Subscriptions $global:FakeAzure.Subscriptions } } | Should -Throw 'No Subscriptions found*'
    }

    It 'does not compare when ARI also reads a subscription with the same name outside the management group' {
        Reset-FakeAzure
        $global:FakeAzure.Subscriptions = @(
            [PSCustomObject]@{ id = $global:FakeSubscriptionA; name = 'same'; group = 'mg-1' }
            [PSCustomObject]@{ id = $global:FakeSubscriptionB; name = 'same'; group = 'mg-2' })
        $Snapshot = InModuleScope AzureResourceInventory { Get-ARICompletenessBaseline -Subscriptions $global:FakeAzure.Subscriptions -ManagementGroup 'mg-1' -RetryDelaySeconds 0 }
        $Snapshot.SubscriptionIds.Count | Should -Be 2
        $Snapshot.Error | Should -BeLike 'ARI also read 1 subscriptions outside*'
        $Snapshot.Tables.Count | Should -Be 0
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

Describe 'Comparison and worksheet' {
    BeforeAll {
        # Runs detail, contract, comparison and worksheet with the real inventory module map
        function Invoke-Comparison {
            Param($Arg = @(), $Before, $After, $Extracted = $Arg, $Cache = @{}, $Worksheets = @('Overview', 'Storage Accounts', 'Key Vaults', 'Runbooks', 'Azure AI', 'Managed Identity', 'AdvisorScore'), $Tracking = (New-FakeTracking), $Subscriptions = @([PSCustomObject]@{ id = $global:FakeSubscriptionA; name = 'sub-a' }), $Extra = @{})
            $Folder = New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))
            $CacheFolder = New-Item -ItemType Directory -Path (Join-Path $Folder 'ReportCache')
            foreach ($Name in $Cache.Keys) { ConvertTo-Json -InputObject $Cache[$Name] -Depth 10 | Set-Content (Join-Path $CacheFolder "$Name.json") }
            $File = Join-Path $Folder 'report.xlsx'
            $Excel = Open-ExcelPackage -Path $File -Create
            foreach ($Name in $Worksheets) { $null = Add-Worksheet -ExcelPackage $Excel -WorksheetName $Name }
            Close-ExcelPackage $Excel
            if (!$Before) { $Before = New-FakeSnapshot -Resources $Arg }
            if (!$After) { $After = New-FakeSnapshot -Resources $Arg }
            $Arguments = @{ File = $File; ReportCache = $CacheFolder.FullName; Resources = $Extracted; Before = $Before; After = $After; Subscriptions = $Subscriptions; AzureEnvironment = 'AzureCloud' } + $Extra
            InModuleScope AzureResourceInventory -Parameters @{ Arguments = $Arguments; Tracking = $Tracking } {
                Param($Arguments, $Tracking)
                $script:ARICompletenessTracking = $Tracking
                Start-ARICompletenessReport @Arguments 6>$null
            }
            Read-CompletenessSheet -File $File
        }
        function Get-Row { Param($Sheet, $First) $Sheet.Rows | Where-Object { $_[0] -eq $First } | Select-Object -First 1 }

        $Storage = 1..3 | ForEach-Object { New-FakeResource -Type 'microsoft.storage/storageaccounts' -Name "store$_" }
        $Vault = New-FakeResource -Type 'microsoft.keyvault/vaults' -Name 'vault1'
        $Workflow = New-FakeResource -Type 'microsoft.logic/workflows' -Name 'flow1'
        $Cdn = New-FakeResource -Type 'microsoft.cdn/profiles' -Name 'cdn1'
    }

    It 'matches by resource ID although ARI writes several rows per resource and changes the case' {
        $Rows = foreach ($Item in $Storage) { @{ ID = $Item.id.ToUpper() }; @{ ID = $Item.id } }
        $Sheet = Invoke-Comparison -Arg $Storage -Cache @{ Storage = @{ StorageAccounts = $Rows } }
        (Get-Row $Sheet 'microsoft.storage/storageaccounts')[1..4] | Should -Be 3, 3, 0, 'Match'
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'NO GAPS FOUND among the resources that this identity can see*'
        (Get-Row $Sheet 'Detail coverage of visible resources')[1] | Should -Be '100.0%'
        $Sheet.Worksheets[1] | Should -Be 'Completeness'
    }

    It 'does not call equal counts of different resources a match' {
        $Other = New-FakeResource -Type 'microsoft.storage/storageaccounts' -Name 'other'
        $Sheet = Invoke-Comparison -Arg $Storage -Cache @{ Storage = @{ StorageAccounts = @(@{ ID = $Storage[0].id }, @{ ID = $Storage[1].id }, @{ ID = $Other.id }) } }
        $Row = Get-Row $Sheet 'microsoft.storage/storageaccounts'
        $Row[1..4] | Should -Be 3, 3, 0, 'Count differs'
        $Row[6] | Should -Match 'store3.*other'
    }

    It 'lists missed types: excluded, summary only and not collected' {
        $Lost = New-FakeResource -Type 'microsoft.test/things' -Name 'lost'
        $Sheet = Invoke-Comparison -Arg ($Storage + $Workflow + $Cdn + $Lost) -Extracted ($Storage + $Cdn) -Cache @{ Storage = @{ StorageAccounts = @($Storage | ForEach-Object { @{ ID = $_.id } }) } }
        (Get-Row $Sheet 'microsoft.logic/workflows')[1..4] | Should -Be 1, 0, 1, 'Excluded by ARI'
        (Get-Row $Sheet 'microsoft.cdn/profiles')[1..4] | Should -Be 1, 0, 1, 'Summary only, no detail'
        (Get-Row $Sheet 'microsoft.test/things')[1..4] | Should -Be 1, 0, 1, 'Not collected by ARI'
        (Get-Row $Sheet 'Missed types (no detail in ARI)')[1] | Should -Be 3
        (Get-Row $Sheet 'Detail coverage of visible resources')[1] | Should -Be '50.0%'
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'GAPS FOUND*'
    }

    It 'names the resources that a module filter leaves out' {
        $Accounts = @((New-FakeResource -Type 'microsoft.cognitiveservices/accounts' -Name 'ai1' -Kind 'AIServices'), (New-FakeResource -Type 'microsoft.cognitiveservices/accounts' -Name 'ai2' -Kind 'OpenAI'))
        $Sheet = Invoke-Comparison -Arg $Accounts -Cache @{ AI = @{ AzureAI = @(@{ ID = $Accounts[0].id }) } }
        $Row = Get-Row $Sheet 'microsoft.cognitiveservices/accounts'
        $Row[1..4] | Should -Be 2, 1, 1, 'Count differs'
        $Row[6] | Should -Match 'ai2 \[OpenAI\]'
    }

    It 'counts an automation account that is only listed through its runbooks' {
        $Account = New-FakeResource -Type 'microsoft.automation/automationaccounts' -Name 'auto1'
        $Runbook = New-FakeResource -Type 'microsoft.automation/automationaccounts/runbooks' -Name 'auto1/book1'
        $Sheet = Invoke-Comparison -Arg @($Account, $Runbook) -Cache @{ Management = @{ AutomationAccounts = @(@{ ID = $Runbook.id }) } }
        (Get-Row $Sheet 'microsoft.automation/automationaccounts')[4] | Should -Be 'Match'
        (Get-Row $Sheet 'microsoft.automation/automationaccounts/runbooks')[4] | Should -Be 'Match'
    }

    It 'does not count rows when the worksheet is not in the workbook' {
        $Sheet = Invoke-Comparison -Arg $Vault -Worksheets 'Overview' -Cache @{ Security = @{ Vault = @(@{ ID = $Vault.id }) } }
        (Get-Row $Sheet 'microsoft.keyvault/vaults')[4] | Should -Be 'Summary only, no detail'
        $Sheet.Text | Should -Match 'its worksheet is not in the workbook'
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'INCOMPLETE*'
    }

    It 'says cannot compare for rows without an ID and for REST-only data' {
        $Score = "/subscriptions/$global:FakeSubscriptionA/providers/Microsoft.Advisor/advisorScore/Cost"
        $Sheet = Invoke-Comparison -Arg $Vault -Cache @{ Security = @{ Vault = @(@{ Name = 'vault1' }) }; APIs = @{ AdvisorScore = @(@{ ID = $Score }) } }
        (Get-Row $Sheet 'microsoft.keyvault/vaults')[4] | Should -Be 'Cannot compare'
        (Get-Row $Sheet 'microsoft.advisor/advisorscore')[4] | Should -Be 'Cannot compare'
        (Get-Row $Sheet 'Detail coverage of visible resources')[1] | Should -BeLike 'Not calculated*'
    }

    It 'says cannot compare for a module that has no ID field at all' {
        $Result = InModuleScope AzureResourceInventory -Parameters @{ Vault = $Vault } {
            Param($Vault)
            $Snapshot = New-FakeSnapshot -Resources $Vault
            $Detail = [PSCustomObject]@{ Ids = [System.Collections.Generic.HashSet[string]]::new(); ModulesWithoutId = @('Vault') }
            $Map = [PSCustomObject]@{ Module = 'Vault'; Worksheet = 'Key Vaults'; DetailTypes = @(); ReadTypes = @('microsoft.keyvault/vaults'); Filters = @{} }
            Compare-ARICompleteness -Before $Snapshot -After $Snapshot -ExtractedResources $Vault -Detail $Detail -ModuleMap $Map -Contract ([PSCustomObject]@{ Blocking = @(); ExcludedTypes = @() }) -Tracking (New-FakeTracking)
        }
        $Result.Types[0].Status | Should -Be 'Cannot compare'
    }

    It 'records resources that change during the run and does not blame ARI for them' {
        $Sheet = Invoke-Comparison -Before (New-FakeSnapshot -Resources $Storage[0, 1]) -After (New-FakeSnapshot -Resources $Storage[1, 2]) -Extracted $Storage[0, 1] -Cache @{ Storage = @{ StorageAccounts = @(@{ ID = $Storage[0].id }, @{ ID = $Storage[1].id }) } }
        (Get-Row $Sheet 'microsoft.storage/storageaccounts')[4] | Should -Be 'Changed during run'
        (Get-Row $Sheet 'Resources that appeared or disappeared during the run')[1] | Should -Be 2
        (Get-Row $Sheet 'Appeared during the run')[2] | Should -Be 'store3'
        (Get-Row $Sheet 'Disappeared during the run')[2] | Should -Be 'store1'
    }

    It 'does not say no gaps when all resources without detail appeared during the run' {
        $Sheet = Invoke-Comparison -Before (New-FakeSnapshot) -After (New-FakeSnapshot -Resources $Storage) -Extracted @()
        (Get-Row $Sheet 'microsoft.storage/storageaccounts')[4] | Should -Be 'Changed during run'
        (Get-Row $Sheet 'Detail coverage of visible resources')[1] | Should -Be '0.0%'
        (Get-Row $Sheet 'Result')[1] | Should -Be 'INCOMPLETE: 1 types changed during the run and lack detail'
    }

    It 'still says no gaps when a resource with detail only disappeared' {
        $Sheet = Invoke-Comparison -Before (New-FakeSnapshot -Resources $Storage) -After (New-FakeSnapshot -Resources $Storage[0, 1]) -Extracted $Storage -Cache @{ Storage = @{ StorageAccounts = @($Storage | ForEach-Object { @{ ID = $_.id } }) } }
        (Get-Row $Sheet 'microsoft.storage/storageaccounts')[4] | Should -Be 'Changed during run'
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'NO GAPS FOUND*'
    }

    It 'is incomplete when only the <Name> visibility query failed' -ForEach @(@{ Name = 'first' }, @{ Name = 'second' }) {
        $Snapshots = @{ first = New-FakeSnapshot -Resources $Vault; second = New-FakeSnapshot -Resources $Vault }
        $Snapshots[$Name].VisibilityError = '429 Too Many Requests'
        $Sheet = Invoke-Comparison -Arg $Vault -Before $Snapshots.first -After $Snapshots.second -Cache @{ Security = @{ Vault = @(@{ ID = $Vault.id }) } }
        (Get-Row $Sheet 'microsoft.keyvault/vaults')[4] | Should -Be 'Match'
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'INCOMPLETE*'
        $Sheet.Text | Should -Match 'Match does not prove that every resource was returned'
        if ($Name -eq 'second')
            {
                (Get-Row $Sheet 'microsoft.keyvault/vaults')[6] | Should -Match 'Only for the resources that were returned'
                (Get-Row $Sheet 'Detail coverage of visible resources')[1] | Should -BeLike 'Not calculated*'
            }
    }

    It 'does not show zero for a subscription when <Name>' -ForEach @(
        @{ Name = 'a comparison table was not read'; Change = { Param($After) $After.Tables[0].Complete = $false } }
        @{ Name = 'the snapshot failed'; Change = { Param($After) $After.Error = 'x'; $After.Tables.Clear(); $After.Items.Clear() } }
        @{ Name = 'the visibility query failed'; Change = { Param($After) $After.VisibilityError = 'x'; $After.Items.Clear() } }
        @{ Name = 'the subscription is not visible'; Change = { Param($After) $After.VisibleSubscriptions.Clear(); $After.Items.Clear() } }
    ) {
        $After = New-FakeSnapshot -Resources $Vault
        & $Change $After
        $Sheet = Invoke-Comparison -Arg $Vault -After $After -Cache @{ Security = @{ Vault = @(@{ ID = $Vault.id }) } }
        (Get-Row $Sheet 'sub-a')[2..3] | Should -Be 'Unknown', 'Unknown'
        (Get-Row $Sheet 'microsoft.keyvault/vaults')[4] | Should -Be 'Cannot compare'
        foreach ($Label in 'Resources visible in Resource Graph', 'Of these, resources with ARI detail', 'Resource types visible in Resource Graph', 'Missed types (no detail in ARI)', 'Types with partial or different detail')
            { (Get-Row $Sheet $Label)[1] | Should -BeLike 'Unknown*' }
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'INCOMPLETE*'
        (Get-Row $Sheet 'Detail coverage of visible resources')[1] | Should -BeLike 'Not calculated*'
    }

    It 'does not show a number of resources with detail when <Name>' -ForEach @(
        @{ Name = 'ARI failed to read the table'; Cache = @{ Security = @{ Vault = @() } }; FailedLoop = 'Resources' }
        @{ Name = 'the rows have no ID'; Cache = @{ Security = @{ Vault = @(@{ Name = 'vault1' }) } }; FailedLoop = '' }
    ) {
        $Sheet = Invoke-Comparison -Arg $Vault -Before (New-FakeSnapshot) -Cache $Cache -Tracking (New-FakeTracking -FailedLoop $FailedLoop)
        (Get-Row $Sheet 'sub-a')[2..3] | Should -Be 1, 'Unknown'
        (Get-Row $Sheet 'Of these, resources with ARI detail')[1] | Should -BeLike 'Unknown*'
        (Get-Row $Sheet 'Missed types (no detail in ARI)')[1] | Should -BeLike 'Unknown*'
        (Get-Row $Sheet 'Appeared during the run')[3] | Should -Be 'Unknown'
    }

    It 'does not match a type that is also in a table that was not read' {
        $Before = New-FakeSnapshot -Resources $Storage
        $Before.Items[$Storage[2].id].table = 'networkresources'
        $Sheet = Invoke-Comparison -Before $Before -After (New-FakeSnapshot -Resources $Storage[0, 1] -FailedTable 'networkresources') -Extracted $Storage[0, 1] -Cache @{ Storage = @{ StorageAccounts = @(@{ ID = $Storage[0].id }, @{ ID = $Storage[1].id }) } }
        (Get-Row $Sheet 'microsoft.storage/storageaccounts')[4] | Should -Be 'Cannot compare'
    }

    It 'never matches or lists as missed a type of a table that ARI failed to read' {
        $Sheet = Invoke-Comparison -Arg @($Vault, $Workflow, $Cdn) -Extracted $Vault -Cache @{ Security = @{ Vault = @(@{ ID = $Vault.id }) } } -Tracking (New-FakeTracking -FailedLoop 'Resources')
        foreach ($Type in 'microsoft.keyvault/vaults', 'microsoft.logic/workflows', 'microsoft.cdn/profiles')
            {
                (Get-Row $Sheet $Type)[4] | Should -Be 'Cannot compare'
                (Get-Row $Sheet $Type)[6] | Should -Match "ARI's own query for this table failed"
            }
    }

    It 'does not list resources as appeared or disappeared when <Name>' -ForEach @(
        @{ Name = 'a subscription was added to the scope'; Side = 'Before'; Change = { Param($Snapshot) $Snapshot.SubscriptionIds = @($global:FakeSubscriptionA); [void]$Snapshot.VisibleSubscriptions.Remove($global:FakeSubscriptionB) }; Expected = 'subscriptions in scope or their visibility changed' }
        @{ Name = 'a subscription was removed from the scope'; Side = 'After'; Change = { Param($Snapshot) $Snapshot.SubscriptionIds = @($global:FakeSubscriptionA); [void]$Snapshot.VisibleSubscriptions.Remove($global:FakeSubscriptionB) }; Expected = 'subscriptions in scope or their visibility changed' }
        @{ Name = 'a subscription became visible'; Side = 'Before'; Change = { Param($Snapshot) [void]$Snapshot.VisibleSubscriptions.Remove($global:FakeSubscriptionB) }; Expected = 'subscriptions in scope or their visibility changed' }
        @{ Name = 'a subscription is no longer visible'; Side = 'After'; Change = { Param($Snapshot) [void]$Snapshot.VisibleSubscriptions.Remove($global:FakeSubscriptionB) }; Expected = 'could not be confirmed' }
        @{ Name = 'the first visibility query failed'; Side = 'Before'; Change = { Param($Snapshot) $Snapshot.VisibilityError = '429' }; Expected = 'first visibility query failed' }
        @{ Name = 'the second visibility query failed'; Side = 'After'; Change = { Param($Snapshot) $Snapshot.VisibilityError = '429' }; Expected = 'could not be confirmed' }
    ) {
        $Other = New-FakeResource -Type 'microsoft.test/things' -Name 'other' -Subscription $global:FakeSubscriptionB
        $Both = $global:FakeSubscriptionA, $global:FakeSubscriptionB
        # The other resource is missing in the snapshot that is changed
        $Snapshots = @{ Before = New-FakeSnapshot -Resources $Vault, $Other -Subscriptions $Both; After = New-FakeSnapshot -Resources $Vault, $Other -Subscriptions $Both }
        [void]$Snapshots[$Side].Items.Remove($Other.id)
        & $Change $Snapshots[$Side]
        $Sheet = Invoke-Comparison -Before $Snapshots.Before -After $Snapshots.After -Extracted $Vault -Cache @{ Security = @{ Vault = @(@{ ID = $Vault.id }) } } -Tracking (New-FakeTracking -Subscriptions $Snapshots.After.SubscriptionIds)
        Get-Row $Sheet 'Appeared during the run' | Should -BeNullOrEmpty
        Get-Row $Sheet 'Disappeared during the run' | Should -BeNullOrEmpty
        $Sheet.Text | Should -Not -Match 'No resource appeared or disappeared|\| Changed during run'
        (Get-Row $Sheet 'Resources that appeared or disappeared during the run')[1] | Should -BeLike 'Unknown*'
        (Get-Row $Sheet 'Result')[1] | Should -BeLike "INCOMPLETE*$Expected*"
        if ($Side -eq 'After') { (Get-Row $Sheet 'microsoft.test/things')[4] | Should -Be 'Cannot compare' }
    }

    It 'still lists changes of the subscriptions that are in both snapshots' {
        $Before = New-FakeSnapshot -Resources $Storage[0]
        $After = New-FakeSnapshot -Resources ($Storage[0, 1] + (New-FakeResource -Type 'microsoft.test/things' -Name 'other' -Subscription $global:FakeSubscriptionB)) -Subscriptions $global:FakeSubscriptionA, $global:FakeSubscriptionB
        $Sheet = Invoke-Comparison -Before $Before -After $After -Extracted $Storage[0] -Tracking (New-FakeTracking -Subscriptions $After.SubscriptionIds) -Cache @{ Storage = @{ StorageAccounts = @(@{ ID = $Storage[0].id }) } }
        @($Sheet.Rows | Where-Object { $_[0] -eq 'Appeared during the run' } | ForEach-Object { $_[2] }) | Should -Be 'store2'
        (Get-Row $Sheet 'Resources that appeared or disappeared during the run')[1] | Should -BeLike 'Unknown*'
    }

    It 'reports a throttled comparison query as a failure and never as a match or zero' {
        $Sheet = Invoke-Comparison -After (New-FakeSnapshot -FailedTable 'resources') -Before (New-FakeSnapshot -FailedTable 'resources') -Extracted $Vault -Cache @{ Security = @{ Vault = @(@{ ID = $Vault.id }) } }
        $Row = Get-Row $Sheet 'microsoft.keyvault/vaults'
        $Row[1] | Should -BeNullOrEmpty
        $Row[4] | Should -Be 'Cannot compare'
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'INCOMPLETE*'
        (Get-Row $Sheet 'Resources visible in Resource Graph')[1] | Should -BeLike 'Unknown*'
        (Get-Row $Sheet 'Failed calls of this check')[1] | Should -Be 2
        (Get-Row $Sheet 'Resource Graph resources (after ARI)')[2] | Should -Be '429'
    }

    It 'still compares when only the first snapshot failed, but says that changes are unknown' {
        $Sheet = Invoke-Comparison -Arg $Vault -Before (New-FakeSnapshot -FailedTable 'resources') -Cache @{ Security = @{ Vault = @(@{ ID = $Vault.id }) } }
        (Get-Row $Sheet 'microsoft.keyvault/vaults')[4] | Should -Be 'Match'
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'INCOMPLETE*first snapshot failed*'
        $Sheet.Text | Should -Not -Match 'No resource appeared or disappeared'
    }

    It 'does not say that an empty subscription is complete or proven empty' {
        $Sheet = Invoke-Comparison
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'NOTHING TO COMPARE*does not prove*'
        (Get-Row $Sheet 'Detail coverage of visible resources')[1] | Should -BeLike 'Not calculated*'
        (Get-Row $Sheet 'sub-a')[4] | Should -BeLike 'Visible, zero resources returned*'
    }

    It 'separates a subscription without permission from an empty one' {
        $Snapshot = New-FakeSnapshot -Visible @()
        $Sheet = Invoke-Comparison -Before $Snapshot -After $Snapshot -Extra @{ SubscriptionID = $global:FakeSubscriptionA, $global:FakeSubscriptionB }
        (Get-Row $Sheet 'sub-a')[4] | Should -BeLike 'Not visible in Resource Graph*'
        ($Sheet.Rows | Where-Object { $_[1] -eq $global:FakeSubscriptionB })[4] | Should -BeLike 'Requested, but not returned*'
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'INCOMPLETE*2 subscriptions could not be confirmed*'
    }

    It 'lists failed ARI calls with their count and makes the result incomplete' {
        $Tracking = New-FakeTracking
        1..2 | ForEach-Object { $Tracking.Failures.Add([PSCustomObject]@{ Source = 'ARI'; Call = 'Blob service properties'; Subscription = $global:FakeSubscriptionA; Status = '403'; Error = 'Forbidden'; Table = 'Storage Accounts (blob settings)' }) }
        $Sheet = Invoke-Comparison -Arg $Vault -Cache @{ Security = @{ Vault = @(@{ ID = $Vault.id }) } } -Tracking $Tracking
        (Get-Row $Sheet 'Failed ARI calls')[1] | Should -Be 2
        $Row = Get-Row $Sheet 'Blob service properties'
        $Row[1] | Should -Be "sub-a ($global:FakeSubscriptionA)"
        $Row[2..3] | Should -Be '403', 2
        $Row[5..6] | Should -Be 'Storage Accounts (blob settings)', 'Forbidden'
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'INCOMPLETE*2 ARI calls failed*'
        $Sheet.Text | Should -Not -Match 'No failed call was recorded'
    }

    It 'marks everything cannot compare when <Name>' -ForEach @(
        @{ Name = 'no ARI query was recorded'; Change = { Param($Tracking) $Tracking.Queries.Clear() }; Expected = 'No ARI Resource Graph query was recorded' }
        @{ Name = 'an ARI loop is gone'; Change = { Param($Tracking) $Tracking.Queries.RemoveAt(1) }; Expected = "did not run the expected Resource Graph loop 'Network Resources'" }
        @{ Name = 'an ARI loop reads another table'; Change = { Param($Tracking) $Tracking.Queries[0].Query = 'othertable' }; Expected = "no longer reads the table 'resources'" }
        @{ Name = 'ARI used other subscriptions'; Change = { Param($Tracking) $Tracking.Queries[0].Subscriptions = @('other') }; Expected = 'used other subscriptions' }
    ) {
        $Tracking = New-FakeTracking
        & $Change $Tracking
        $Sheet = Invoke-Comparison -Arg $Vault -Cache @{ Security = @{ Vault = @(@{ ID = $Vault.id }) } } -Tracking $Tracking
        (Get-Row $Sheet 'microsoft.keyvault/vaults')[4] | Should -Be 'Cannot compare'
        $Sheet.Text | Should -Match ([regex]::Escape($Expected))
        if ($Name -eq 'no ARI query was recorded') { (Get-Row $Sheet 'Failed ARI calls')[1] | Should -BeLike 'Unknown*' }
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'INCOMPLETE: ARI internals are not as expected*'
    }

    It 'warns when the exclusion list is not found' {
        $Sheet = Invoke-Comparison -Arg $Workflow -Extracted @() -Tracking (New-FakeTracking -NoExclusion)
        (Get-Row $Sheet 'microsoft.logic/workflows')[4] | Should -Be 'Not collected by ARI'
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'INCOMPLETE*'
    }

    It 'reports a missing report cache' {
        $Sheet = Invoke-Comparison -Arg $Vault
        $Sheet.Text | Should -Match 'no report cache file was found'
        (Get-Row $Sheet 'microsoft.keyvault/vaults')[4] | Should -Be 'Cannot compare'
    }

    It 'writes a failure to the worksheet when the check itself breaks' {
        Mock -ModuleName AzureResourceInventory Compare-ARICompleteness { throw 'Simulated defect' }
        $Sheet = Invoke-Comparison -Arg $Vault -WarningAction SilentlyContinue 3>$null
        (Get-Row $Sheet 'Result')[1] | Should -BeLike 'FAILED*'
        (Get-Row $Sheet 'Error')[1] | Should -Be 'Simulated defect'
    }

    It 'cuts a text that is too long for an Excel cell' {
        Mock -ModuleName AzureResourceInventory Compare-ARICompleteness { throw ('x' * 40000) }
        $Sheet = Invoke-Comparison -Arg $Vault 3>$null
        (Get-Row $Sheet 'Error')[1].Length | Should -BeLessThan 32767
    }

    It 'keeps the source of the pivot tables that are already in the workbook' {
        $File = Join-Path $TestDrive 'pivot.xlsx'
        $Excel = 1..3 | ForEach-Object { [PSCustomObject]@{ Region = "region$_"; Size = $_ } } | Export-Excel -Path $File -WorksheetName 'Storage Accounts' -TableName 'StorAccTable_3' -PassThru
        $null = Add-Worksheet -ExcelPackage $Excel -WorksheetName 'Overview'
        Add-PivotTable -ExcelPackage $Excel -PivotTableName 'P0' -Address $Excel.Workbook.Worksheets['Overview'].Cells['A1'] -SourceWorkSheet 'Storage Accounts' -SourceRange $Excel.Workbook.Worksheets['Storage Accounts'].Tables[0] -PivotRows 'Region' -PivotData @{ Size = 'Sum' } -IncludePivotChart
        Close-ExcelPackage $Excel

        InModuleScope AzureResourceInventory -Parameters @{ File = $File } { Param($File) Build-ARICompletenessReport -File $File -ErrorMessage 'Simulated defect' }

        # Read from the file, because Excel repairs the workbook and removes the pivot table when the source is not valid
        $Zip = [System.IO.Compression.ZipFile]::OpenRead($File)
        try
            {
                $Entry = @($Zip.Entries | Where-Object { $_.FullName -match 'pivotCacheDefinition\d+\.xml$' })
                $Entry.Count | Should -Be 1
                $Reader = [System.IO.StreamReader]::new($Entry[0].Open())
                $Source = ([xml]$Reader.ReadToEnd()).pivotCacheDefinition.cacheSource.worksheetSource
                $Reader.Dispose()
            }
        finally { $Zip.Dispose() }
        $Source.sheet | Should -Be 'Storage Accounts'
        $Source.name | Should -Be 'StorAccTable_3'
        $Source.HasAttribute('ref') | Should -BeFalse
        (Read-CompletenessSheet -File $File).Worksheets | Should -Contain 'Completeness'
    }

    It 'says what Resource Graph does not cover and keeps names that start with = as text' {
        $Odd = New-FakeResource -Type 'microsoft.test/things' -Name '=1+1'
        $Sheet = Invoke-Comparison -Before (New-FakeSnapshot) -After (New-FakeSnapshot -Resources $Odd) -Extracted @()
        (Get-Row $Sheet 'Appeared during the run')[2] | Should -Be '=1+1'
        $Sheet.Text | Should -Match 'It does not cover every resource that exists'
        $Sheet.Text | Should -Match 'silently leaves out resources that the identity cannot read'
    }
}
