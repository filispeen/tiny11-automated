<#
.SYNOPSIS
    Downloads Windows 11 UUP files via UUP dump JSON API and builds a bootable ISO headlessly.

.DESCRIPTION
    Queries api.uupdump.net to resolve either a specific UUP UUID or the latest Feature Update
    for a requested Windows 11 version/architecture, downloads only the requested edition and
    language files directly from Microsoft's CDN using aria2c with hash verification, and
    converts them into a clean single-edition ISO via abbodi1406's uup-converter-wimlib.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$WindowsVersion = '26H2',

    [Parameter(Mandatory = $false)]
    [string]$UupUuid = '',

    [Parameter(Mandatory = $false)]
    [ValidateSet('Home', 'Pro', 'Education', 'Pro N')]
    [string]$Edition = 'Pro',

    [Parameter(Mandatory = $false)]
    [string]$Language = 'en-us',

    [Parameter(Mandatory = $false)]
    [ValidateSet('amd64', 'arm64')]
    [string]$Architecture = 'amd64',

    [Parameter(Mandatory = $false)]
    [bool]$IntegrateUpdates = $true,

    [Parameter(Mandatory = $false)]
    [bool]$SkipApps = $false,

    [Parameter(Mandatory = $false)]
    [string]$OutputIsoPath = 'Win11_Source.iso',

    [Parameter(Mandatory = $false)]
    [string]$WorkDir = '',

    [Parameter(Mandatory = $false)]
    [string]$MetadataOutPath = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$UserAgent = 'tiny11-automated/2.0 (+https://github.com/filispeen/tiny11-automated)'
$FallbackConverterUrl = 'https://raw.githubusercontent.com/abbodi1406/WHD/master/scripts/uup-converter-wimlib-130.7z'

function Resolve-UupLanguage {
    param([string]$InputLang)
    $trimmed = $InputLang.Trim()
    if ($trimmed -match '^[a-zA-Z]{2,3}-[a-zA-Z]{2,4}$') {
        return $trimmed.ToLowerInvariant()
    }
    $map = @{
        'english'                   = 'en-us'
        'english (united states)'   = 'en-us'
        'english international'     = 'en-gb'
        'ukrainian'                 = 'uk-ua'
        'german'                    = 'de-de'
        'french'                    = 'fr-fr'
        'french canadian'           = 'fr-ca'
        'spanish'                   = 'es-es'
        'spanish (mexico)'          = 'es-mx'
        'polish'                    = 'pl-pl'
        'italian'                   = 'it-it'
        'portuguese'                = 'pt-pt'
        'brazilian portuguese'      = 'pt-br'
        'dutch'                     = 'nl-nl'
        'japanese'                  = 'ja-jp'
        'korean'                    = 'ko-kr'
        'chinese simplified'        = 'zh-cn'
        'chinese traditional'       = 'zh-tw'
        'turkish'                   = 'tr-tr'
        'czech'                     = 'cs-cz'
        'swedish'                   = 'sv-se'
        'russian'                   = 'ru-ru'
    }
    $key = $trimmed.ToLowerInvariant()
    if ($map.ContainsKey($key)) {
        return $map[$key]
    }
    throw "Unsupported language '$InputLang'. Pass a UUP locale code like 'en-us', 'uk-ua', 'de-de', or 'pl-pl'."
}

function Invoke-UupApi {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Endpoint,
        [Parameter(Mandatory = $false)]
        [hashtable]$Query = @{}
    )

    $pairs = foreach ($k in ($Query.Keys | Sort-Object)) {
        "{0}={1}" -f [uri]::EscapeDataString($k), [uri]::EscapeDataString([string]$Query[$k])
    }
    $qs = $pairs -join '&'
    $uri = if ($qs) { "https://api.uupdump.net/${Endpoint}?$qs" } else { "https://api.uupdump.net/${Endpoint}" }

    $maxAttempts = 6
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        try {
            $resp = Invoke-RestMethod -Uri $uri -Method Get -Headers @{ 'User-Agent' = $UserAgent } -TimeoutSec 60
            if ($resp.PSObject.Properties['error']) {
                throw "UUP API error on ${Endpoint}: $($resp.error)"
            }
            if (-not $resp.PSObject.Properties['response']) {
                throw "Unexpected UUP API response on ${Endpoint}: missing 'response' key."
            }
            return $resp.response
        } catch {
            $msg = $_.Exception.Message
            $statusCode = $null
            if ($_.Exception.PSObject.Properties['Response'] -and $_.Exception.Response) {
                try { $statusCode = [int]$_.Exception.Response.StatusCode } catch {}
            }
            if ($attempt -eq $maxAttempts) {
                throw "UUP API request failed after $maxAttempts attempts ($uri): $msg"
            }
            $delay = [math]::Min(60, [int]([math]::Pow(2, $attempt) * 3))
            Write-Warning "UUP API attempt $attempt/$maxAttempts failed (HTTP $statusCode): $msg. Retrying in ${delay}s..."
            Start-Sleep -Seconds $delay
        }
    }
}

