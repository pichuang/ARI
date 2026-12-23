<#
Simulated Azure for the completeness tests. Nothing in here connects to Azure:
- Az cmdlets are replaced by global functions that read $global:FakeAzure
- REST calls go to a listener on 127.0.0.1
All names and IDs are made up.
#>

$global:FakeSubscriptionA = '00000000-0000-0000-0000-00000000000a'
$global:FakeSubscriptionB = '00000000-0000-0000-0000-00000000000b'

function global:New-FakeResource {
    Param($Type, $Name, $Subscription = $global:FakeSubscriptionA, $ResourceGroup = 'rg-test', $Kind = '', $Properties = @{}, $Id)
    if (!$Id)
        {
            $Parts = $Type.Split('/')
            $Names = $Name.Split('/')
            $Id = "/subscriptions/$Subscription/resourceGroups/$ResourceGroup/providers/$($Parts[0])"
            for ($Index = 1; $Index -lt $Parts.Count; $Index++) { $Id += '/' + $Parts[$Index] + '/' + $Names[$Index - 1] }
        }
    [PSCustomObject]@{
        id = $Id; name = $Name.Split('/')[-1]; type = $Type.ToLowerInvariant(); tenantId = '00000000-0000-0000-0000-000000000000'; kind = $Kind
        location = 'testregion'; resourceGroup = $ResourceGroup; subscriptionId = $Subscription; managedBy = ''
        sku = [PSCustomObject]@{ name = 'Standard'; tier = 'Standard'; family = 'A' }; plan = $null
        properties = [PSCustomObject]$Properties; identity = $null; zones = $null; extendedLocation = $null
    }
}

function global:Reset-FakeAzure {
    $global:FakeAzure = @{
        Subscriptions  = @([PSCustomObject]@{ id = $global:FakeSubscriptionA; name = 'sub-a' })
        Visible        = $null          # null: every subscription is visible in Resource Graph
        Tables         = @{}            # table name -> resources
        Failures       = @{}            # table name -> { Param($Query, $Attempt) returns an error text or nothing }
        Attempts       = @{}
        OnQuery        = $null          # script block that can change Tables while ARI runs
        Queries        = [System.Collections.Generic.List[string]]::new()
        TokenError     = ''
        PageSize       = 1000
        NoToken        = $false         # true: truncate without a token
        CountOffset    = 0              # number of counts that are one too high
    }
}

