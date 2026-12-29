$ErrorActionPreference = 'Stop'
$tree = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot 'live-test.ps1'), [ref]$null, [ref]$null)
foreach ($name in 'Add-Binding', 'Remove-Binding', 'Remove-OtherBindings') {
    $definition = $tree.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
    }, $true)
    if ($null -eq $definition) { throw "Missing $name" }
    . ([scriptblock]::Create($definition.Extent.Text))
}

$propertyName = 'effect'
$modeProperty = 'modes'
$defaultMode = 'default'
$apoClsid = 'MuteGuard'
$installDirectory = Join-Path ([IO.Path]::GetTempPath()) "MuteGuard-follow-tests-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $installDirectory | Out-Null
$script:audioRefreshes = 0
$endpoints = @{}
$registry = @{}

function Set-AudioRefreshPending { $script:audioRefreshes++ }
function Open-Endpoint([string]$guid) { return $endpoints[$guid] }
function Read-Effect([string]$guid, [bool]$writable) { return $registry[$guid] }

function New-TestEndpoint([string]$guid, [hashtable]$values) {
    $endpoints[$guid] = [pscustomobject]@{} | Add-Member -PassThru ScriptMethod GetValue { return 1 }
    $registry[$guid] = [pscustomobject]@{ Values = $values }
    $registry[$guid] | Add-Member ScriptMethod GetValue {
        param($name)
        $value = $this.Values[$name]
        if ($value -is [array]) { return ,$value }
        return $value
    }
    $registry[$guid] | Add-Member ScriptMethod GetValueKind {
        param($name)
        if ($this.Values[$name] -is [array]) { return 'MultiString' }
        return 'String'
    }
    $registry[$guid] | Add-Member ScriptMethod SetValue { param($name, $value, $kind) $this.Values[$name] = $value }
    $registry[$guid] | Add-Member ScriptMethod DeleteValue { param($name, $unused) $this.Values.Remove($name) }
}

function Assert($condition, [string]$message) {
    if (-not $condition) { throw $message }
}

try {
    New-TestEndpoint 'A' @{ effect = 'vendor'; modes = [string[]]@('vendor-mode') }
    New-TestEndpoint 'B' @{}
    Assert (Add-Binding 'A') 'Could not attach the first microphone.'
    $count = $audioRefreshes
    Assert (Add-Binding 'A') 'Could not retry the existing microphone.'
    Assert ($count -eq $audioRefreshes) 'An unchanged endpoint requested an audio restart.'
    Assert (-not (Add-Binding 'missing')) 'Accepted a missing replacement.'
    Assert ($registry['A'].Values.effect -eq $apoClsid) 'Lost the previous working effect.'
    Assert (Add-Binding 'B') 'Could not attach the replacement.'
    Remove-OtherBindings 'B'
    Assert ($registry['A'].Values.effect -eq 'vendor') 'Original effect was not restored.'
    Assert (($registry['A'].Values.modes -join '') -eq 'vendor-mode') 'Original modes were not restored.'
    Assert ($registry['B'].Values.effect -eq $apoClsid) 'Replacement lost the MuteGuard effect.'

    $registry['B'].Values.effect = 'new-vendor'
    $registry['B'].Values.modes = [string[]]@('new-mode')
    $rejectedAutomaticRepair = $false
    try { [void](Add-Binding 'B') } catch { $rejectedAutomaticRepair = $true }
    Assert $rejectedAutomaticRepair 'An automatic reconnect overwrote external changes.'
    Assert ($registry['B'].Values.effect -eq 'new-vendor') 'An automatic reconnect changed the vendor effect.'
    Assert (Add-Binding 'B' $true) 'Could not restore the effect after an explicit request.'
    Remove-OtherBindings ''
    Assert ($registry['B'].Values.effect -eq 'new-vendor') 'Repair lost the replacement vendor effect.'
    Assert (($registry['B'].Values.modes -join '') -eq 'new-mode') 'Repair lost the replacement processing modes.'

    Assert (Add-Binding 'B') 'Could not attach before replacing only the effect.'
    $registry['B'].Values.effect = 'vendor-with-unchanged-modes'
    Assert (Add-Binding 'B' $true) 'Could not repair with unchanged processing modes.'
    Remove-OtherBindings ''
    Assert (($registry['B'].Values.modes -join '') -eq 'new-mode') 'Repair retained a mode originally added by MuteGuard.'

    Assert (Add-Binding 'B') 'Could not reattach before testing disappearance.'
    $endpoints.Remove('B')
    Remove-OtherBindings ''
    Assert (-not (Test-Path -LiteralPath (Join-Path $installDirectory 'endpoint-B.json'))) 'Disappeared endpoint left stale state.'
    'Microphone follow checks passed.'
} finally {
    Get-ChildItem -LiteralPath $installDirectory -File | Remove-Item
    Remove-Item -LiteralPath $installDirectory
}
