# Checks (and with -Install, installs) the Windows game prerequisites listed in game-prereqs.json.
#   .\Check-GamePrereqs.ps1                       every Windows prerequisite
#   .\Check-GamePrereqs.ps1 -Game arma2oa         only what that game needs
#   .\Check-GamePrereqs.ps1 -Json                 machine-readable result (for the panel)
#   .\Check-GamePrereqs.ps1 -Install -StageDir C:\GSE\prereq   install missing ones from staged installers (sha256 is verified)
#   Missing installers are downloaded from the manifest's https url and checked against its pinned sha256.
# Exit code: 0 all required present, 2 something required is missing, 1 manifest error.
param(
    [string]$Manifest = (Join-Path $PSScriptRoot 'game-prereqs.json'),
    [string]$Game = '',
    [switch]$Json,
    [switch]$Install,
    [string]$StageDir = (Join-Path $PSScriptRoot 'prereq')
)
$ErrorActionPreference = 'Stop'
try { $data = Get-Content -Raw -Path $Manifest | ConvertFrom-Json } catch { Write-Error "Cannot read $Manifest : $_"; exit 1 }

$osInfo = Get-CimInstance Win32_OperatingSystem
$osName = $osInfo.Caption; $osVersion = $osInfo.Version
$tested = @($data.tested_on.windows | Where-Object { $_.version -ne 'unrecorded' -and $osVersion -like ($_.version + '*') }).Count -gt 0

function Test-Applies($p) {
    if ($p.os -ne 'windows') { return $false }
    if (-not $Game) { return $true }
    if ($p.applies_to.all) { return $true }
    return @($p.applies_to.games) -contains $Game
}

function Test-One($p) {
    $c = $p.check
    switch ($c.type) {
        'registry' {
            foreach ($path in $c.paths) {
                $v = (Get-ItemProperty -Path $path -Name $c.value -ErrorAction SilentlyContinue).($c.value)
                if ($v -eq $c.equals) { return @('ok', '') }
            }
            return @('missing', 'not installed (registry value not found)')
        }
        'files' {
            $gone = @($c.files | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_) } | Where-Object { -not (Test-Path $_) })
            if ($gone.Count -eq 0) { return @('ok', '') }
            return @('missing', 'missing: ' + ($gone -join ', '))
        }
        'manual' { return @('manual', $c.note) }
        default  { return @('unknown', "unsupported check type '$($c.type)'") }
    }
}

function Get-Rows {
    foreach ($p in $data.prereqs) {
        if (-not (Test-Applies $p)) { continue }
        $r = Test-One $p
        [pscustomobject]@{ id = $p.id; description = $p.description; required = [bool]$p.required; status = $r[0]; detail = $r[1] }
    }
}

$rows = @(Get-Rows)
if ($Install) {
    foreach ($p in ($data.prereqs | Where-Object { Test-Applies $_ })) {
        if ((Test-One $p)[0] -ne 'missing') { continue }
        $i = $p.install
        if ($i.method -ne 'stage_and_run') { continue }
        $file = Join-Path $StageDir $i.file
        if (-not (Test-Path $file) -and $i.url) {
            # Not staged by hand: download it, but only over https and only against a pinned sha256.
            if ($i.url -notmatch '^https://[A-Za-z0-9._~:/%+-]+$' -or -not $i.sha256) { Write-Warning "$($p.id): the download needs an https url and a pinned sha256 in the manifest"; continue }
            New-Item -ItemType Directory -Force -Path $StageDir | Out-Null
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            try { (New-Object Net.WebClient).DownloadFile($i.url, $file) } catch { Write-Warning "$($p.id): could not download $($i.url): $_"; continue }
        }
        if (-not (Test-Path $file)) { Write-Warning "$($p.id): installer $file is not staged (get it from $($i.source_page))"; continue }
        if ($i.sha256) {
            $h = (Get-FileHash -Algorithm SHA256 -Path $file).Hash.ToLower()
            if ($h -ne $i.sha256.ToLower()) { Write-Warning "$($p.id): sha256 of $file does not match the manifest, not installing"; Remove-Item $file -Force -ErrorAction SilentlyContinue; continue }
        }
        if ($i.then_run) {
            $tmp = Join-Path $env:TEMP ('gse-prereq-' + $p.id)
            New-Item -ItemType Directory -Force -Path $tmp | Out-Null
            Start-Process -FilePath $file -ArgumentList ($i.extract_args -replace '<tempdir>', $tmp) -Wait
            $cmd = $i.then_run -split ' ', 2
            Start-Process -FilePath (Join-Path $tmp $cmd[0]) -ArgumentList $cmd[1] -Wait
        } else {
            Start-Process -FilePath $file -ArgumentList $i.silent_args -Wait
        }
    }
    $rows = @(Get-Rows)
}

$missing = @($rows | Where-Object { $_.required -and $_.status -eq 'missing' }).Count
if ($Json) {
    [pscustomobject]@{ os = [pscustomobject]@{ name = $osName; version = $osVersion; tested = $tested }; game = $Game; missing_required = $missing; results = $rows } | ConvertTo-Json -Depth 5
} else {
    if ($tested) { "Host: $osName ($osVersion) - an OS version these prerequisites were tested on" } else { "Host: $osName ($osVersion) - NOT a tested OS version: verify the games below really start" }
    foreach ($r in $rows) { '{0,-9} {1,-26} {2}' -f $r.status.ToUpper(), $r.id, $(if ($r.detail) { "$($r.description) -- $($r.detail)" } else { $r.description }) }
    if ($missing) { "`n$missing required prerequisite(s) missing." } else { "`nAll required prerequisites present." }
}
if ($missing) { exit 2 } else { exit 0 }