function Select-LatestBuild {
    param(
        [string]$Version,
        [string]$Arch
    )
    Write-Host "Querying UUP dump for latest Windows 11 $Version ($Arch)..."
    $res = Invoke-UupApi -Endpoint 'listid.php' -Query @{
        search     = "Windows 11 $Version $Arch"
        sortByDate = '1'
    }

    $candidates = @()
    foreach ($prop in $res.builds.PSObject.Properties) {
        $b = $prop.Value
        if ($b.arch -ne $Arch) { continue }
        $title = [string]$b.title
        if ($title -notmatch [regex]::Escape($Version)) { continue }
        if ($title -match '(?i)Cumulative Update|Dynamic Update|Server|Insider Preview.*Canary') { continue }
        if ($title -notmatch '(?i)Windows 11') { continue }
        $candidates += $b
    }

    if ($candidates.Count -eq 0) {
        throw "No matching Windows 11 $Version ($Arch) build found on UUP dump."
    }

    $selected = $candidates | Sort-Object -Property created -Descending | Select-Object -First 1
    return $selected
}

function Get-ConverterArchiveUrl {
    try {
        $items = Invoke-RestMethod `
            -Uri 'https://api.github.com/repos/abbodi1406/WHD/contents/scripts' `
            -Headers @{ 'User-Agent' = $UserAgent; 'Accept' = 'application/vnd.github+json' } `
            -TimeoutSec 30
        $best = $items |
            Where-Object { $_.name -match '^uup-converter-wimlib-(\d+)([a-z]?)\.7z$' } |
            Sort-Object {
                if ($_.name -match '^uup-converter-wimlib-(\d+)([a-z]?)\.7z$') {
                    ([int]$Matches[1] * 100) + ([int][char]($Matches[2].PadRight(1, ' ')[0]))
                } else { 0 }
            } -Descending |
            Select-Object -First 1
        if ($best -and $best.download_url) {
            Write-Host "Resolved latest uup-converter-wimlib: $($best.name)"
            return $best.download_url
        }
    } catch {
        Write-Warning "Could not query latest uup-converter-wimlib from GitHub API: $($_.Exception.Message). Using pinned fallback."
    }
    return $FallbackConverterUrl
}

function Set-IniKey {
    param(
        [string]$Content,
        [string]$Key,
        [string]$Value
    )
    $pattern = "(?m)^(\s*$([regex]::Escape($Key))\s*=).*$"
    if ($Content -match $pattern) {
        return [regex]::Replace($Content, $pattern, "`${1}$Value")
    }
    return $Content
}

