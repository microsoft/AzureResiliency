<#
.SYNOPSIS
    Moves Azure Backup data for selected VMs (containers) from one Recovery Services vault
    to a vault in another region.

.DESCRIPTION
    Provide the inputs; the script does the rest:
      1. Validates both vaults (must be in different regions).
      2. Resolves the VM / container names you pass to backup containers in the source vault.
      3. Calls Prepare on the source vault and validates the result for every container.
      4. Calls Trigger on the target vault to start the move.
      5. Shows the move job(s); with -WaitForCompletion it monitors them until they finish.

    The mobility token returned by Prepare stays in memory only - it is never printed or logged.
    Prepare/Trigger are never retried automatically. If a step fails, share the log file with Microsoft support.

.PARAMETER SourceVaultId
    Full ARM ID of the source Recovery Services vault (move FROM).

.PARAMETER TargetVaultId
    Full ARM ID of the target Recovery Services vault (move TO). Must be in a different region.

.PARAMETER ContainerName
    One or more VM names (as shown under the vault's Backup items) or full container ARM IDs.

.PARAMETER BackupManagementType
    Container type. Default: AzureIaasVM.

.PARAMETER WaitForCompletion
    Monitor the move job(s) until they finish (up to -MaxWaitMinutes).

.PARAMETER MaxWaitMinutes
    Max minutes to wait for each long-running step. Default: 120.

.PARAMETER Force
    Skip the confirmation prompt before starting the move.

.PARAMETER LogPath
    Log file path. Default: AzBackupMove-<timestamp>.log in the current folder.

.EXAMPLE
    .\Start-AzBackupCrossRegionMove.ps1 `
        -SourceVaultId "/subscriptions/<sub>/resourceGroups/rg-eus/providers/Microsoft.RecoveryServices/vaults/vault-eus" `
        -TargetVaultId "/subscriptions/<sub>/resourceGroups/rg-wus/providers/Microsoft.RecoveryServices/vaults/vault-wus" `
        -ContainerName "vm01","vm02" -WaitForCompletion

.NOTES
    Requires the Az.Accounts module (Install-Module Az.Accounts -Scope CurrentUser) and
    Backup Contributor (or higher) on both vaults. Works in Windows PowerShell 5.1 and PowerShell 7+.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]   $SourceVaultId,
    [Parameter(Mandatory)] [string]   $TargetVaultId,
    [Parameter(Mandatory)] [string[]] $ContainerName,
    [string] $BackupManagementType = 'AzureIaasVM',
    [switch] $WaitForCompletion,
    [ValidateRange(5, 1440)] [int] $MaxWaitMinutes = 120,
    [switch] $Force,
    [string] $LogPath = (Join-Path (Get-Location) ("AzBackupMove-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date)))
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$VaultApi    = '2023-04-01'
$BackupApi   = '2023-04-01'
$MobilityApi = '2023-07-01-preview'

#region helpers
function Write-Log {
    param([string] $Message, [ValidateSet('Info', 'Ok', 'Warn', 'Error', 'Step')] [string] $Level = 'Info')
    Add-Content -Path $LogPath -Value ("[{0:yyyy-MM-dd HH:mm:ss} UTC] [{1}] {2}" -f (Get-Date).ToUniversalTime(), $Level, $Message)
    $color  = @{ Step = 'Cyan'; Ok = 'Green'; Warn = 'Yellow'; Error = 'Red'; Info = 'Gray' }[$Level]
    $prefix = @{ Step = "`n=== "; Ok = '  [OK]   '; Warn = '  [WARN] '; Error = '  [ERR]  '; Info = '  ' }[$Level]
    Write-Host "$prefix$Message" -ForegroundColor $color
}

function Get-Header {
    param($Response, [string] $Name)
    $v = $null
    if ($Response.Headers -and $Response.Headers.TryGetValues($Name, [ref] $v)) { return @($v)[0] }
}

function Get-ErrText {
    param([string] $Content)
    try {
        $e = $Content | ConvertFrom-Json
        if ($e.PSObject.Properties['error']) { $e = $e.error }
        "$($e.code): $($e.message)"
    } catch { '' }
}