function global:Search-AzGraph {
    [CmdletBinding()]
    Param([string]$Query, [int]$First = 100, [string[]]$Subscription, [string]$SkipToken)

    # Like the real cmdlet, use the preference of the caller
    if (!$PSBoundParameters.ContainsKey('ErrorAction')) { $ErrorActionPreference = $PSCmdlet.GetVariableValue('ErrorActionPreference') }

    $Table = ($Query.Trim() -split '\s')[0].ToLowerInvariant()
    $global:FakeAzure.Queries.Add($Query)
    if ($global:FakeAzure.OnQuery) { & $global:FakeAzure.OnQuery $Query }

    if ($global:FakeAzure.Failures.ContainsKey($Table))
        {
            $global:FakeAzure.Attempts[$Table] = 1 + [int]$global:FakeAzure.Attempts[$Table]
            $Message = & $global:FakeAzure.Failures[$Table] $Query $global:FakeAzure.Attempts[$Table]
            # Search-AzGraph writes non-terminating errors
            if ($Message) { Write-Error $Message; return }
        }

    $Rows = if ($Table -eq 'resourcecontainers')
        {
            $Members = if ($Query -match "managementGroupParent\.name\)? (?:=~|in~) \(?('[^)|]*')") { $Matches[1] -split "','" | ForEach-Object { $_.Trim("'") } }
            foreach ($Item in $global:FakeAzure.Subscriptions)
                {
                    if ($Members -and $Item.group -and $Item.group -notin $Members) { continue }
                    if ($null -eq $global:FakeAzure.Visible -or $Item.id -in $global:FakeAzure.Visible)
                        { New-FakeResource -Type 'microsoft.resources/subscriptions' -Name $Item.name -Subscription $Item.id -Id "/subscriptions/$($Item.id)" }
                }
        }
        else { $global:FakeAzure.Tables[$Table] }

    $Rows = @($Rows | Where-Object { $_ -and (!$Subscription -or $_.subscriptionId -in $Subscription) })
    if ($Query -match "type !in \(([^)]*)\)") { $Excluded = $Matches[1] -split ',' | ForEach-Object { $_.Trim(" '") }; $Rows = @($Rows | Where-Object { $_.type -notin $Excluded }) }
    if ($Query -match "resourceGroup in~ \(([^)]*)\)") { $Groups = $Matches[1] -split ',' | ForEach-Object { $_.Trim(" '") }; $Rows = @($Rows | Where-Object { $_.resourceGroup -in $Groups }) }

    # The count is not paged. CountOffset simulates resources that change between read and count.
    if ($Query -match '\| summarize Total = count\(\)$')
        {
            $Total = @($Rows.id | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique).Count
            if ($global:FakeAzure.CountOffset -gt 0) { $global:FakeAzure.CountOffset--; $Total++ }
            Write-Output -InputObject ([System.Collections.ArrayList]@([PSCustomObject]@{ Total = $Total })) -NoEnumerate
            return
        }

    $Skip = [int]$SkipToken
    $Size = [math]::Min($First, $global:FakeAzure.PageSize)
    $Page = [System.Collections.ArrayList]@($Rows | Select-Object -Skip $Skip -First $Size)
    $Next = if (!$global:FakeAzure.NoToken -and $Rows.Count -gt $Skip + $Size) { [string]($Skip + $Size) } else { $null }
    Add-Member -InputObject $Page -NotePropertyName SkipToken -NotePropertyValue $Next
    Write-Output -InputObject $Page -NoEnumerate
}

function global:Get-AzSubscription { [CmdletBinding()] Param($TenantId) $global:FakeAzure.Subscriptions }
function global:Get-AzContext { [CmdletBinding()] Param() [PSCustomObject]@{ Environment = [PSCustomObject]@{ ResourceManagerUrl = 'https://management.azure.com/' } } }
function global:Get-AzAccessToken {
    [CmdletBinding()] Param([switch]$AsSecureString)
    if ($global:FakeAzure.TokenError) { throw $global:FakeAzure.TokenError }
    [PSCustomObject]@{ Token = (ConvertTo-SecureString 'simulated' -AsPlainText -Force) }
}
function global:Get-AzComputeResourceSku { [CmdletBinding()] Param([Parameter(Position = 0)]$Location) }

# Answers each path with the first matching rule: @{ Match = 'regex'; Status = 403; Body = '...' }
function global:Start-FakeRestServer {
    Param($Rules)
    $Probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $Probe.Start(); $Port = $Probe.LocalEndpoint.Port; $Probe.Stop()
    $Listener = [System.Net.HttpListener]::new()
    $Listener.Prefixes.Add("http://127.0.0.1:$Port/")
    $Listener.Start()
    $Job = Start-ThreadJob -Name 'FakeRestServer' -ArgumentList $Listener, $Rules -ScriptBlock {
        Param($Listener, $Rules)
        while ($Listener.IsListening)
            {
                try { $Context = $Listener.GetContext() } catch { break }
                $Rule = $Rules | Where-Object { $Context.Request.RawUrl -match $_.Match } | Select-Object -First 1
                if (!$Rule) { $Rule = @{ Status = 200; Body = '{"value":[]}' } }
                $Bytes = [System.Text.Encoding]::UTF8.GetBytes([string]$Rule.Body)
                $Context.Response.StatusCode = $Rule.Status
                $Context.Response.ContentType = if ($Rule.Type) { $Rule.Type } else { 'application/json' }
                if ($Rule.RetryAfter) { $Context.Response.Headers.Add('Retry-After', [string]$Rule.RetryAfter) }
                $Context.Response.OutputStream.Write($Bytes, 0, $Bytes.Length)
                $Context.Response.Close()
            }
    }
    [PSCustomObject]@{ Url = "http://127.0.0.1:$Port"; Listener = $Listener; Job = $Job }
}

