<#
.SYNOPSIS
    Reports the course folders on the download server to the course policy web app.

.DESCRIPTION
    Lists the top-level folders under -Path and posts their names to the web
    app's inventory endpoint. The web app shows the folders its manifest lacks
    so the operator can decide whether each is distributed or blocked.

    Sends folder names only. Changes nothing on disk.

    Meant to be scheduled on the download server. It needs no other file from
    this repo: give it -Path, -Url and -TokenFile. On a machine with the
    sig-facility config, the values default to courseSyncSource,
    coursePolicyUrl (with /policy replaced by /inventory) and
    coursePolicyTokenFile.

.EXAMPLE
    .\report-course-inventory.ps1 -Path D:\gspro-prefetcher\sgt `
        -Url https://app.swedenindoorgolf.se/gspro-courses/api/v1/inventory `
        -TokenFile C:\SimGolf\course-policy-token.txt

.NOTES
    Exit codes: 0 reported, 1 failed. Written for Windows PowerShell 5.1.
#>
[CmdletBinding()]
param(
    [string]$Path,
    [string]$Url,
    [string]$TokenFile,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

function Write-Info([string]$Message, [string]$Color = 'Gray') {
    if (-not $Quiet) { Write-Host $Message -ForegroundColor $Color }
}
function Stop-Report([string]$Message) {
    Write-Host "Inventory report failed: $Message" -ForegroundColor Red
    exit 1
}

# Fall back to the sig-facility config when it is available.
$configFile = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'lib\Config.ps1'
if ((-not $Path -or -not $Url -or -not $TokenFile) -and (Test-Path -LiteralPath $configFile)) {
    . $configFile
    $cfg = Get-SimGolfConfig -WarningAction SilentlyContinue
    if (-not $Path -and $cfg.courseSyncSource) { $Path = [string]$cfg.courseSyncSource }
    if (-not $TokenFile -and $cfg.coursePolicyTokenFile) { $TokenFile = [string]$cfg.coursePolicyTokenFile }
    if (-not $Url) {
        if ($cfg.courseInventoryUrl) { $Url = [string]$cfg.courseInventoryUrl }
        elseif ($cfg.coursePolicyUrl) { $Url = ([string]$cfg.coursePolicyUrl) -replace '/policy/?$', '/inventory' }
    }
}
if (-not $TokenFile) { $TokenFile = 'C:\SimGolf\course-policy-token.txt' }
if (-not $Path) { Stop-Report 'No -Path given.' }
if (-not $Url) { Stop-Report 'No -Url given.' }

if (-not (Test-Path -LiteralPath $Path -PathType Container)) { Stop-Report "Cannot reach $Path" }
if (-not (Test-Path -LiteralPath $TokenFile)) { Stop-Report "Token file not found: $TokenFile" }
$token = (Get-Content -LiteralPath $TokenFile -Raw).Trim()
if (-not $token) { Stop-Report "Token file is empty: $TokenFile" }

$folders = @(Get-ChildItem -LiteralPath $Path -Directory | ForEach-Object { $_.Name })
# An empty list is more likely a missing disk than an empty server.
if ($folders.Count -eq 0) { Stop-Report "$Path has no folders; not reporting an empty list." }

$body = @{ reporter = $env:COMPUTERNAME; folders = $folders } | ConvertTo-Json -Depth 3 -Compress
$bytes = [System.Text.Encoding]::UTF8.GetBytes($body)

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
try {
    $response = Invoke-WebRequest -Uri $Url -Method Post -Body $bytes -ContentType 'application/json; charset=utf-8' `
        -Headers @{ Authorization = "Bearer $token" } -UseBasicParsing -TimeoutSec 60
} catch {
    Stop-Report $_.Exception.Message
}
if ($response.StatusCode -ne 200) { Stop-Report "The server answered $($response.StatusCode)." }

try { $result = $response.Content | ConvertFrom-Json } catch { $result = $null }
if ($result) {
    Write-Info ("Reported {0} folders from {1}: {2} not in the manifest, {3} of them undecided." -f `
            $result.received, $Path, $result.offManifest, $result.undecided) 'Cyan'
} else {
    Write-Info "Reported $($folders.Count) folders from $Path." 'Cyan'
}
exit 0