function Invoke-ArmGet {
    # Read-only GET; retries throttling/transient errors up to 3 times.
    param([string] $Path, [string] $Uri)
    for ($i = 1; $i -le 3; $i++) {
        $r = if ($Uri) { Invoke-AzRestMethod -Method GET -Uri $Uri } else { Invoke-AzRestMethod -Method GET -Path $Path }
        if ($r.StatusCode -lt 400) { return ($r.Content | ConvertFrom-Json) }
        if (($r.StatusCode -in 429, 500, 502, 503, 504) -and $i -lt 3) {
            $wait = Get-Header $r 'Retry-After'
            Start-Sleep -Seconds $(if ($wait -as [int]) { [int] $wait } else { 10 * $i })
            continue
        }
        throw "GET failed (HTTP $($r.StatusCode)) $(Get-ErrText $r.Content)"
    }
}

function Get-ArmList {
    param([string] $Path)
    $out = @(); $page = Invoke-ArmGet -Path $Path
    while ($true) {
        if ($page.PSObject.Properties['value']) { $out += @($page.value) }
        if (-not ($page.PSObject.Properties['nextLink'] -and $page.nextLink)) { break }
        $page = Invoke-ArmGet -Uri $page.nextLink
    }
    , $out
}

function Wait-Async {
    param([string] $Url, [string] $Name)
    $deadline = (Get-Date).AddMinutes($MaxWaitMinutes)
    while ((Get-Date) -lt $deadline) {
        $b = Invoke-ArmGet -Uri $Url
        $s = if ($b.PSObject.Properties['status']) { "$($b.status)" } else { 'Unknown' }
        Write-Host ("  {0}: {1} ({2:HH:mm:ss} UTC)" -f $Name, $s, (Get-Date).ToUniversalTime())
        if ($s -eq 'Succeeded') { return }
        if ($s -in 'Failed', 'Canceled', 'Cancelled') {
            $err = if ($b.PSObject.Properties['error']) { "$($b.error.code): $($b.error.message)" } else { '' }
            throw "$Name $s. $err"
        }
        Start-Sleep -Seconds 30
    }
    throw "$Name still running after $MaxWaitMinutes min. Do NOT re-run; check later or contact support with the log."
}

function Get-Key { param([string] $Id) $Id.TrimEnd('/').ToLowerInvariant() }
#endregion