# ---- 1. Resolve working directory (prefer D: on GitHub runners if spacious) ----
if ([string]::IsNullOrWhiteSpace($WorkDir)) {
    $dDrive = Get-PSDrive -Name D -ErrorAction SilentlyContinue
    if ($dDrive -and ($dDrive.Free / 1GB) -ge 25) {
        $WorkDir = Join-Path 'D:\' ("uup-work-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    } else {
        $WorkDir = Join-Path $PWD ("uup-work-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    }
}
$resolvedOutput = if ([System.IO.Path]::IsPathRooted($OutputIsoPath)) {
    $OutputIsoPath
} else {
    Join-Path $PWD $OutputIsoPath
}
$uupLang = Resolve-UupLanguage -InputLang $Language

# Map edition to UUP edition + virtual edition flags
$isVirtual = $false
$virtualEditionName = ''
switch ($Edition) {
    'Home'      { $uupEdition = 'core' }
    'Pro'       { $uupEdition = 'professional' }
    'Pro N'     { $uupEdition = 'professionaln' }
    'Education' {
        $uupEdition = 'professional'
        $isVirtual = $true
        $virtualEditionName = 'Education'
    }
}

Write-Output "=== UUP Source Build Configuration ==="
Write-Output "Version:           $WindowsVersion"
Write-Output "Edition:           $Edition (UUP: $uupEdition, Virtual: $isVirtual)"
Write-Output "Language:          $Language -> $uupLang"
Write-Output "Architecture:      $Architecture"
Write-Output "Integrate Updates: $IntegrateUpdates"
Write-Output "WorkDir:           $WorkDir"
Write-Output "Output ISO:        $resolvedOutput"

# ---- 2. Resolve build UUID ----
$resolvedTitle = ''
$resolvedBuild = ''
if ([string]::IsNullOrWhiteSpace($UupUuid)) {
    $selected = Select-LatestBuild -Version $WindowsVersion -Arch $Architecture
    $UupUuid = [string]$selected.uuid
    $resolvedTitle = [string]$selected.title
    $resolvedBuild = [string]$selected.build
}
Write-Output "Using UUP UUID: $UupUuid"

# ---- 3. Fetch UUP file list with direct Microsoft CDN download URLs ----
Write-Output "Fetching file download links from UUP dump API..."
$uupSet = Invoke-UupApi -Endpoint 'get.php' -Query @{
    id      = $UupUuid
    lang    = $uupLang
    edition = $uupEdition
}

if ([string]::IsNullOrWhiteSpace($resolvedTitle) -and $uupSet.PSObject.Properties['updateName']) {
    $resolvedTitle = [string]$uupSet.updateName
}
if ([string]::IsNullOrWhiteSpace($resolvedBuild) -and $uupSet.PSObject.Properties['build']) {
    $resolvedBuild = [string]$uupSet.build
}
Write-Output "Resolved UUP Build: $resolvedTitle (Build $resolvedBuild)"

$fileProps = @($uupSet.files.PSObject.Properties)
if ($fileProps.Count -eq 0) {
    throw "UUP API returned zero files for UUID=$UupUuid lang=$uupLang edition=$uupEdition"
}
Write-Output "Total UUP files to download: $($fileProps.Count)"

# ---- 4. Download UUP files with aria2c ----
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
$converterDir = Join-Path $WorkDir 'converter'
$uupsDir = Join-Path $converterDir 'UUPs'
New-Item -ItemType Directory -Path $uupsDir -Force | Out-Null

$ariaListPath = Join-Path $WorkDir 'aria2_script.txt'
$sb = [System.Text.StringBuilder]::new()
foreach ($prop in $fileProps) {
    $name = $prop.Name
    $info = $prop.Value
    if ([string]::IsNullOrWhiteSpace([string]$info.url)) {
        throw "Missing download URL for UUP file '$name'."
    }
    [void]$sb.AppendLine([string]$info.url)
    [void]$sb.AppendLine("  out=$name")
    if (-not [string]::IsNullOrWhiteSpace([string]$info.sha1)) {
        [void]$sb.AppendLine("  checksum=sha-1=$($info.sha1)")
    } elseif (-not [string]::IsNullOrWhiteSpace([string]$info.sha256)) {
        [void]$sb.AppendLine("  checksum=sha-256=$($info.sha256)")
    }
    [void]$sb.AppendLine()
}
[System.IO.File]::WriteAllText($ariaListPath, $sb.ToString(), [System.Text.UTF8Encoding]::new($false))

$dlStart = Get-Date
Write-Output "Starting aria2c parallel download into $uupsDir ..."
& aria2c `
    --no-conf `
    --console-log-level=warn `
    --summary-interval=30 `
    --input-file="$ariaListPath" `
    --dir="$uupsDir" `
    --max-concurrent-downloads=4 `
    --max-connection-per-server=8 `
    --split=8 `
    --min-split-size=5M `
    --max-tries=10 `
    --retry-wait=5 `
    --timeout=60 `
    --connect-timeout=30 `
    --continue=true `
    --allow-overwrite=true `
    --auto-file-renaming=false `
    --file-allocation=none `
    --check-integrity=true

if ($LASTEXITCODE -ne 0) {
    throw "aria2c failed to download UUP files (exit code $LASTEXITCODE)."
}
$dlElapsed = ((Get-Date) - $dlStart).TotalMinutes
Write-Output ("UUP download completed in {0:F2} minutes." -f $dlElapsed)

# ---- 5. Download and configure uup-converter-wimlib ----
$converterUrl = Get-ConverterArchiveUrl
$converterArchive = Join-Path $WorkDir 'uup-converter-wimlib.7z'
Write-Output "Downloading uup-converter-wimlib from $converterUrl ..."
Invoke-WebRequest -Uri $converterUrl -OutFile $converterArchive -Headers @{ 'User-Agent' = $UserAgent } -TimeoutSec 120

$sevenZipCmd = Get-Command 7z -ErrorAction SilentlyContinue
$sevenZipExe = if ($sevenZipCmd) {
    $sevenZipCmd.Source
} elseif (Test-Path 'C:\Program Files\7-Zip\7z.exe') {
    'C:\Program Files\7-Zip\7z.exe'
} else {
    throw "7-Zip (7z.exe) not found on runner."
}
& $sevenZipExe x -y "-o$converterDir" "$converterArchive" | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "Failed to extract uup-converter-wimlib archive (exit code $LASTEXITCODE)."
}

$configPath = Join-Path $converterDir 'ConvertConfig.ini'
if (-not (Test-Path $configPath)) {
    throw "ConvertConfig.ini not found after extracting uup-converter-wimlib."
}

$ini = Get-Content -Path $configPath -Raw
$updFlag = if ($IntegrateUpdates) { '1' } else { '0' }
$ini = Set-IniKey -Content $ini -Key 'AutoStart'    -Value '1'
$ini = Set-IniKey -Content $ini -Key 'AutoExit'     -Value '1'
$skipAppsFlag = if ($SkipApps) { '1' } else { '0' }
$ini = Set-IniKey -Content $ini -Key 'AddUpdates'   -Value $updFlag
$ini = Set-IniKey -Content $ini -Key 'Cleanup'      -Value '0'
$ini = Set-IniKey -Content $ini -Key 'ResetBase'    -Value '0'
$ini = Set-IniKey -Content $ini -Key 'SkipApps'     -Value $skipAppsFlag
$ini = Set-IniKey -Content $ini -Key 'NetFx3'       -Value '0'
$ini = Set-IniKey -Content $ini -Key 'wim2esd'      -Value '0'
$ini = Set-IniKey -Content $ini -Key 'SkipISO'      -Value '0'
$ini = Set-IniKey -Content $ini -Key 'StartVirtual' -Value ($(if ($isVirtual) { '1' } else { '0' }))
if ($isVirtual) {
    $ini = Set-IniKey -Content $ini -Key 'vAutoStart'    -Value '1'
    $ini = Set-IniKey -Content $ini -Key 'vDeleteSource' -Value '1'
    $ini = Set-IniKey -Content $ini -Key 'vAutoEditions' -Value $virtualEditionName
}
[System.IO.File]::WriteAllText($configPath, $ini, [System.Text.UTF8Encoding]::new($false))

# ---- 6. Run uup-converter-wimlib headlessly ----
$convStart = Get-Date
Write-Output "Running convert-UUP.cmd (AddUpdates=$updFlag, Virtual=$isVirtual)..."
Push-Location $converterDir
try {
    & cmd.exe /c convert-UUP.cmd
    if ($LASTEXITCODE -ne 0) {
        throw "convert-UUP.cmd exited with code $LASTEXITCODE."
    }
} finally {
    Pop-Location
}
$convElapsed = ((Get-Date) - $convStart).TotalMinutes
Write-Output ("UUP conversion completed in {0:F2} minutes." -f $convElapsed)

$generatedIso = Get-ChildItem -Path $converterDir -Filter '*.iso' -File | Select-Object -First 1
if (-not $generatedIso) {
    throw "No ISO file was produced by convert-UUP.cmd in $converterDir."
}

$outParent = Split-Path -Path $resolvedOutput -Parent
if (-not [string]::IsNullOrWhiteSpace($outParent) -and -not (Test-Path $outParent)) {
    New-Item -ItemType Directory -Path $outParent -Force | Out-Null
}
Move-Item -Path $generatedIso.FullName -Destination $resolvedOutput -Force
$sizeGB = [math]::Round((Get-Item $resolvedOutput).Length / 1GB, 2)
Write-Output "Created source ISO: $resolvedOutput (${sizeGB} GB)"

# ---- 7. Clean up temporary UUP files immediately to free runner disk space ----
Write-Output "Cleaning up UUP work directory $WorkDir ..."
Remove-Item -Path $WorkDir -Recurse -Force -ErrorAction SilentlyContinue

# ---- 8. Write metadata JSON if requested ----
$meta = [ordered]@{
    uuid              = $UupUuid
    build             = $resolvedBuild
    title             = $resolvedTitle
    version           = $WindowsVersion
    edition           = $Edition
    language          = $uupLang
    architecture      = $Architecture
    integrate_updates = $IntegrateUpdates
    iso_path          = $resolvedOutput
    size_gb           = $sizeGB
}
if (-not [string]::IsNullOrWhiteSpace($MetadataOutPath)) {
    $meta | ConvertTo-Json -Depth 4 | Set-Content -Path $MetadataOutPath -Encoding UTF8
}
Write-Output "UUP ISO preparation finished successfully."