function global:Stop-FakeRestServer {
    Param($Server)
    if (!$Server) { return }
    $Server.Listener.Stop(); $Server.Listener.Close()
    $Server.Job | Remove-Job -Force
}

function global:New-FakeSnapshot {
    Param($Resources = @(), $Subscriptions = @($global:FakeSubscriptionA), $FailedTable, $ErrorText = 'Too Many Requests', $Visible)
    $Snapshot = [PSCustomObject]@{
        StartTime = [datetime]'2020-01-01T00:00:00Z'; EndTime = [datetime]'2020-01-01T00:01:00Z'
        Items = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
        Tables = [System.Collections.Generic.List[object]]::new(); SubscriptionIds = $Subscriptions
        VisibleSubscriptions = [System.Collections.Generic.HashSet[string]]::new([string[]]@($(if ($null -ne $Visible) { $Visible } else { $Subscriptions })), [System.StringComparer]::OrdinalIgnoreCase)
        VisibilityError = ''; Error = ''
    }
    foreach ($Pair in @(@('resources', 'Resources'), @('networkresources', 'Network Resources'), @('supportresources', 'SupportTickets'), @('recoveryservicesresources', 'Backup Items'), @('desktopvirtualizationresources', 'Virtual Desktop')))
        {
            $Failed = $Pair[0] -eq $FailedTable
            $Snapshot.Tables.Add([PSCustomObject]@{ Table = $Pair[0]; LoopName = $Pair[1]; Complete = !$Failed; Status = $(if ($Failed) { '429' }); Error = $(if ($Failed) { $ErrorText }) })
        }
    foreach ($Item in $Resources)
        {
            $Snapshot.Items[$Item.id] = [PSCustomObject]@{ id = $Item.id; name = $Item.name; type = $Item.type; kind = $Item.kind; subscriptionId = $Item.subscriptionId; table = 'resources' }
        }
    $Snapshot
}

function global:New-FakeTracking {
    Param($Subscriptions = @($global:FakeSubscriptionA), $FailedLoop, [switch]$NoExclusion)
    $Tracking = @{ RestCalls = 8; Queries = [System.Collections.Generic.List[object]]::new(); Failures = [System.Collections.Generic.List[object]]::new() }
    foreach ($Pair in @(@('resources', 'Resources'), @('networkresources', 'Network Resources'), @('SupportResources', 'SupportTickets'), @('recoveryservicesresources', 'Backup Items'), @('desktopvirtualizationresources', 'Virtual Desktop')))
        {
            $Query = $Pair[0]
            if ($Pair[0] -eq 'resources' -and !$NoExclusion) { $Query += " | where type !in ('microsoft.logic/workflows','microsoft.compute/snapshots')" }
            $Tracking.Queries.Add([PSCustomObject]@{ LoopName = $Pair[1]; Query = $Query; Subscriptions = $Subscriptions; Failed = $Pair[1] -eq $FailedLoop })
        }
    $Tracking
}

# Reads a section of the Completeness worksheet as text rows
function global:Read-CompletenessSheet {
    Param($File)
    $Excel = Open-ExcelPackage -Path $File
    $Sheet = $Excel.Workbook.Worksheets['Completeness']
    $Names = @($Excel.Workbook.Worksheets.Name)
    $Rows = if ($Sheet) { foreach ($Row in 1..$Sheet.Dimension.End.Row) { , @(foreach ($Column in 1..7) { $Sheet.Cells[$Row, $Column].Value }) } }
    Close-ExcelPackage $Excel -NoSave
    [PSCustomObject]@{ Worksheets = $Names; Rows = @($Rows); Text = (@($Rows | ForEach-Object { $_ -join ' | ' }) -join "`n") }
}
