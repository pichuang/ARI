BeforeAll {
    . "$PSScriptRoot/../Modules/Private/1.ExtractionFunctions/Start-ARIGraphExtraction.ps1"
    function Invoke-ARIInventoryLoop {
        param($GraphQuery, $FSubscri, $LoopName)
        $Queries[$LoopName] = $GraphQuery
    }
}

Describe 'Resource Graph tag filters' {
    BeforeEach {
        $Queries = @{}
        $Scope = @{ Subscriptions = [pscustomobject]@{ id = 'sub-a' }; SubscriptionID = 'sub-a' }
    }

    It 'applies both filters to the same tag alongside resource group scope and retains all tags' {
        $null = Start-ARIGraphExtraction @Scope -ResourceGroup @('group') -TagKey @('ENV') -TagValue @('test') -IncludeTags ([switch]$true)
        foreach ($Name in 'Resources', 'Network Resources', 'SupportTickets', 'Backup Items', 'Virtual Desktop', 'Subscriptions and Resource Groups') {
            $Query = $Queries[$Name]
            $Query | Should -Match ([regex]::Escape("resourceGroup in~ ('group')"))
            $Query | Should -Match 'mv-expand matchedTag = tags'
            $Query | Should -Match 'tagKey in~ \("ENV"\).*tagValue in~ \("test"\)'
            $Query | Should -Match 'extendedLocation,tags'
        }
    }

    It 'accepts quoted values without a key and collapses multiple matches' {
        $null = Start-ARIGraphExtraction @Scope -TagValue @("it's tagged", 'a"b')
        $Queries.Resources | Should -Not -Match 'where tagKey'
        $Queries.Resources | Should -Match ([regex]::Escape('tagValue in~ ("it''s tagged","a\"b")'))
        $Queries.Resources | Should -Match 'summarize arg_max\(tagKey, \*\) by id'
    }

    It 'matches multiple keys without requiring a value on AVD resources' {
        $null = Start-ARIGraphExtraction @Scope -TagKey @('env', 'owner')
        $Queries['Virtual Desktop'] | Should -Match 'tagKey in~ \("env","owner"\)'
        $Queries['Virtual Desktop'] | Should -Not -Match 'where tagValue'
        $Queries['Virtual Desktop'] | Should -Match 'summarize arg_max'
    }
}