$token = $null
try {
    Write-Host "Azure Backup - cross-region move   (log: $LogPath)" -ForegroundColor Cyan

    # ---- 1. Sign in and validate vaults ----
    Write-Log 'Step 1/5  Checking vaults' 'Step'
    Import-Module Az.Accounts -ErrorAction Stop | Out-Null
    $sub = ($SourceVaultId -split '/')[2]
    if (-not (Get-AzContext)) { Connect-AzAccount | Out-Null }
    Set-AzContext -Subscription $sub -WarningAction SilentlyContinue | Out-Null
    Write-Log "Signed in as $((Get-AzContext).Account.Id), subscription $sub"

    $src = Invoke-ArmGet -Path "$($SourceVaultId.TrimEnd('/'))?api-version=$VaultApi"
    $tgt = Invoke-ArmGet -Path "$($TargetVaultId.TrimEnd('/'))?api-version=$VaultApi"
    if ((Get-Key $src.id) -eq (Get-Key $tgt.id)) { throw 'Source and target vault are the same.' }
    if ($src.location -eq $tgt.location) { throw "Both vaults are in '$($src.location)'. The target vault must be in a different region." }
    Write-Log "Source: $($src.name) [$($src.location)]" 'Ok'
    Write-Log "Target: $($tgt.name) [$($tgt.location)]" 'Ok'

    # ---- 2. Resolve containers ----
    Write-Log 'Step 2/5  Finding backup containers' 'Step'
    $f = [uri]::EscapeDataString("backupManagementType eq '$BackupManagementType'")
    $all = Get-ArmList -Path "$($src.id)/backupProtectionContainers?api-version=$BackupApi&`$filter=$f"
    $containers = foreach ($n in $ContainerName) {
        $m = @($all | Where-Object {
            (Get-Key $_.id) -eq (Get-Key $n) -or $_.name -ieq $n -or "$($_.properties.friendlyName)" -ieq $n })
        if ($m.Count -eq 0) { throw "No $BackupManagementType container named '$n' in vault '$($src.name)'." }
        if ($m.Count -gt 1) { throw "'$n' matches $($m.Count) containers; pass the full container ID instead:`n  $(($m.id) -join "`n  ")" }
        Write-Log "$n -> $($m[0].id)" 'Ok'
        $m[0]
    }
    $containerIds = @($containers | ForEach-Object { $_.id } | Sort-Object -Unique)

    if (-not $Force) {
        Write-Host "`n  Move $($containerIds.Count) container(s) from '$($src.name)' ($($src.location)) to '$($tgt.name)' ($($tgt.location))." -ForegroundColor Yellow
        if ((Read-Host '  Continue? [Y/N]') -notmatch '^(y|yes)$') { Write-Log 'Cancelled by user. Nothing was changed.' 'Warn'; return }
    }

    # ---- 3. Prepare (source vault) ----
    Write-Log 'Step 3/5  Prepare on source vault' 'Step'
    $requestId = [guid]::NewGuid().ToString()
    Write-Log "Mobility request ID: $requestId"
    $body = @{
        mobilityRequestId  = $requestId
        targetResourceId   = $tgt.id
        targetRegion       = $tgt.location
        dataMobilityLevel  = 'Container'
        sourceContainerIds = $containerIds
    } | ConvertTo-Json -Depth 5
    $r = Invoke-AzRestMethod -Method POST -Payload $body -Path "$($src.id)/backupstorageconfig/vaultstorageconfig/prepareDataMobility?api-version=$MobilityApi"
    Write-Log "Prepare HTTP $($r.StatusCode), x-ms-request-id $(Get-Header $r 'x-ms-request-id')"
    if ($r.StatusCode -ge 400) { throw "Prepare rejected. $(Get-ErrText $r.Content)" }
    $async = Get-Header $r 'Azure-AsyncOperation'
    if (-not $async) { throw "Prepare returned HTTP $($r.StatusCode) with no status URL. Do NOT re-run; contact support with the log." }
    Wait-Async -Url $async -Name 'Prepare'

    $resultsUrl = Get-Header $r 'Location'
    if (-not $resultsUrl) { $resultsUrl = $async -replace '/operationStatus/', '/operationResults/' }
    $res = Invoke-ArmGet -Uri $resultsUrl
    $token = if ($res.PSObject.Properties['dataMobilityToken']) { [string] $res.dataMobilityToken } else { $null }

    # Every requested container must be Success in both containerValidationResult and containerPrepareResult.
    $want = @{}; $containerIds | ForEach-Object { $want[(Get-Key $_)] = $true }
    $failed = @()

    $valMap = @{}
    if ($res.PSObject.Properties['containerValidationResult'] -and $res.containerValidationResult) {
        foreach ($prop in $res.containerValidationResult.PSObject.Properties) { $valMap[(Get-Key $prop.Name)] = "$($prop.Value.code)" }
    }
    $prepList = if ($res.PSObject.Properties['containerPrepareResult']) { @($res.containerPrepareResult) } else { @() }
    $prepSeen = @{}
    foreach ($p in $prepList) {
        $k = Get-Key "$($p.containerUri)"
        $name = ($k -split ';')[-1]
        $prepSeen[$k] = $true
        if (-not $want.ContainsKey($k)) { Write-Log "$name was not requested but Prepare included it." 'Warn' }
        if ($p.PSObject.Properties['isAddedDueToDependency'] -and $p.isAddedDueToDependency) {
            Write-Log "$name was added as a dependency and would also be moved." 'Warn'
        }
        $code = "$($p.validationResult.code)"
        if ($code -ne 'Success') {
            $msg = if ($p.validationResult.PSObject.Properties['message']) { $p.validationResult.message } else { '' }
            $failed += "$name : $code $msg"
        }
    }
    foreach ($k in $want.Keys) {
        $name = ($k -split ';')[-1]
        if (-not $prepSeen.ContainsKey($k)) { $failed += "$name : missing from Prepare result" }
        elseif (-not $valMap.ContainsKey($k)) { $failed += "$name : missing from validation result" }
        elseif ($valMap[$k] -ne 'Success') { $failed += "$name : validation $($valMap[$k])" }
        else { Write-Log "$name : validation Success" 'Ok' }
    }
    if ($failed) { $failed | ForEach-Object { Write-Log $_ 'Error' }; throw 'Validation failed. Nothing was moved.' }
    if (-not $token) { throw 'Prepare succeeded but returned no token. Do NOT re-run; contact support with the log.' }

    $extra = @($prepSeen.Keys | Where-Object { -not $want.ContainsKey($_) })
    if ($extra -and -not $Force) {
        if ((Read-Host "  Prepare added $($extra.Count) extra container(s) (see above). Move them too? [Y/N]") -notmatch '^(y|yes)$') {
            $token = $null; Write-Log 'Cancelled by user before Trigger. Nothing was moved.' 'Warn'; return
        }
    }

    # ---- 4. Trigger (target vault) ----
    Write-Log 'Step 4/5  Trigger on target vault' 'Step'
    $since = (Get-Date).ToUniversalTime().AddMinutes(-5)
    $tbody = @{ sourceResourceId = $src.id; sourceRegion = $src.location; dataMobilityToken = $token } | ConvertTo-Json
    $t = Invoke-AzRestMethod -Method POST -Payload $tbody -Path "$($tgt.id)/backupstorageconfig/vaultstorageconfig/triggerDataMobility?api-version=$MobilityApi"
    $token = $null; $tbody = $null
    Write-Log "Trigger HTTP $($t.StatusCode), x-ms-request-id $(Get-Header $t 'x-ms-request-id')"
    if ($t.StatusCode -ge 400) { throw "Trigger rejected. $(Get-ErrText $t.Content) Do NOT re-run; contact support with the log." }
    $tasync = Get-Header $t 'Azure-AsyncOperation'
    if ($tasync) { Wait-Async -Url $tasync -Name 'Trigger' }
    Write-Log 'Move started (accepted). This does not mean it has finished.' 'Ok'

    # ---- 5. Move job(s) ----
    Write-Log 'Step 5/5  Move job(s) on target vault' 'Step'
    $names = @($containers | ForEach-Object { "$($_.properties.friendlyName)".ToLowerInvariant() })
    $jobs = @(); $findUntil = (Get-Date).AddMinutes(15)
    while (-not $jobs -and (Get-Date) -lt $findUntil) {
        $jf = "startTime eq '{0}' and endTime eq '{1}'" -f $since.ToString('yyyy-MM-dd hh:mm:ss tt', [cultureinfo]::InvariantCulture), (Get-Date).ToUniversalTime().AddHours(1).ToString('yyyy-MM-dd hh:mm:ss tt', [cultureinfo]::InvariantCulture)
        $allJobs = Get-ArmList -Path "$($tgt.id)/backupJobs?api-version=$BackupApi&`$filter=$([uri]::EscapeDataString($jf))"
        $jobs = @($allJobs | Where-Object {
            "$($_.properties.operation)" -match 'Move' -and
            $_.properties.PSObject.Properties['startTime'] -and $_.properties.startTime -and
            ([datetime] $_.properties.startTime).ToUniversalTime() -ge $since -and
            $names -contains "$($_.properties.entityFriendlyName)".ToLowerInvariant() })
        if (-not $jobs) { Write-Host '  Waiting for the move job to appear...'; Start-Sleep -Seconds 60 }
    }
    if (-not $jobs) { Write-Log "Job not visible yet. Check '$($tgt.name)' > Backup jobs in the portal." 'Warn'; return }
    $jobs | ForEach-Object { Write-Log "$($_.properties.entityFriendlyName): job $($_.name) - $($_.properties.status)" 'Ok' }

    if (-not $WaitForCompletion) { Write-Host "`n  Track progress in the portal: '$($tgt.name)' > Backup jobs." -ForegroundColor Cyan; return }

    $pending = @($jobs | ForEach-Object { $_.id }); $until = (Get-Date).AddMinutes($MaxWaitMinutes); $failed = 0
    while ($pending -and (Get-Date) -lt $until) {
        Start-Sleep -Seconds 60
        foreach ($id in @($pending)) {
            $j = Invoke-ArmGet -Path "$($id)?api-version=$BackupApi"
            $s = "$($j.properties.status)"
            Write-Host ("  {0}: {1} ({2:HH:mm:ss} UTC)" -f $j.properties.entityFriendlyName, $s, (Get-Date).ToUniversalTime())
            if ($s -notin 'InProgress', 'Cancelling') {
                $pending = @($pending | Where-Object { $_ -ne $id })
                $level = switch ($s) { 'Completed' { 'Ok' } 'CompletedWithWarnings' { 'Warn' } default { 'Error' } }
                Write-Log "$($j.properties.entityFriendlyName): $s (job $($j.name))" $level
                if ($level -eq 'Error') { $failed++ }
                if ($level -ne 'Ok' -and $j.properties.PSObject.Properties['errorDetails'] -and $j.properties.errorDetails) {
                    $j.properties.errorDetails | ForEach-Object { Write-Log "  $($_.errorCode): $($_.errorString)" $level }
                }
            }
        }
    }
    if ($pending) { Write-Log "Stopped watching after $MaxWaitMinutes min; the move continues in the background." 'Warn' }
    if ($failed) { throw "$failed move job(s) did not complete. See errors above; do NOT re-run, contact support with the log." }
}
catch {
    Write-Log $_.Exception.Message 'Error'
    Write-Host "  Log: $LogPath" -ForegroundColor Yellow
    exit 1
}
finally { $token = $null; $res = $null }
Write-Host "`nDone. Log: $LogPath" -ForegroundColor Cyan
