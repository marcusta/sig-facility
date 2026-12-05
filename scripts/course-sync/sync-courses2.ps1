<#
.SYNOPSIS
    Syncs GSPro courses to this bay, driven by the course policy web app.

.DESCRIPTION
    The policy (GET <coursePolicyUrl>, bearer token) lists the course folders
    tagged "skip". The rule is:

      * a folder in "skip" is removed from this bay if present, never downloaded
      * a folder in "download" is copied from the download server
      * any other folder is left alone: not copied, not removed

    "download" is every course in the manifest that is not skip, plus the
    folders outside the manifest that the operator chose to distribute. Each run
    also reports the download server's folder list to the web app, which is how
    folders outside the manifest get classified there.

    The script fails closed: if the policy cannot be fetched, is not valid, or
    the download server is unreachable, it exits before touching the disk.

    Config keys (config/shared.json, overridable per bay in config/bays.json):
      courseSyncSource          share with one folder per course
      courseSyncDestination     local GSPro courses folder
      courseSyncStagingPath     local staging folder (same drive as destination)
      coursePolicyUrl           policy endpoint
      coursePolicyTokenFile     file holding the bearer token
                                (default C:\SimGolf\course-policy-token.txt)
      courseSyncMaxDelete       largest number of folders one run may remove
                                without -AllowMassDelete (default 50)
      courseSyncMinFreeGB       space kept free on the courses drive (default 5)

    Skip folders are removed before anything is copied. Courses are then copied
    one at a time, favorites first, then other wanted courses, then undecided
    ones. A course that does not fit is left out, and once a wanted course is
    left out no undecided course is copied.

.PARAMETER DryRun
    Show what would be removed and copied. Changes nothing on disk.

.PARAMETER AllowMassDelete
    Permit a run to remove more than courseSyncMaxDelete folders. Needed for the
    first sync of a bay; run with -DryRun first.

.PARAMETER NoDelete
    Copy only. Skip folders are left in place.

.PARAMETER PolicyFile
    Read the policy from a local JSON file instead of the web app (testing).

.PARAMETER NoReport
    Do not report the download server's folder list to the web app.

.PARAMETER Source
.PARAMETER Destination
.PARAMETER Staging
.PARAMETER PolicyUrl
.PARAMETER TokenFile
.PARAMETER MaxDelete
.PARAMETER MinFreeGB
    Override the corresponding config value (testing).

.NOTES
    Exit codes: 0 ok, 1 aborted before any change, 2 finished with errors or
    with courses left out for lack of space.
    Written for Windows PowerShell 5.1.
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$AllowMassDelete,
    [switch]$NoDelete,
    [switch]$NoReport,
    [string]$PolicyFile,
    [string]$Source,
    [string]$Destination,
    [string]$Staging,
    [string]$PolicyUrl,
    [string]$TokenFile,
    [int]$MaxDelete = -1,
    [double]$MinFreeGB = -1
)

$ErrorActionPreference = 'Stop'

# --- Configuration ---
$scriptRoot = $PSScriptRoot
$repoRoot = Split-Path (Split-Path $scriptRoot -Parent) -Parent
. "$repoRoot\lib\Config.ps1"
$config = Get-SimGolfConfig

function Get-Setting([string]$Override, [string]$Name, [string]$Default) {
    if ($Override) { return $Override }
    if ($config.$Name) { return [string]$config.$Name }
    return $Default
}

$remote    = Get-Setting $Source      'courseSyncSource'      '\\SIGBAY1\sig\gspro-prefetcher\sgt'
$local     = Get-Setting $Destination 'courseSyncDestination' 'C:\Courses'
$staging   = Get-Setting $Staging     'courseSyncStagingPath' 'C:\course_staging'
$policyUrl = Get-Setting $PolicyUrl   'coursePolicyUrl'       ''
$tokenFile = Get-Setting $TokenFile   'coursePolicyTokenFile' 'C:\SimGolf\course-policy-token.txt'
# PowerShell variable names are case-insensitive: keep these distinct from the parameters.
$deleteLimit = 50
if ($null -ne $config.courseSyncMaxDelete) { $deleteLimit = [int]$config.courseSyncMaxDelete }
if ($MaxDelete -ge 0) { $deleteLimit = $MaxDelete }
$keepFreeGB = 5.0
if ($null -ne $config.courseSyncMinFreeGB) { $keepFreeGB = [double]$config.courseSyncMinFreeGB }
if ($MinFreeGB -ge 0) { $keepFreeGB = $MinFreeGB }

