<#
.Synopsis
Reads from the inventory modules which resource types they write to which worksheet.

.DESCRIPTION
Parses every inventory module without running it. For each module it returns the types it reads,
the types whose resource ID ends up in the 'ID' field of a row (DetailTypes) and the worksheet.
A type that is only read to enrich another resource is in ReadTypes but not in DetailTypes.
Problem is set when a module does not follow this structure.

.Link
https://github.com/microsoft/ARI/Modules/Private/5.CompletenessFunctions/Get-ARICompletenessModuleMap.ps1

.COMPONENT
This PowerShell Module is part of Azure Resource Inventory (ARI).

.NOTES
Version: 3.6.17
First Release Date: 23rd Dec, 2026
Authors: ARI Contributors
#>

function Get-ARICompletenessModuleMap {
    Param($InventoryModulesPath)

    if (!$InventoryModulesPath)
        {
            $InventoryModulesPath = Join-Path (Get-Item $PSScriptRoot).Parent.Parent 'Public' 'InventoryModules'
        }

    foreach ($File in (Get-ChildItem -Path (Join-Path $InventoryModulesPath '*' '*.ps1')))
        {
            $ParseErrors = $null
            $Ast = [System.Management.Automation.Language.Parser]::ParseFile($File.FullName, [ref]$null, [ref]$ParseErrors)

            $VariableTypes = @{}
            $Filters = @{}
            $Constants = @{}
            $AddTypes = {
                Param($Variable, $Types)
                if (!$VariableTypes.ContainsKey($Variable)) { $VariableTypes[$Variable] = [System.Collections.Generic.HashSet[string]]::new() }
                foreach ($Type in $Types) { [void]$VariableTypes[$Variable].Add($Type) }
            }

            $Nodes = $Ast.FindAll({ Param($Node)
                    $Node -is [System.Management.Automation.Language.AssignmentStatementAst] -or
                    $Node -is [System.Management.Automation.Language.ForEachStatementAst] }, $true)

            foreach ($Node in $Nodes)
                {
                    # foreach ($1 in $vm): $1 has the types of $vm
                    if ($Node -is [System.Management.Automation.Language.ForEachStatementAst])
                        {
                            $Source = [regex]::Match($Node.Condition.Extent.Text.Trim(), '^\$(\w+)$').Groups[1].Value
                            if ($Source -and $VariableTypes.ContainsKey($Source)) { & $AddTypes $Node.Variable.VariablePath.UserPath $VariableTypes[$Source] }
                            continue
                        }

                    $Name = $Node.Left.Extent.Text.TrimStart('$')
                    $Text = $Node.Right.Extent.Text
                    if ($Text -match '^\s*([''"])([^''"$]*)\1\s*$') { $Constants[$Name] = $Matches[2] }

                    $Source = [regex]::Match($Text, '^\s*\$(\w+)\s*\|\s*Where-Object', 'IgnoreCase').Groups[1].Value
                    if ($Source -eq 'Resources')
                        {
                            $Types = @([regex]::Matches($Text, '\$_\.TYPE\s+-eq\s+[''"]([^''"]+)[''"]', 'IgnoreCase') | ForEach-Object { $_.Groups[1].Value.ToLowerInvariant() })
                            & $AddTypes $Name $Types
                            $Extra = [regex]::Match($Text, '\$_\.TYPE\s+-eq\s+[''"][^''"]+[''"]\s+-and\s+(.+?)\s*\}\s*$', 'IgnoreCase, Singleline').Groups[1].Value
                            if ($Extra) { foreach ($Type in $Types) { $Filters[$Type] = $Extra } }
                        }
                    elseif ($Source -and $VariableTypes.ContainsKey($Source)) { & $AddTypes $Name $VariableTypes[$Source] }
                }

            $DetailTypes = [System.Collections.Generic.HashSet[string]]::new()
            $HasId = $false
            foreach ($Table in $Ast.FindAll({ Param($Node) $Node -is [System.Management.Automation.Language.HashtableAst] }, $true))
                {
                    foreach ($Pair in $Table.KeyValuePairs)
                        {
                            if ($Pair.Item1.Extent.Text.Trim("'", '"') -ne 'ID') { continue }
                            $Source = [regex]::Match($Pair.Item2.Extent.Text, '^\$(\w+)\.id$', 'IgnoreCase').Groups[1].Value
                            $HasId = $true
                            if ($Source -and $VariableTypes.ContainsKey($Source)) { $DetailTypes.UnionWith([string[]]@($VariableTypes[$Source])) }
                        }
                }

            $Worksheet = ''
            foreach ($Command in $Ast.FindAll({ Param($Node) $Node -is [System.Management.Automation.Language.CommandAst] -and $Node.GetCommandName() -eq 'Export-Excel' }, $true))
                {
                    if ($Command.Extent.Text -match '-WorksheetName\s+(?:''([^'']+)''|"([^"$]+)"|\$(\w+))')
                        {
                            $Worksheet = if ($Matches[3]) { $Constants[$Matches[3]] } else { [string]$Matches[1] + [string]$Matches[2] }
                        }
                }

            $Problem = @(
                if ($ParseErrors) { 'the file has syntax errors' }
                if (!$HasId) { "no 'ID' field was found in its rows" }
                elseif ($DetailTypes.Count -eq 0) { "the 'ID' field could not be traced to a resource type" }
                if (!$Worksheet) { 'its worksheet name was not found' }
            ) -join '; '

            [PSCustomObject]@{
                Folder      = $File.Directory.Name
                Module      = $File.BaseName
                Worksheet   = $Worksheet
                ReadTypes   = @($VariableTypes.Values | ForEach-Object { $_ } | Sort-Object -Unique)
                DetailTypes = @($DetailTypes)
                Filters     = $Filters
                Problem     = $Problem
            }
        }
}