$remote  = $remote.TrimEnd('\')
$local   = $local.TrimEnd('\')
$staging = $staging.TrimEnd('\')

# --- Logging ---
$logFile = $null
if ($config.logPath -and (Test-Path $config.logPath)) {
    $logFile = Join-Path $config.logPath ("course-sync-{0}.log" -f (Get-Date -Format 'yyyy-MM'))
}
function Write-Log([string]$Message, [string]$Color = 'Gray') {
    Write-Host $Message -ForegroundColor $Color
    if ($logFile) {
        try { Add-Content -Path $logFile -Value ("{0} {1}" -f (Get-Date -Format 's'), $Message) -Encoding UTF8 } catch { }
    }
}
function Stop-Sync([string]$Message) {
    Write-Log "ABORTED: $Message" 'Red'
    Write-Log 'Nothing was changed on disk.' 'Red'
    exit 1
}

$mode = if ($DryRun) { 'DRY RUN' } else { 'LIVE' }
Write-Log "=== Course sync ($mode) on $($config._hostname), bay $($config._bayId) ===" 'Cyan'
Write-Log "Remote: $remote" 'Cyan'
Write-Log "Local:  $local" 'Cyan'

$timer = [System.Diagnostics.Stopwatch]::StartNew()

# --- 1. Policy ---
function Get-PolicyJson {
    if ($PolicyFile) {
        if (-not (Test-Path -LiteralPath $PolicyFile)) { Stop-Sync "Policy file not found: $PolicyFile" }
        Write-Log "Policy: $PolicyFile" 'Cyan'
        return Get-Content -LiteralPath $PolicyFile -Raw -Encoding UTF8
    }
    if (-not $policyUrl) { Stop-Sync 'coursePolicyUrl is not set in the config.' }
    if (-not (Test-Path -LiteralPath $tokenFile)) { Stop-Sync "Policy token file not found: $tokenFile" }
    $token = (Get-Content -LiteralPath $tokenFile -Raw).Trim()
    if (-not $token) { Stop-Sync "Policy token file is empty: $tokenFile" }

    Write-Log "Policy: $policyUrl" 'Cyan'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    try {
        $response = Invoke-WebRequest -Uri $policyUrl -Headers @{ Authorization = "Bearer $token" } `
            -UseBasicParsing -TimeoutSec 60
    } catch {
        Stop-Sync "Could not fetch the policy: $($_.Exception.Message)"
    }
    if ($response.StatusCode -ne 200) { Stop-Sync "Policy endpoint answered $($response.StatusCode)." }
    return [string]$response.Content
}

function Test-FolderName([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    if ($Name -ne $Name.Trim()) { return $false }
    if ($Name -eq '.' -or $Name -eq '..') { return $false }
    return ($Name.IndexOfAny([char[]]'\/:*?"<>|') -lt 0)
}

$policyJson = Get-PolicyJson
try {
    $policy = $policyJson | ConvertFrom-Json
} catch {
    Stop-Sync "The policy is not valid JSON: $($_.Exception.Message)"
}
if ($null -eq $policy -or $policy -is [array] -or $policy -is [string]) { Stop-Sync 'The policy is not a JSON object.' }
$propNames = @($policy.PSObject.Properties.Name)
foreach ($required in 'generatedAt', 'manifestCount', 'skip', 'wanted', 'protected', 'download') {
    if ($propNames -notcontains $required) { Stop-Sync "The policy lacks the '$required' field." }
}
if ([int]$policy.manifestCount -lt 1) { Stop-Sync 'The policy reports an empty manifest; refusing to act on it.' }

$ignoreCase = [System.StringComparer]::OrdinalIgnoreCase
$skipSet = New-Object 'System.Collections.Generic.HashSet[string]' $ignoreCase
$keepSet = New-Object 'System.Collections.Generic.HashSet[string]' $ignoreCase
foreach ($f in @($policy.wanted) + @($policy.protected)) {
    if ($null -eq $f) { continue }
    if (-not (Test-FolderName ([string]$f))) { Stop-Sync "The policy has an invalid wanted/protected folder name: '$f'" }
    [void]$keepSet.Add([string]$f)
}
$favoriteSet = New-Object 'System.Collections.Generic.HashSet[string]' $ignoreCase
if ($propNames -contains 'courses') {
    foreach ($c in @($policy.courses)) {
        if ($null -ne $c -and $c.status -eq 'favorite' -and $c.courseFolder) { [void]$favoriteSet.Add([string]$c.courseFolder) }
    }
}
foreach ($f in @($policy.skip)) {
    if ($null -eq $f) { continue }
    if (-not (Test-FolderName ([string]$f))) { Stop-Sync "The policy has an invalid skip folder name: '$f'" }
    # Wanted wins over skip. The web app guarantees this; checked again here.
    if ($keepSet.Contains([string]$f)) {
        Write-Log "  Policy lists '$f' as both skip and wanted; keeping it." 'Yellow'
        continue
    }
    [void]$skipSet.Add([string]$f)
}
$downloadSet = New-Object 'System.Collections.Generic.HashSet[string]' $ignoreCase
foreach ($f in @($policy.download)) {
    if ($null -eq $f) { continue }
    if (-not (Test-FolderName ([string]$f))) { Stop-Sync "The policy has an invalid download folder name: '$f'" }
    if ($skipSet.Contains([string]$f)) {
        # Never copy what is about to be removed, never remove what should be copied.
        Write-Log "  Policy lists '$f' as both skip and download; leaving it alone." 'Yellow'
        [void]$skipSet.Remove([string]$f)
        continue
    }
    [void]$downloadSet.Add([string]$f)
}
if ($downloadSet.Count -eq 0) { Stop-Sync 'The policy has an empty download list; refusing to act on it.' }
Write-Log ("Policy generated {0}: {1} to download, {2} skip, {3} courses in manifest" -f `
        $policy.generatedAt, $downloadSet.Count, $skipSet.Count, $policy.manifestCount) 'Cyan'

# --- 2. Preconditions (all checked before anything is changed) ---
if ($local.Length -lt 4) { Stop-Sync "Refusing to use '$local' as the courses folder." }
if (-not (Test-Path -LiteralPath $local -PathType Container)) { Stop-Sync "Local courses folder not found: $local" }
Write-Log 'Connecting to the download server...' 'Cyan'
if (-not (Test-Path -LiteralPath $remote -PathType Container)) { Stop-Sync "Cannot reach $remote" }

$remoteFolders = @(Get-ChildItem -LiteralPath $remote -Directory)
if ($remoteFolders.Count -eq 0) { Stop-Sync "$remote has no course folders." }

$localFolders = @(Get-ChildItem -LiteralPath $local -Directory)
$toRemove = @()
if (-not $NoDelete) {
    $toRemove = @($localFolders | Where-Object { $skipSet.Contains($_.Name) })
}
if ($toRemove.Count -gt $deleteLimit -and -not $AllowMassDelete -and -not $DryRun) {
    Stop-Sync ("The policy would remove {0} course folders, more than the limit of {1}. Check with -DryRun, then rerun with -AllowMassDelete." -f $toRemove.Count, $deleteLimit)
}

$toCopy = @($remoteFolders | Where-Object { $downloadSet.Contains($_.Name) })
$unlisted = @($remoteFolders | Where-Object { -not $downloadSet.Contains($_.Name) -and -not $skipSet.Contains($_.Name) })
Write-Log ("Download server: {0} folders, {1} to keep in sync, {2} skip, {3} not in the policy" -f `
        $remoteFolders.Count, $toCopy.Count, ($remoteFolders.Count - $toCopy.Count - $unlisted.Count), $unlisted.Count) 'Cyan'
if ($unlisted.Count -gt 0) {
    Write-Log ("{0} folder(s) on the download server are not in the manifest and not classified; they are left alone. Decide in the web app, Server folders tab." -f $unlisted.Count) 'Yellow'
    if ($DryRun) {
        foreach ($u in ($unlisted | Select-Object -First 60)) { Write-Log "  Not in policy: $($u.Name)" 'Yellow' }
        if ($unlisted.Count -gt 60) { Write-Log "  ... and $($unlisted.Count - 60) more" 'Yellow' }
    }
}

# Tell the web app which folders the download server holds. Best effort.
if (-not $NoReport -and -not $PolicyFile -and $policyUrl) {
    $inventoryUrl = if ($config.courseInventoryUrl) { [string]$config.courseInventoryUrl } else { $policyUrl -replace '/policy/?$', '/inventory' }
    try {
        & (Join-Path $scriptRoot 'report-course-inventory.ps1') -Path $remote -Url $inventoryUrl -TokenFile $tokenFile
        if ($LASTEXITCODE -ne 0) { Write-Log 'Could not report the folder list to the web app (the sync continues).' 'Yellow' }
    } catch {
        Write-Log "Could not report the folder list to the web app: $($_.Exception.Message)" 'Yellow'
    }
}

$errors = 0

# --- 3. Remove skip folders ---
Write-Log "--- Phase 1: Removing skip courses ---" 'Cyan'
if ($NoDelete) {
    Write-Log 'Skipped (-NoDelete).' 'Yellow'
} elseif ($toRemove.Count -eq 0) {
    Write-Log 'No skip courses on this bay.' 'Green'
} else {
    $removed = 0
    foreach ($dir in $toRemove) {
        # Only direct children of the courses folder are ever removed.
        if ($dir.Parent.FullName.TrimEnd('\') -ne (Get-Item -LiteralPath $local).FullName.TrimEnd('\')) {
            Write-Log "  Not removing $($dir.FullName): outside the courses folder." 'Red'
            $errors++
            continue
        }
        if ($DryRun) {
            Write-Log "  Would remove: $($dir.Name)" 'Yellow'
            continue
        }
        try {
            if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                # A link: remove the link itself, never what it points to.
                [IO.Directory]::Delete($dir.FullName, $false)
            } else {
                Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction Stop
            }
            Write-Log "  Removed: $($dir.Name)" 'Red'
            $removed++
        } catch {
            Write-Log "  FAILED to remove $($dir.Name): $($_.Exception.Message)" 'Red'
            $errors++
        }
    }
    if ($DryRun) {
        Write-Log "Would remove $($toRemove.Count) course folder(s)." 'Yellow'
    } else {
        Write-Log "Removed $removed of $($toRemove.Count) course folder(s)." 'Yellow'
    }
}

# --- 4. Find what differs, per course ---
Write-Log "--- Phase 2: Analyzing differences ---" 'Cyan'
$plans = New-Object System.Collections.Generic.List[PSObject]
$prefixLength = $remote.Length
$index = 0
foreach ($courseDir in $toCopy) {
    $index++
    Write-Progress -Id 1 -Activity 'Analyzing' -Status "$index of $($toCopy.Count): $($courseDir.Name)" `
        -PercentComplete (($index / $toCopy.Count) * 100)
    try {
        $remoteFiles = @(Get-ChildItem -LiteralPath $courseDir.FullName -Recurse -File -ErrorAction Stop)
    } catch {
        Write-Log "  FAILED to read $($courseDir.Name): $($_.Exception.Message)" 'Red'
        $errors++
        continue
    }
    $files = New-Object System.Collections.Generic.List[PSObject]
    $bytes = [long]0
    foreach ($rFile in $remoteFiles) {
        $relative = $rFile.FullName.Substring($prefixLength).TrimStart('\')
        $lPath = Join-Path $local $relative
        $lFile = $null
        if (Test-Path -LiteralPath $lPath -PathType Leaf) { $lFile = Get-Item -LiteralPath $lPath -Force }
        if ($null -eq $lFile -or $lFile.LastWriteTime -lt $rFile.LastWriteTime -or $lFile.Length -ne $rFile.Length) {
            $files.Add([PSCustomObject]@{
                    SourceDir   = $rFile.DirectoryName
                    RelativeDir = $rFile.DirectoryName.Substring($prefixLength).TrimStart('\')
                    Name        = $rFile.Name
                })
            $bytes += $rFile.Length
        }
    }
    if ($files.Count -eq 0) { continue }
    # Favorites first, then the rest of wanted, then undecided courses.
    $priority = 2
    if ($favoriteSet.Contains($courseDir.Name)) { $priority = 0 }
    elseif ($keepSet.Contains($courseDir.Name)) { $priority = 1 }
    $plans.Add([PSCustomObject]@{ Name = $courseDir.Name; Priority = $priority; Files = $files; Bytes = $bytes })
}
Write-Progress -Id 1 -Activity 'Analyzing' -Completed

function Format-Size([long]$Bytes) {
    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    return ('{0:N0} MB' -f ($Bytes / 1MB))
}
function Get-FreeBytes {
    # $null when free space cannot be read (for example a UNC destination).
    try {
        $root = [System.IO.Path]::GetPathRoot((Get-Item -LiteralPath $local).FullName)
        return (New-Object System.IO.DriveInfo $root).AvailableFreeSpace
    } catch { return $null }
}
$priorityLabel = @('favorite', 'wanted', 'undecided')

if ($plans.Count -eq 0) {
    $timer.Stop()
    Write-Log "All courses are already in sync. (Time: $($timer.Elapsed.ToString('mm\:ss')))" 'Green'
    if ($errors -gt 0) { Write-Log "Finished with $errors error(s)." 'Red'; exit 2 }
    exit 0
}

$plans = @($plans | Sort-Object Priority, Name)
$totalBytes = [long]0
foreach ($p in $plans) { $totalBytes += $p.Bytes }
$margin = [long]($keepFreeGB * 1GB)
$free = Get-FreeBytes
Write-Log ("{0} course(s) to copy, {1}. Order: favorites, wanted, undecided." -f $plans.Count, (Format-Size $totalBytes)) 'Yellow'
if ($null -ne $free) {
    Write-Log ("Free on the courses drive: {0}; {1} is kept free." -f (Format-Size $free), (Format-Size $margin)) 'Cyan'
} else {
    Write-Log 'Free space on the courses drive could not be read; copying without a space check.' 'Yellow'
}

# In a dry run nothing has been removed, so add what removal would free.
$budget = $null
if ($null -ne $free) { $budget = $free - $margin }
if ($DryRun -and $null -ne $budget -and $toRemove.Count -gt 0) {
    $freed = [long]0
    foreach ($dir in $toRemove) {
        $sum = (Get-ChildItem -LiteralPath $dir.FullName -Recurse -File -Force -ErrorAction SilentlyContinue |
                Measure-Object -Property Length -Sum).Sum
        if ($sum) { $freed += [long]$sum }
    }
    Write-Log ("Removing the skip courses would free {0}." -f (Format-Size $freed)) 'Cyan'
    $budget += $freed
}

# --- 5. Copy course by course through staging, then move into place ---
if (-not $DryRun) {
    Write-Log "--- Phase 3: Staging and move ---" 'Cyan'
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $staging -Force | Out-Null
}

$copied = 0
$noRoom = New-Object System.Collections.Generic.List[PSObject]
$wantedLeftOut = $false
$courseCount = 0
foreach ($plan in $plans) {
    $courseCount++
    $label = $priorityLabel[$plan.Priority]

    # Space is checked per course. Once a wanted course does not fit, undecided
    # courses are not copied either, so the room stays available for wanted ones.
    if (-not $DryRun) {
        $free = Get-FreeBytes
        if ($null -ne $free) { $budget = $free - $margin }
    }
    $fits = ($null -eq $budget) -or ($plan.Bytes -le $budget)
    if ($fits -and $plan.Priority -eq 2 -and $wantedLeftOut) { $fits = $false }
    if (-not $fits) {
        $noRoom.Add($plan)
        if ($plan.Priority -lt 2) { $wantedLeftOut = $true }
        continue
    }

    if ($DryRun) {
        if ($null -ne $budget) { $budget -= $plan.Bytes }
        $copied++
        if ($copied -le 40) { Write-Log ("  Would copy ({0}): {1}, {2}" -f $label, $plan.Name, (Format-Size $plan.Bytes)) 'Yellow' }
        continue
    }

    Write-Progress -Id 1 -Activity 'Overall sync progress' -Status "Course $courseCount of $($plans.Count): $($plan.Name)" `
        -PercentComplete (($courseCount / $plans.Count) * 100)
    $courseFailed = $false
    foreach ($folder in @($plan.Files | Group-Object SourceDir)) {
        $sourceDir = $folder.Name
        $relative = $folder.Group[0].RelativeDir
        $currentStagingDir = Join-Path $staging $relative
        $currentLocalDir = Join-Path $local $relative
        try {
            if (-not (Test-Path -LiteralPath $currentStagingDir)) { New-Item -ItemType Directory -Path $currentStagingDir -Force | Out-Null }
            if (-not (Test-Path -LiteralPath $currentLocalDir)) { New-Item -ItemType Directory -Path $currentLocalDir -Force | Out-Null }

            # Only the files that differ, so an unchanged file is not copied again.
            $names = @($folder.Group | ForEach-Object { $_.Name })
            robocopy "$sourceDir" "$currentStagingDir" $names /Z /NJH /NJS /NDL /NFL /NC /NS /NP /R:3 /W:5 | Out-Null
            if ($LASTEXITCODE -ge 8) { throw "robocopy failed with exit code $LASTEXITCODE" }

            $stagedFiles = @(Get-ChildItem -LiteralPath $currentStagingDir -File)
            $fileIndex = 0
            foreach ($file in $stagedFiles) {
                $fileIndex++
                Write-Progress -Id 2 -ParentId 1 -Activity 'Swapping files' -Status "Moving: $($file.Name)" `
                    -PercentComplete (($fileIndex / $stagedFiles.Count) * 100)
                Move-Item -LiteralPath $file.FullName -Destination (Join-Path $currentLocalDir $file.Name) -Force
            }
        } catch {
            Write-Log "  FAILED $relative : $($_.Exception.Message)" 'Red'
            $errors++
            $courseFailed = $true
        }
        Remove-Item -LiteralPath $currentStagingDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    # Drop this course's staging tree before the next course is copied.
    $courseStaging = Join-Path $staging $plan.Name
    if (Test-Path -LiteralPath $courseStaging) { Remove-Item -LiteralPath $courseStaging -Recurse -Force -ErrorAction SilentlyContinue }
    if (-not $courseFailed) {
        $copied++
        Write-Log ("  Copied ({0}): {1}, {2}" -f $label, $plan.Name, (Format-Size $plan.Bytes)) 'Green'
    }
}

Write-Progress -Id 2 -Activity 'Swapping files' -Completed
Write-Progress -Id 1 -Activity 'Overall sync progress' -Completed
if (-not $DryRun -and (Test-Path -LiteralPath $staging)) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }

$verb = if ($DryRun) { 'Would copy' } else { 'Copied' }
if ($DryRun -and $copied -gt 40) { Write-Log "  ... and $($copied - 40) more" 'Yellow' }
Write-Log ("{0} {1} of {2} course(s)." -f $verb, $copied, $plans.Count) 'Cyan'

if ($noRoom.Count -gt 0) {
    $noRoomBytes = [long]0
    foreach ($p in $noRoom) { $noRoomBytes += $p.Bytes }
    Write-Log ("NO ROOM for {0} course(s), {1}. Tag more courses skip to free space:" -f $noRoom.Count, (Format-Size $noRoomBytes)) 'Red'
    foreach ($group in ($noRoom | Group-Object Priority | Sort-Object Name)) {
        Write-Log ("  {0}: {1}" -f $priorityLabel[[int]$group.Name], $group.Count) 'Red'
    }
    foreach ($p in ($noRoom | Where-Object { $_.Priority -lt 2 } | Select-Object -First 40)) {
        Write-Log ("  Left out ({0}): {1}, {2}" -f $priorityLabel[$p.Priority], $p.Name, (Format-Size $p.Bytes)) 'Red'
    }
}

$timer.Stop()
if ($DryRun) {
    Write-Log "Dry run finished in $($timer.Elapsed.ToString('mm\:ss')). Nothing was changed." 'Green'
    exit 0
}
if ($errors -gt 0 -or $noRoom.Count -gt 0) {
    Write-Log ("Sync finished incomplete in {0}: {1} error(s), {2} course(s) left out for lack of space." -f `
            $timer.Elapsed.ToString('mm\:ss'), $errors, $noRoom.Count) 'Red'
    exit 2
}
Write-Log "[Success] Sync finished in $($timer.Elapsed.ToString('mm\:ss'))." 'Green'
exit 0
