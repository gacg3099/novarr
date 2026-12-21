<#
Novarr v1.6.7 - standalone wanted / scoring / grab helper
Native Windows PowerShell 5.1, pure ASCII, no Docker.
Server: http://127.0.0.1:8897/
CLI:    .\novagrab.ps1 -ScoreTest
        .\novagrab.ps1 -MonitorOnce

Dry-run is ON by default. In dry-run Novarr scores candidates and
records what it WOULD grab, but never calls any debrid service.
Keys live only on this PC (novagrab-config.ps1 and/or the local
setup record in novagrab-state.json). Never paste them in chat.
First run: if debrid / DMM keys are missing or still
placeholders, the web UI shows a setup wizard (keys + a local login
password). Existing configured installs skip the wizard.
#>
[CmdletBinding()]
param(
    [switch]$MonitorOnce,
    [switch]$ScoreTest,
    [string]$ScoreTestJson = "",
    [int]$Port = 0,
    [switch]$LibraryOnly,
    [string]$RootOverride = ""
)

$ErrorActionPreference = "Continue"
$script:Root = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not [string]::IsNullOrWhiteSpace($RootOverride)) { $script:Root = $RootOverride }
if ([string]::IsNullOrWhiteSpace($script:Root)) { $script:Root = (Get-Location).Path }
$script:StatePath = Join-Path $script:Root "novagrab-state.json"
$script:LogPath = Join-Path $script:Root "novagrab.log"
$script:UiPath = Join-Path $script:Root "novagrab-ui.html"
$script:ConfigPath = Join-Path $script:Root "novagrab-config.ps1"
$script:LastProviderCall = @{}
$script:TmdbCache = @{}
$script:LastTmdbCall = $null
$script:State = $null
$script:Sessions = @{}
$script:TransientSecrets = @()
$script:PendingCookie = ""
$script:InstanceMutex = $null
$script:InstanceMutexHeld = $false
$script:StateLock = New-Object System.Object
$script:MonitorStatus = [hashtable]::Synchronized(@{
    running = $false; source = ""; startedAt = ""; finishedAt = ""
    summaryJson = ""; error = ""
})
$script:MonitorPowerShell = $null
$script:MonitorHandle = $null
$script:ProgressStatus = [hashtable]::Synchronized(@{
    running = $false; progressJson = ""; computedAt = ""; error = ""
})
$script:ProgressPowerShell = $null
$script:ProgressHandle = $null

# ---------------- config ----------------
# Defaults. novagrab-config.ps1 (copied from the .example) overrides these
# by setting $script:NGConfig. Placeholder keys are treated as "no key".
$script:NGConfig = @{
    Port = 8897
    DryRun = $true
    RegrabIfMissing = $true
    RegrabCooldownHours = 24
    ReleaseDateGraceDays = 0
    RequireLibraryForGrabs = $true
    MonitorIntervalMinutes = 60
    ProviderMinIntervalSeconds = 5
    MaxApiRetries = 2
    RealDebridApiKey = ""
    TorBoxApiKey = ""
    AllDebridApiKey = ""
    PremiumizeApiKey = ""
    OffcloudApiKey = ""
    DebridLinkApiKey = ""
    PutIoApiKey = ""
    TmdbApiKey = ""
    TorBoxAllowZip = $false
    TorBoxAddOnlyIfCached = $false
    TorBoxSeed = 1
    NovaLibraryJsonPath = ""
    Providers = @()
}

if (Test-Path -LiteralPath $script:ConfigPath) {
    try {
        . $script:ConfigPath
    } catch {
        Write-Host ("Novarr: could not load novagrab-config.ps1: " + $_.Exception.Message)
    }
}
if ($Port -gt 0) { $script:NGConfig.Port = $Port }

function Test-PlaceholderKey {
    param([string]$Key)
    if ([string]::IsNullOrWhiteSpace($Key)) { return $true }
    if ($Key -match "PASTE_|YOUR_|PLACEHOLDER|example") { return $true }
    return $false
}

function Protect-Text {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return "" }
    $out = $Text
    $secretKeys = @()
    foreach ($cfgName in @("RealDebridApiKey","TorBoxApiKey","AllDebridApiKey","PremiumizeApiKey","OffcloudApiKey","DebridLinkApiKey","PutIoApiKey","TmdbApiKey")) {
        $secretKeys += [string](Get-Prop $script:NGConfig $cfgName "")
    }
    foreach ($tk in @($script:TransientSecrets)) { $secretKeys += [string]$tk }
    if ($null -ne $script:State) {
        $setupRec = Get-Prop (Get-Prop $script:State "settings" $null) "setup" $null
        if ($null -ne $setupRec) {
            foreach ($fn in @("realDebridKey","torBoxKey","allDebridKey","premiumizeKey","offcloudKey","debridLinkKey","putIoKey","dmmKey","tmdbKey")) {
                $secretKeys += [string](Get-Prop $setupRec $fn "")
            }
        }
    }
    if ($null -ne $script:NGConfig.Providers) {
        foreach ($prov in @($script:NGConfig.Providers)) {
            $secretKeys += [string](Get-Prop $prov "ApiKey" "")
        }
    }
    foreach ($k in $secretKeys) {
        if (-not [string]::IsNullOrWhiteSpace($k) -and $k.Length -ge 6) {
            $out = $out.Replace($k, "[REDACTED]")
        }
    }
    $out = $out -replace "(?i)Bearer\s+[A-Za-z0-9._\-]+", "Bearer [REDACTED]"
    $out = $out -replace "(?i)(api[_-]?key|key|token|auth_token|oauth_token)=[^&\s]+", '$1=[REDACTED]'
    $out = $out -replace "(?i)magnet:\?[^\s""']+", "magnet:[REDACTED]"
    return $out
}

function Write-NGLog {
    param([string]$Message)
    $line = (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + " " + (Protect-Text $Message)
    Write-Host $line
    try { Add-Content -LiteralPath $script:LogPath -Value $line -Encoding ASCII } catch { }
}

# Single-instance guard. Only the process holding this mutex may run
# the server or the monitor (and therefore grab). A duplicate waits
# briefly in case it is a tray Restart racing the old process exit,
# then exits without searching or grabbing anything.
function Try-AcquireInstanceMutex {
    param([int]$WaitSeconds = 10)
    if ($script:InstanceMutexHeld) { return $true }
    $createdNew = $false
    try {
        $script:InstanceMutex = New-Object System.Threading.Mutex($false, "Local\NovarrSingleInstance", [ref]$createdNew)
    } catch {
        Write-NGLog ("Could not create the Novarr single-instance lock: " + $_.Exception.Message)
        return $false
    }
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    while ($true) {
        try {
            if ($script:InstanceMutex.WaitOne(250)) {
                $script:InstanceMutexHeld = $true
                return $true
            }
        } catch [System.Threading.AbandonedMutexException] {
            $script:InstanceMutexHeld = $true
            return $true
        } catch {
            Write-NGLog ("Novarr single-instance lock failed: " + $_.Exception.Message)
            return $false
        }
        if ((Get-Date) -ge $deadline) { return $false }
    }
}

function Release-InstanceMutex {
    if ($script:InstanceMutexHeld -and $null -ne $script:InstanceMutex) {
        try { $script:InstanceMutex.ReleaseMutex() } catch { }
    }
    $script:InstanceMutexHeld = $false
    if ($null -ne $script:InstanceMutex) {
        try { $script:InstanceMutex.Dispose() } catch { }
        $script:InstanceMutex = $null
    }
}

# ---------------- small helpers ----------------
function ConvertTo-StringArray {
    param($Value)
    $list = New-Object System.Collections.ArrayList
    if ($null -eq $Value) { return ,@($list.ToArray()) }
    if ($Value -is [string]) {
        foreach ($part in ($Value -split ",")) {
            $p = $part.Trim()
            if ($p.Length -gt 0) { [void]$list.Add($p) }
        }
        return ,@($list.ToArray())
    }
    foreach ($item in @($Value)) {
        if ($null -eq $item) { continue }
        $s = ([string]$item).Trim()
        if ($s.Length -gt 0) { [void]$list.Add($s) }
    }
    return ,@($list.ToArray())
}

function Get-Prop {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -eq $Obj) { return $Default }
    if ($Obj -is [hashtable]) {
        if ($Obj.ContainsKey($Name)) { return $Obj[$Name] }
        return $Default
    }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $Default }
    return $prop.Value
}

function ConvertTo-IntOrZero {
    param($Value)
    if ($null -eq $Value) { return 0 }
    $n = 0
    if ([int]::TryParse(([string]$Value).Trim(), [ref]$n)) { return $n }
    return 0
}

function ConvertTo-DoubleOrZero {
    param($Value)
    if ($null -eq $Value) { return [double]0 }
    $n = [double]0
    $styles = [System.Globalization.NumberStyles]::Float
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    if ([double]::TryParse(([string]$Value).Trim(), $styles, $culture, [ref]$n)) { return $n }
    return [double]0
}

function New-NGId {
    return ([guid]::NewGuid().ToString("N")).Substring(0, 12)
}

function Get-NowIso {
    return (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss")
}

function Get-HashFromMagnet {
    param([string]$Magnet, [string]$Hash)
    if (-not [string]::IsNullOrWhiteSpace($Hash)) { return $Hash.Trim().ToLowerInvariant() }
    if ([string]::IsNullOrWhiteSpace($Magnet)) { return "" }
    $m = [regex]::Match($Magnet, "(?i)btih:([A-Za-z0-9]+)")
    if ($m.Success) { return $m.Groups[1].Value.ToLowerInvariant() }
    return ""
}

function ConvertTo-NormalizedTitle {
    param([string]$Title)
    if ([string]::IsNullOrWhiteSpace($Title)) { return "" }
    $t = $Title.ToLowerInvariant()
    $t = $t -replace "['']", ""
    $t = $t -replace "[^a-z0-9]+", " "
    $t = $t -replace "\s+", " "
    return $t.Trim()
}

# ---------------- state ----------------
function New-DefaultProfile {
    param([string]$Id, [string]$Name, $Qualities, $Types, [string]$Hdr, [double]$MaxSize)
    $qualityList = ConvertTo-StringArray $Qualities
    $typeList = ConvertTo-StringArray $Types
    return [pscustomobject][ordered]@{
        id = $Id; name = $Name
        qualities = $qualityList
        allowedReleaseTypes = $typeList
        language = "English"; maxSizeGB = $MaxSize
        hdrPreference = $Hdr
        preferredGroups = @(); rejectGroups = @()
        target = "Any configured"; targets = @("Any"); minScore = 0
        minSizeGB = 0; allowEarlyReleases = $false; allowDualMulti = $false
    }
}

function New-DefaultState {
    $profiles = @(
        (New-DefaultProfile "hd1080" "HD 1080p" @("1080p","720p") @("WEB-DL","BluRay","WEBRip","HDTV") "Any" 15),
        (New-DefaultProfile "uhd4k" "4K HDR" @("2160p","1080p") @("REMUX","BluRay","WEB-DL") "Prefer" 60),
        (New-DefaultProfile "any" "Any quality" @("1080p","720p","480p","2160p") @("WEB-DL","BluRay","WEBRip","HDTV","DVDRip","REMUX") "Any" 20)
    )
    return [pscustomobject][ordered]@{
        wanted = @()
        profiles = $profiles
        queue = @()
        history = @()
        blocklist = @()
        settings = [pscustomobject][ordered]@{
            dryRun = [bool]$script:NGConfig.DryRun
            liveConfirmed = $false
            regrabIfMissing = (Test-RegrabIfMissingDefault)
        }
    }
}

function Repair-State {
    param($State)
    if ($null -eq $State) { return (New-DefaultState) }
    foreach ($name in @("wanted","profiles","queue","history","blocklist")) {
        $v = Get-Prop $State $name $null
        if ($null -eq $v) {
            $State | Add-Member -NotePropertyName $name -NotePropertyValue @() -Force
        } elseif ($v -isnot [array]) {
            $State.$name = @($v)
        }
    }
    if ($null -eq (Get-Prop $State "settings" $null)) {
        $State | Add-Member -NotePropertyName "settings" -Force -NotePropertyValue ([pscustomobject][ordered]@{
            dryRun = [bool]$script:NGConfig.DryRun; liveConfirmed = $false
            regrabIfMissing = (Test-RegrabIfMissingDefault)
        })
    }
    if ($null -eq (Get-Prop $State.settings "dryRun" $null)) {
        $State.settings | Add-Member -NotePropertyName "dryRun" -NotePropertyValue ([bool]$script:NGConfig.DryRun) -Force
    }
    if ($null -eq (Get-Prop $State.settings "liveConfirmed" $null)) {
        $State.settings | Add-Member -NotePropertyName "liveConfirmed" -NotePropertyValue $false -Force
    }
    if ($null -eq (Get-Prop $State.settings "regrabIfMissing" $null)) {
        $State.settings | Add-Member -NotePropertyName "regrabIfMissing" -NotePropertyValue (Test-RegrabIfMissingDefault) -Force
    }
    if (@($State.profiles).Count -eq 0) { $State.profiles = @((New-DefaultState).profiles) }
    return $State
}

function Load-State {
    if (Test-Path -LiteralPath $script:StatePath) {
        try {
            $raw = Get-Content -LiteralPath $script:StatePath -Raw -Encoding UTF8
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $parsed = $raw | ConvertFrom-Json
                $script:State = Repair-State $parsed
                return
            }
        } catch {
            Write-NGLog ("State file unreadable, starting fresh: " + $_.Exception.Message)
        }
    }
    $script:State = New-DefaultState
    Save-State
}

function Save-StateLocked {
    # Caller must already hold StateLock. Unique temp + atomic move.
    $json = $script:State | ConvertTo-Json -Depth 12
    $tmp = $script:StatePath + "." + [guid]::NewGuid().ToString("N") + ".tmp"
    Set-Content -LiteralPath $tmp -Value $json -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $script:StatePath -Force
}

function Save-State {
    # The monitor runs in a background runspace sharing this state
    # object. Serialize every save so a UI save (e.g. Clear Queue)
    # and a monitor save can never tear each other's temp file.
    [System.Threading.Monitor]::Enter($script:StateLock)
    try { Save-StateLocked }
    finally { [System.Threading.Monitor]::Exit($script:StateLock) }
}

function Add-QueueEntry {
    param($Entry)
    [System.Threading.Monitor]::Enter($script:StateLock)
    try { $script:State.queue = @($Entry) + @($script:State.queue) }
    finally { [System.Threading.Monitor]::Exit($script:StateLock) }
}

function Test-DryRun {
    $s = Get-Prop $script:State "settings" $null
    if ($null -ne $s -and $null -ne (Get-Prop $s "dryRun" $null)) {
        return [bool](Get-Prop $s "dryRun" $true)
    }
    return [bool]$script:NGConfig.DryRun
}

function Test-RegrabIfMissingDefault {
    $v = Get-Prop $script:NGConfig "RegrabIfMissing" $null
    if ($null -eq $v) { return $true }
    return [bool]$v
}

function Test-RegrabIfMissing {
    $s = $null
    if ($null -ne $script:State) { $s = Get-Prop $script:State "settings" $null }
    if ($null -ne $s -and $null -ne (Get-Prop $s "regrabIfMissing" $null)) {
        return [bool](Get-Prop $s "regrabIfMissing" $true)
    }
    return (Test-RegrabIfMissingDefault)
}

function Get-RegrabCooldownHours {
    $h = ConvertTo-IntOrZero (Get-Prop $script:NGConfig "RegrabCooldownHours" 24)
    if ($h -lt 0) { $h = 0 }
    if ($h -gt 720) { $h = 720 }
    return $h
}

function Get-ReleaseDateGraceDays {
    # Days before the TMDB release date the gate opens. Default 0 =
    # no searching until release day. Clamped 0-60.
    $d = ConvertTo-IntOrZero (Get-Prop $script:NGConfig "ReleaseDateGraceDays" 0)
    if ($d -lt 0) { $d = 0 }
    if ($d -gt 60) { $d = 60 }
    return $d
}

function ConvertTo-ReleaseDateText {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return "" }
    $v = $Value.Trim()
    $dt = [datetime]::MinValue
    $ok = [datetime]::TryParseExact($v, "yyyy-MM-dd",
        [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::None, [ref]$dt)
    if (-not $ok) { return "" }
    return $dt.ToString("yyyy-MM-dd")
}

function Get-MinMovieSizeGB {
    # Fake/short-copy floor for movies when candidate size is known.
    # A profile minSizeGB above 0 replaces the automatic floor.
    param([string]$Quality, $Profile)
    $custom = ConvertTo-DoubleOrZero (Get-Prop $Profile "minSizeGB" 0)
    if ($custom -gt 0) { return $custom }
    switch ($Quality) {
        "2160p" { return [double]1.5 }
        "1080p" { return [double]0.7 }
        "720p"  { return [double]0.35 }
        "576p"  { return [double]0.2 }
        "480p"  { return [double]0.2 }
        "360p"  { return [double]0.1 }
        default { return [double]0 }
    }
}

function Add-History {
    param([string]$Status, [string]$Title, [string]$Hash, [string]$Detail, $Score)
    $entry = [pscustomobject][ordered]@{
        id = New-NGId; at = Get-NowIso; status = $Status
        title = $Title; hash = $Hash; detail = (Protect-Text $Detail); score = $Score
    }
    [System.Threading.Monitor]::Enter($script:StateLock)
    try {
        $script:State.history = @($entry) + @($script:State.history)
        if (@($script:State.history).Count -gt 500) {
            $script:State.history = @($script:State.history | Select-Object -First 500)
        }
    } finally { [System.Threading.Monitor]::Exit($script:StateLock) }
    return $entry
}

# ---------------- release parsing + scoring ----------------
function Get-QualityRank {
    param([string]$Quality)
    switch ($Quality) {
        "2160p" { return 5 }
        "1080p" { return 4 }
        "720p"  { return 3 }
        "576p"  { return 2 }
        "480p"  { return 2 }
        "360p"  { return 1 }
        default { return 0 }
    }
}

function Parse-ReleaseName {
    param([string]$Name, [string]$WantedTitle = "")
    $raw = ""
    if ($null -ne $Name) { $raw = [string]$Name }
    $upper = " " + (($raw.ToUpperInvariant()) -replace "[._\-]+", " ") + " "
    $upper = $upper -replace "\s+", " "

    $quality = "unknown"
    if ($upper -match "\b(2160P|4K|UHD)\b") { $quality = "2160p" }
    elseif ($upper -match "\b1080[PI]\b") { $quality = "1080p" }
    elseif ($upper -match "\b720P\b") { $quality = "720p" }
    elseif ($upper -match "\b576P\b") { $quality = "576p" }
    elseif ($upper -match "\b480P\b") { $quality = "480p" }
    elseif ($upper -match "\b360P\b") { $quality = "360p" }

    $source = "unknown"
    $isCam = $false
    if ($upper -match "\b(HDCAM|HDTS|CAM|TS|TELESYNC|TELECINE|HDTC)\b") { $source = "CAM"; $isCam = $true }
    elseif ($upper -match "\bREMUX\b") { $source = "REMUX" }
    elseif ($upper -match "\b(BLURAY|BDRIP|BRRIP|BDREMUX)\b") { $source = "BluRay" }
    elseif ($upper -match "\b(WEB DL|WEBDL)\b") { $source = "WEB-DL" }
    elseif ($upper -match "\b(WEBRIP|WEB RIP)\b") { $source = "WEBRip" }
    elseif ($upper -match "\bHDTV\b") { $source = "HDTV" }
    elseif ($upper -match "\b(DVDRIP|DVD)\b") { $source = "DVDRip" }
    elseif ($upper -match "\bWEB\b") { $source = "WEBRip" }

    $codec = "unknown"
    if ($upper -match "\bAV1\b") { $codec = "AV1" }
    elseif ($upper -match "\b(X265|H265|HEVC)\b") { $codec = "x265" }
    elseif ($upper -match "\b(X264|H264|AVC)\b") { $codec = "x264" }
    elseif ($upper -match "\bXVID\b") { $codec = "XviD" }

    $hdr = "SDR"
    if ($upper -match "\b(DOLBY VISION|DOVI)\b" -or $upper -match "\sDV\s") { $hdr = "DV" }
    elseif ($upper -match "HDR10\+" -or $upper -match "\bHDR10PLUS\b") { $hdr = "HDR10+" }
    elseif ($upper -match "\bHDR10\b") { $hdr = "HDR10" }
    elseif ($upper -match "\bHDR\b") { $hdr = "HDR" }

    # Strict language scan: collect EVERY language tag, not just the
    # first. Ger.Eng / DL / MULTi must not pass an English-only
    # profile just because Eng is also present. Subtitle-only tags
    # (Eng subs, MULTI SUBS) and WEB-DL are stripped first; DL on
    # its own means dual-language audio.
    $langScan = $upper
    if (-not [string]::IsNullOrWhiteSpace($WantedTitle)) {
        $wantUpper = " " + ((ConvertTo-NormalizedTitle $WantedTitle).ToUpperInvariant()) + " "
        if ($wantUpper.Trim().Length -gt 0) { $langScan = $langScan.Replace($wantUpper, " ") }
    }
    $langScan = $langScan -replace "\bWEB DL\b", " WEBDL "
    $langScan = $langScan -replace "\b[A-Z]{2,12} (SUBS|SUBTITLES|SUBBED)\b", " SUBS "
    $langScan = $langScan -replace "\b(SUBS|SUBTITLES|SUBBED|HC)\b", " "
    $isMulti = ($langScan -match "\bMULTI\b")
    $isDual = ($langScan -match "\b(DUAL|DL)\b")
    $langMap = @(
        @("TRUEFRENCH","French"), @("VOSTFR","French"), @("FRENCH","French"),
        @("FRE","French"), @("FRA","French"), @("VF","French"),
        @("GERMAN","German"), @("DEUTSCH","German"), @("GER","German"), @("DEU","German"),
        @("SPANISH","Spanish"), @("CASTELLANO","Spanish"), @("SPA","Spanish"), @("ESP","Spanish"),
        @("ITALIAN","Italian"), @("ITA","Italian"),
        @("PORTUGUESE","Portuguese"), @("POR","Portuguese"),
        @("RUSSIAN","Russian"), @("RUS","Russian"),
        @("HINDI","Hindi"), @("HIN","Hindi"),
        @("KOREAN","Korean"), @("KOR","Korean"),
        @("JAPANESE","Japanese"), @("JPN","Japanese"),
        @("CHINESE","Chinese"), @("CHI","Chinese"), @("ZHO","Chinese"),
        @("DUTCH","Dutch"), @("DUT","Dutch"), @("NLD","Dutch"),
        @("NORDIC","Nordic"), @("SWEDISH","Swedish"), @("SWE","Swedish"),
        @("DANISH","Danish"), @("DAN","Danish"), @("NORWEGIAN","Norwegian"), @("NOR","Norwegian"),
        @("FINNISH","Finnish"), @("FIN","Finnish"), @("POLISH","Polish"), @("POL","Polish"),
        @("CZECH","Czech"), @("CZE","Czech"), @("HUNGARIAN","Hungarian"), @("HUN","Hungarian"),
        @("TURKISH","Turkish"), @("TUR","Turkish"), @("ARABIC","Arabic"), @("ARA","Arabic"),
        @("HEBREW","Hebrew"), @("HEB","Hebrew"), @("GREEK","Greek"), @("GRE","Greek"),
        @("UKRAINIAN","Ukrainian"), @("UKR","Ukrainian"), @("THAI","Thai"), @("THA","Thai"),
        @("VIETNAMESE","Vietnamese"), @("VIE","Vietnamese"),
        @("INDONESIAN","Indonesian"), @("IND","Indonesian"),
        @("TAMIL","Tamil"), @("TAM","Tamil"), @("TELUGU","Telugu"), @("TEL","Telugu"),
        @("BENGALI","Bengali"), @("BEN","Bengali"), @("PERSIAN","Persian"), @("FARSI","Persian"),
        @("ROMANIAN","Romanian"), @("ROM","Romanian"), @("BULGARIAN","Bulgarian"), @("BUL","Bulgarian"),
        @("CROATIAN","Croatian"), @("HRV","Croatian"), @("SERBIAN","Serbian"), @("SRP","Serbian"),
        @("SLOVAK","Slovak"), @("SVK","Slovak"), @("LITHUANIAN","Lithuanian"), @("LIT","Lithuanian"),
        @("LATVIAN","Latvian"), @("LAV","Latvian"), @("ESTONIAN","Estonian"), @("EST","Estonian"),
        @("CATALAN","Catalan"), @("CAT","Catalan"), @("ICELANDIC","Icelandic"), @("ISL","Icelandic"),
        @("ENGLISH","English"), @("ENG","English")
    )
    $languages = New-Object System.Collections.ArrayList
    foreach ($pair in $langMap) {
        if ($langScan -match ("\b" + $pair[0] + "\b") -and -not $languages.Contains($pair[1])) {
            [void]$languages.Add($pair[1])
        }
    }
    $language = "unknown"
    if ($isMulti) { $language = "MULTI" }
    elseif ($isDual) { $language = "DUAL" }
    elseif ($languages.Count -gt 0) { $language = (@($languages) -join "+") }

    $group = ""
    $base = $raw -replace "\.(mkv|mp4|avi|m4v)$", ""
    $gm = [regex]::Match($base, "\[([A-Za-z0-9_.\-]+)\]\s*$")
    if ($gm.Success) { $group = $gm.Groups[1].Value }
    else {
        $gm = [regex]::Match($base, "-([A-Za-z0-9_]+)\s*$")
        if ($gm.Success) { $group = $gm.Groups[1].Value }
    }
    if ($group -match "^(?i)(x264|x265|h264|h265|hevc|av1|1080p|720p|2160p|480p|bluray|web|hdtv|remux|hdr|dv)$") { $group = "" }

    $season = 0; $episode = 0
    $se = [regex]::Match($raw, "(?i)S(\d{1,2})E(\d{1,3})")
    if ($se.Success) {
        $season = [int]$se.Groups[1].Value
        $episode = [int]$se.Groups[2].Value
    } else {
        $se = [regex]::Match($raw, "(?i)\bS(\d{1,2})\b(?!\d)")
        if ($se.Success) { $season = [int]$se.Groups[1].Value }
    }

    $year = 0
    $ym = [regex]::Matches($raw, "\b(19\d{2}|20\d{2})\b")
    if ($ym.Count -gt 0) { $year = [int]$ym[$ym.Count - 1].Groups[1].Value }

    return [pscustomobject][ordered]@{
        quality = $quality; source = $source; codec = $codec; hdr = $hdr
        language = $language; languages = @($languages); isMulti = [bool]$isMulti
        isDual = [bool]$isDual; group = $group; season = $season
        episode = $episode; year = $year; isCam = $isCam
    }
}


# ---------------- debrid grab targets ----------------
# Canonical ids: RD, TorBox, AllDebrid, Premiumize, Offcloud,
# DebridLink, PutIo. "Any" means every configured service. Legacy
# profile targets RD / TorBox / Both keep working unchanged.
function ConvertTo-TargetList {
    param($Targets, [string]$LegacyTarget = "Both")
    $raw = @()
    if ($null -ne $Targets) { $raw = @(ConvertTo-StringArray $Targets) }
    if ($raw.Count -eq 0 -and -not [string]::IsNullOrWhiteSpace($LegacyTarget)) {
        $raw = @($LegacyTarget -split "[,+]") | ForEach-Object { $_.Trim() }
    }
    $out = New-Object System.Collections.ArrayList
    foreach ($item in $raw) {
        $t = ([string]$item).Trim()
        $canon = ""
        switch -Regex ($t) {
            "^(?i:any|any configured|all configured)$" { $canon = "Any"; break }
            "^(?i:both)$" { [void]$out.Add("RD"); [void]$out.Add("TorBox"); continue }
            "^(?i:rd|real-?debrid)$" { $canon = "RD"; break }
            "^(?i:torbox|tb)$" { $canon = "TorBox"; break }
            "^(?i:alldebrid|ad)$" { $canon = "AllDebrid"; break }
            "^(?i:premiumize|pm)$" { $canon = "Premiumize"; break }
            "^(?i:offcloud|oc)$" { $canon = "Offcloud"; break }
            "^(?i:debrid-?link|dl)$" { $canon = "DebridLink"; break }
            "^(?i:put\.?io)$" { $canon = "PutIo"; break }
        }
        if (-not [string]::IsNullOrWhiteSpace($canon) -and -not $out.Contains($canon)) { [void]$out.Add($canon) }
    }
    if ($out.Count -eq 0) { [void]$out.Add("Any") }
    if ($out.Contains("Any")) { return ,@("Any") }
    return ,@($out.ToArray())
}
function Get-DebridServiceDefs {
    return @(
        [pscustomobject][ordered]@{ id = "RD"; label = "Real-Debrid"; configKey = "RealDebridApiKey"; setupKey = "realDebridKey" },
        [pscustomobject][ordered]@{ id = "TorBox"; label = "TorBox"; configKey = "TorBoxApiKey"; setupKey = "torBoxKey" },
        [pscustomobject][ordered]@{ id = "AllDebrid"; label = "AllDebrid"; configKey = "AllDebridApiKey"; setupKey = "allDebridKey" },
        [pscustomobject][ordered]@{ id = "Premiumize"; label = "Premiumize"; configKey = "PremiumizeApiKey"; setupKey = "premiumizeKey" },
        [pscustomobject][ordered]@{ id = "Offcloud"; label = "Offcloud"; configKey = "OffcloudApiKey"; setupKey = "offcloudKey" },
        [pscustomobject][ordered]@{ id = "DebridLink"; label = "Debrid-Link"; configKey = "DebridLinkApiKey"; setupKey = "debridLinkKey" },
        [pscustomobject][ordered]@{ id = "PutIo"; label = "put.io"; configKey = "PutIoApiKey"; setupKey = "putIoKey" }
    )
}
function Get-DebridKey {
    param([string]$Id)
    foreach ($def in @(Get-DebridServiceDefs)) {
        if ($def.id -eq $Id) { return [string](Get-Prop $script:NGConfig $def.configKey "") }
    }
    return ""
}
function Test-DebridConfigured {
    param([string]$Id)
    return (-not (Test-PlaceholderKey (Get-DebridKey $Id)))
}
function Resolve-GrabTargets {
    param($Profile)
    $targets = @(ConvertTo-TargetList (Get-Prop $Profile "targets" $null) ([string](Get-Prop $Profile "target" "Both")))
    $configured = @()
    foreach ($def in @(Get-DebridServiceDefs)) {
        if (Test-DebridConfigured $def.id) { $configured += $def.id }
    }
    if ($targets -contains "Any") { return ,@($configured) }
    $resolved = @()
    foreach ($t in $targets) { if ($configured -contains $t) { $resolved += $t } }
    return ,@($resolved)
}
function Get-TargetLabel {
    param($Targets)
    $labels = @()
    foreach ($t in @($Targets)) {
        if ($t -eq "Any") { $labels += "Any configured"; continue }
        $found = $false
        foreach ($def in @(Get-DebridServiceDefs)) {
            if ($def.id -eq $t) { $labels += $def.label; $found = $true }
        }
        if (-not $found) { $labels += [string]$t }
    }
    return ($labels -join " + ")
}

function Normalize-Profile {
    param($Profile)
    if ($null -eq $Profile) { $Profile = (New-DefaultState).profiles[0] }
    $hdr = [string](Get-Prop $Profile "hdrPreference" "Any")
    if (@("Any","Prefer","Require","Avoid") -notcontains $hdr) { $hdr = "Any" }
    $targetList = ConvertTo-TargetList (Get-Prop $Profile "targets" $null) ([string](Get-Prop $Profile "target" "Both"))
    $target = Get-TargetLabel $targetList
    $qualityList = ConvertTo-StringArray (Get-Prop $Profile "qualities" @())
    $typeList = ConvertTo-StringArray (Get-Prop $Profile "allowedReleaseTypes" @())
    $prefList = ConvertTo-StringArray (Get-Prop $Profile "preferredGroups" @())
    $rejectList = ConvertTo-StringArray (Get-Prop $Profile "rejectGroups" @())
    return [pscustomobject][ordered]@{
        id = [string](Get-Prop $Profile "id" "")
        name = [string](Get-Prop $Profile "name" "Profile")
        qualities = $qualityList
        allowedReleaseTypes = $typeList
        language = [string](Get-Prop $Profile "language" "English")
        maxSizeGB = ConvertTo-DoubleOrZero (Get-Prop $Profile "maxSizeGB" 0)
        hdrPreference = $hdr
        preferredGroups = $prefList
        rejectGroups = $rejectList
        target = $target
        targets = $targetList
        minScore = ConvertTo-IntOrZero (Get-Prop $Profile "minScore" 0)
        minSizeGB = ConvertTo-DoubleOrZero (Get-Prop $Profile "minSizeGB" 0)
        allowEarlyReleases = [bool](Get-Prop $Profile "allowEarlyReleases" $false)
        allowDualMulti = [bool](Get-Prop $Profile "allowDualMulti" $false)
    }
}

function Score-Candidate {
    param($Candidate, $Profile, $Wanted = $null)
    $p = Normalize-Profile $Profile
    $title = [string](Get-Prop $Candidate "title" "")
    if ([string]::IsNullOrWhiteSpace($title)) { $title = [string](Get-Prop $Candidate "releaseName" "") }
    $sizeGB = ConvertTo-DoubleOrZero (Get-Prop $Candidate "sizeGB" 0)
    $seeders = ConvertTo-IntOrZero (Get-Prop $Candidate "seeders" 0)
    $hash = Get-HashFromMagnet ([string](Get-Prop $Candidate "magnet" "")) ([string](Get-Prop $Candidate "hash" ""))
    $wantedTitleForParse = ""
    if ($null -ne $Wanted) { $wantedTitleForParse = [string](Get-Prop $Wanted "title" "") }
    $parsed = Parse-ReleaseName $title $wantedTitleForParse
    $explicitLang = ConvertTo-LanguageName ([string](Get-Prop $Candidate "language" ""))
    if (-not [string]::IsNullOrWhiteSpace($explicitLang)) {
        if ($explicitLang -eq "MULTI") { $parsed.isMulti = $true }
        elseif ($explicitLang -eq "DUAL") { $parsed.isDual = $true }
        elseif (@($parsed.languages) -notcontains $explicitLang) {
            $parsed.languages = @($parsed.languages) + @($explicitLang)
        }
        if ($parsed.language -eq "unknown") { $parsed.language = $explicitLang }
    }

    $reasons = New-Object System.Collections.ArrayList
    $rejects = New-Object System.Collections.ArrayList
    $score = 0

    # Hard rejects: CAM family is always rejected, no profile can allow it.
    if ($parsed.isCam) { [void]$rejects.Add("CAM/TS/HDCAM release - always rejected") }

    # Trailer / teaser / sample / fake copies are never the movie.
    # The wanted title itself is stripped first so a title that really
    # contains one of those words is not rejected for its own name.
    $normCand = ConvertTo-NormalizedTitle $title
    $normWant = ""
    if ($null -ne $Wanted) { $normWant = ConvertTo-NormalizedTitle ([string](Get-Prop $Wanted "title" "")) }
    $fakeScan = " " + $normCand + " "
    if ($normWant.Length -gt 0) { $fakeScan = $fakeScan.Replace(" " + $normWant + " ", " ") }
    $fakeScan = $fakeScan.Replace(" trailer park ", " ")
    if ($fakeScan -match "\b(trailer|teaser|sample|fake)\b") {
        [void]$rejects.Add("Looks like a trailer/teaser/sample/fake copy (name contains '" + $Matches[1] + "') - always rejected")
    }

    $qualities = @($p.qualities)
    if ($qualities.Count -gt 0) {
        $idx = -1
        for ($i = 0; $i -lt $qualities.Count; $i++) {
            if ($qualities[$i] -eq $parsed.quality) { $idx = $i; break }
        }
        if ($idx -lt 0) {
            [void]$rejects.Add("Quality " + $parsed.quality + " not in profile qualities (" + ($qualities -join ", ") + ")")
        } else {
            $qBase = @{ "2160p" = 40; "1080p" = 30; "720p" = 20; "576p" = 12; "480p" = 10; "360p" = 5 }
            $base = 0
            if ($qBase.ContainsKey($parsed.quality)) { $base = $qBase[$parsed.quality] }
            $prefBonus = ($qualities.Count - $idx) * 5
            $score += $base + $prefBonus
            [void]$reasons.Add("Quality " + $parsed.quality + " +" + $base + ", profile preference rank " + ($idx + 1) + " +" + $prefBonus)
        }
    }

    $types = @($p.allowedReleaseTypes)
    if ($types.Count -gt 0 -and -not $parsed.isCam) {
        $typeOk = $false
        foreach ($t in $types) { if ($t -eq $parsed.source) { $typeOk = $true; break } }
        if (-not $typeOk) {
            [void]$rejects.Add("Release type " + $parsed.source + " not allowed (" + ($types -join ", ") + ")")
        }
    }
    $sourceScore = @{ "REMUX" = 25; "BluRay" = 20; "WEB-DL" = 18; "WEBRip" = 12; "HDTV" = 8; "DVDRip" = 4 }
    if ($sourceScore.ContainsKey($parsed.source)) {
        $score += $sourceScore[$parsed.source]
        [void]$reasons.Add("Source " + $parsed.source + " +" + $sourceScore[$parsed.source])
    } elseif (-not $parsed.isCam) {
        [void]$reasons.Add("Source unknown +0")
    }

    $codecScore = @{ "AV1" = 8; "x265" = 8; "x264" = 5; "XviD" = 0 }
    if ($codecScore.ContainsKey($parsed.codec)) {
        $score += $codecScore[$parsed.codec]
        [void]$reasons.Add("Codec " + $parsed.codec + " +" + $codecScore[$parsed.codec])
    } else {
        [void]$reasons.Add("Codec unknown +0")
    }

    $hasHdr = ($parsed.hdr -ne "SDR")
    if ($p.hdrPreference -eq "Require" -and -not $hasHdr) {
        [void]$rejects.Add("Profile requires HDR/DV, release is SDR")
    }
    if ($hasHdr) {
        $hdrScore = @{ "DV" = 12; "HDR10+" = 10; "HDR10" = 9; "HDR" = 8 }
        $hs = 8
        if ($hdrScore.ContainsKey($parsed.hdr)) { $hs = $hdrScore[$parsed.hdr] }
        if ($p.hdrPreference -eq "Avoid") {
            $score -= 10
            [void]$reasons.Add("HDR " + $parsed.hdr + " but profile avoids HDR -10")
        } else {
            $score += $hs
            [void]$reasons.Add("HDR " + $parsed.hdr + " +" + $hs)
        }
    } else {
        [void]$reasons.Add("SDR +0")
    }

    if (-not [string]::IsNullOrWhiteSpace($p.language) -and $p.language -ne "Any") {
        $profileLang = ConvertTo-LanguageName $p.language
        $langs = @($parsed.languages)
        $foreign = @($langs | Where-Object { $_ -ne $profileLang })
        $hasProfileLang = ($langs -contains $profileLang)
        $dualMulti = ([bool]$parsed.isMulti -or [bool]$parsed.isDual)
        if ($foreign.Count -gt 0 -or $dualMulti) {
            $tagText = (@($foreign) -join ", ")
            if ($dualMulti) {
                if ($tagText.Length -gt 0) { $tagText += ", " }
                if ([bool]$parsed.isMulti) { $tagText += "MULTi" } else { $tagText += "dual/DL" }
            }
            if ($p.allowDualMulti -and ($hasProfileLang -or $dualMulti)) {
                $score += 2
                [void]$reasons.Add("Dual/multi language (" + $tagText + ") allowed by profile +2")
            } else {
                [void]$rejects.Add("Language tags " + $tagText + " - profile is " + $profileLang + " only (enable Allow dual/multi on the profile to accept)")
            }
        } elseif ($hasProfileLang) {
            $score += 10
            [void]$reasons.Add("Language " + $profileLang + " only +10")
        } else {
            [void]$reasons.Add("Language not tagged +0 (assumed OK)")
        }
    }

    $wantTypeForSize = "movie"
    if ($null -ne $Wanted) { $wantTypeForSize = [string](Get-Prop $Wanted "type" "movie") }
    $minMovieGB = [double]0
    if ($wantTypeForSize -eq "movie") { $minMovieGB = Get-MinMovieSizeGB $parsed.quality $p }
    if ($p.maxSizeGB -gt 0 -and $sizeGB -gt $p.maxSizeGB) {
        [void]$rejects.Add("Size " + $sizeGB + " GB over profile max " + $p.maxSizeGB + " GB")
    } elseif ($sizeGB -gt 0 -and $minMovieGB -gt 0 -and $sizeGB -lt $minMovieGB) {
        [void]$rejects.Add("Size " + [int][Math]::Round($sizeGB * 1024) + " MB is too small for a " + $parsed.quality + " movie (minimum " + [int][Math]::Round($minMovieGB * 1024) + " MB) - likely a fake/short copy")
    } elseif ($sizeGB -gt 0) {
        [void]$reasons.Add("Size " + $sizeGB + " GB within limit")
    } else {
        [void]$reasons.Add("Size unknown")
    }

    if (-not [string]::IsNullOrWhiteSpace($parsed.group)) {
        foreach ($g in @($p.rejectGroups)) {
            if ($g -eq $parsed.group) { [void]$rejects.Add("Group " + $parsed.group + " is in profile reject list") }
        }
        foreach ($g in @($p.preferredGroups)) {
            if ($g -eq $parsed.group) {
                $score += 15
                [void]$reasons.Add("Preferred group " + $parsed.group + " +15")
            }
        }
    }

    if ($seeders -gt 0) {
        $seedBonus = [int]([Math]::Min($seeders, 50) / 10)
        $score += $seedBonus
        [void]$reasons.Add("Seeders " + $seeders + " +" + $seedBonus)
    }

    # Cached-on-debrid signal (DMM sponsor feed: cachedon attr and/or
    # seeders=100 means instantly grabbable, seeders=1 means not cached;
    # /cached feed variants only return cached releases). Cached copies
    # get a preference bonus so they beat equal uncached copies. A
    # provider with CachedOnly = $true hard-rejects known-uncached ones.
    $cachedRaw = Get-Prop $Candidate "cached" $null
    $cachedKnown = ($null -ne $cachedRaw)
    $cached = $false
    if ($cachedKnown) { $cached = [bool]$cachedRaw }
    $cachedOn = [string](Get-Prop $Candidate "cachedOn" "")
    $cachedBonus = ConvertTo-IntOrZero (Get-Prop $Candidate "cachedBonus" 20)
    if ($cachedBonus -lt 0) { $cachedBonus = 0 }
    if ($cached) {
        $score += $cachedBonus
        $where = ""
        if (-not [string]::IsNullOrWhiteSpace($cachedOn)) { $where = " on " + $cachedOn }
        [void]$reasons.Add("Cached" + $where + " - instantly grabbable +" + $cachedBonus)
    } elseif ($cachedKnown) {
        [void]$reasons.Add("Not cached on debrid +0")
        if ([bool](Get-Prop $Candidate "cachedOnly" $false)) {
            [void]$rejects.Add("Not cached - provider is cached-only")
        }
    }

    # Wanted-specific matching (monitor path; skipped for plain score tests).
    if ($null -ne $Wanted) {
        $wantTitle = ConvertTo-NormalizedTitle ([string](Get-Prop $Wanted "title" ""))
        $candTitle = ConvertTo-NormalizedTitle $title
        if ($wantTitle.Length -gt 0) {
            $missing = @()
            foreach ($tok in ($wantTitle -split " ")) {
                if ($tok.Length -gt 0 -and (" " + $candTitle + " ") -notmatch ("\b" + [regex]::Escape($tok) + "\b")) {
                    $missing += $tok
                }
            }
            if ($missing.Count -gt 0) {
                [void]$rejects.Add("Title does not contain wanted title words: " + ($missing -join ", "))
            } else {
                [void]$reasons.Add("Title matches wanted title")
            }
        }
        $wantYear = ConvertTo-IntOrZero (Get-Prop $Wanted "year" 0)
        $wantType = [string](Get-Prop $Wanted "type" "movie")
        if ($wantType -eq "movie" -and $wantYear -gt 0 -and $parsed.year -gt 0 -and $parsed.year -ne $wantYear) {
            [void]$rejects.Add("Year " + $parsed.year + " does not match wanted year " + $wantYear)
        }
        $wantSeason = ConvertTo-IntOrZero (Get-Prop $Wanted "season" 0)
        $wantEpisode = ConvertTo-IntOrZero (Get-Prop $Wanted "episode" 0)
        $scope = [string](Get-Prop $Wanted "scope" "")
        if ($wantType -eq "show" -and $wantSeason -gt 0 -and $parsed.season -gt 0 -and $parsed.season -ne $wantSeason) {
            [void]$rejects.Add("Season " + $parsed.season + " does not match wanted season " + $wantSeason)
        }
        if ($wantType -eq "show" -and $scope -eq "episode" -and $wantEpisode -gt 0) {
            if ($parsed.episode -gt 0 -and $parsed.episode -ne $wantEpisode) {
                [void]$rejects.Add("Episode " + $parsed.episode + " does not match wanted episode " + $wantEpisode)
            } elseif ($parsed.episode -eq 0 -and $parsed.season -eq $wantSeason) {
                [void]$reasons.Add("Season pack covers wanted episode")
            }
        }
    }

    if ($p.minScore -gt 0 -and $score -lt $p.minScore) {
        [void]$rejects.Add("Score " + $score + " below profile minimum " + $p.minScore)
    }

    return [pscustomobject][ordered]@{
        title = $title; hash = $hash; sizeGB = $sizeGB; seeders = $seeders
        cached = $(if ($cachedKnown) { $cached } else { $null }); cachedOn = $cachedOn
        score = $score; accepted = ($rejects.Count -eq 0)
        reasons = $reasons.ToArray(); rejects = $rejects.ToArray()
        parsed = $parsed; profileId = $p.id; profileName = $p.name
    }
}

# ---------------- already-have check (optional Nova library JSON) ----------------
function Get-LibraryLoadResult {
    # ok=$false means: a library path is configured but the file is
    # missing, unreadable, or empty. The monitor treats that as a
    # fail-safe stop (no grabs) instead of assuming everything is
    # missing and grabbing duplicates.
    $result = [pscustomobject][ordered]@{
        items = @(); ok = $false; configured = $false; detail = ""
    }
    $path = [string]$script:NGConfig.NovaLibraryJsonPath
    if ([string]::IsNullOrWhiteSpace($path)) {
        $result.detail = "NovaLibraryJsonPath is not set"
        return $result
    }
    $result.configured = $true
    if (-not (Test-Path -LiteralPath $path)) {
        $result.detail = "Nova library JSON not found at the configured path"
        Write-NGLog ($result.detail + "; already-have check cannot run")
        return $result
    }
    try {
        $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) {
            $result.detail = "Nova library JSON is empty"
            Write-NGLog ($result.detail + "; already-have check cannot run")
            return $result
        }
        $parsed = $raw | ConvertFrom-Json
        $items = @()
        if ($parsed -is [array]) { $items = @($parsed) }
        else {
            # Project Nova writes ONE object with separate shows,
            # movies and unsorted arrays. Merge every kind present:
            # picking the first key found (movies) made every show
            # invisible to the already-have check, so existing
            # episodes were grabbed again (v1.6.7 fix).
            $foundKey = $false
            $counts = @()
            foreach ($key in @("shows","movies","unsorted")) {
                $prop = $parsed.PSObject.Properties[$key]
                if ($null -ne $prop) {
                    $foundKey = $true
                    $arr = @($prop.Value | Where-Object { $null -ne $_ })
                    $items = @($items) + @($arr)
                    $counts += ($key + "=" + $arr.Count)
                }
            }
            if (-not $foundKey) {
                foreach ($key in @("items","titles","library","results")) {
                    $v = Get-Prop $parsed $key $null
                    if ($null -ne $v) { $items = @($v); $foundKey = $true; break }
                }
            }
            if (-not $foundKey) { $items = @($parsed) }
            if ($counts.Count -gt 0) { $result.detail = ($counts -join " ") }
        }
        if ($items.Count -eq 0) {
            $result.detail = "Nova library JSON contains no items"
            Write-NGLog ($result.detail + "; already-have check cannot run")
            return $result
        }
        $result.items = $items
        $result.ok = $true
        if ([string]::IsNullOrWhiteSpace([string]$result.detail)) { $result.detail = "items=" + $items.Count }
        $result.detail = "library loaded (" + $result.detail + ")"
        return $result
    } catch {
        $result.detail = "Nova library JSON unreadable: " + $_.Exception.Message
        Write-NGLog $result.detail
        return $result
    }
}

function Load-LibraryItems {
    $loaded = Get-LibraryLoadResult
    return ,@($loaded.items)
}

function ConvertTo-LibraryTitleKey {
    # Looser than ConvertTo-NormalizedTitle, for matching wanted
    # titles against library titles / filenames: "&" = "and",
    # apostrophes vanish, leading "the" is dropped, and filename
    # tails (SxxExx, year, quality/source/codec words) are cut.
    param([string]$Title)
    if ([string]::IsNullOrWhiteSpace($Title)) { return "" }
    $t = $Title.Trim()
    $t = $t -replace "(?i)\.(mkv|mp4|avi|m4v|mov|wmv)$", ""
    $t = $t -replace "&", " and "
    $t = ConvertTo-NormalizedTitle $t
    $cut = @()
    foreach ($tok in ($t -split " ")) {
        if ($tok -match "^s\d{1,2}e\d{1,3}$") { break }
        if ($tok -match "^(19|20)\d{2}$") { break }
        if ($tok -match "^(2160p|1080p|1080i|720p|576p|480p|360p|4k|uhd|bluray|bdrip|brrip|web|webdl|webrip|hdtv|dvdrip|remux|hdcam|cam|ts|x264|x265|h264|h265|hevc|av1|xvid|hdr|hdr10|dv|sdr|proper|repack)$") { break }
        if ($tok.Length -gt 0) { $cut += $tok }
    }
    $t = ($cut -join " ").Trim()
    if ($t.StartsWith("the ")) { $t = $t.Substring(4).Trim() }
    return $t
}

function Test-LibraryTitleMatch {
    # Equal keys match. So does one key containing all the other's
    # words (subtitle / "The ..." / "and" differences), which is how
    # "Young and Restless" matches "The Young and the Restless" and
    # "Law And Order Toronto Criminal Intent" matches the library's
    # "Law & Order Toronto: Criminal Intent". Episode checks below
    # still have to pass, so a loose title alone never skips a grab
    # of a specific missing episode.
    param([string]$WantKey, [string]$ItemKey)
    if ($WantKey.Length -eq 0 -or $ItemKey.Length -eq 0) { return $false }
    if ($WantKey -eq $ItemKey) { return $true }
    $wantToks = @($WantKey -split " " | Where-Object { $_.Length -gt 0 -and $_ -ne "the" -and $_ -ne "and" })
    $itemToks = @($ItemKey -split " " | Where-Object { $_.Length -gt 0 -and $_ -ne "the" -and $_ -ne "and" })
    if ($wantToks.Count -eq 0 -or $itemToks.Count -eq 0) { return $false }
    $wantInItem = $true
    foreach ($tok in $wantToks) { if ($itemToks -notcontains $tok) { $wantInItem = $false; break } }
    if ($wantInItem) { return $true }
    $itemInWant = $true
    foreach ($tok in $itemToks) { if ($wantToks -notcontains $tok) { $itemInWant = $false; break } }
    return $itemInWant
}

function Get-LibraryTitleKeys {
    param($Item)
    $keys = New-Object System.Collections.ArrayList
    foreach ($field in @("title","name","seriesTitle","showTitle","path","file","filename")) {
        $text = [string](Get-Prop $Item $field "")
        if ([string]::IsNullOrWhiteSpace($text)) { continue }
        if ($field -eq "path" -or $field -eq "file" -or $field -eq "filename") {
            $leaf = ($text -split "[\\/]")[-1]
            $k = ConvertTo-LibraryTitleKey $leaf
            if ($k.Length -gt 0 -and -not $keys.Contains($k)) { [void]$keys.Add($k) }
            # Parent folder often holds the show name: Shows\<Title>\Season 54\<file>
            $parts = @($text -split "[\\/]" | Where-Object { $_.Length -gt 0 })
            if ($parts.Count -ge 3) {
                foreach ($idx in @(($parts.Count - 3), ($parts.Count - 2))) {
                    $folder = [string]$parts[$idx]
                    if ($folder -match "(?i)^season\s*\d+$") { continue }
                    $fk = ConvertTo-LibraryTitleKey $folder
                    if ($fk.Length -gt 0 -and -not $keys.Contains($fk)) { [void]$keys.Add($fk) }
                }
            }
        } else {
            $k = ConvertTo-LibraryTitleKey $text
            if ($k.Length -gt 0 -and -not $keys.Contains($k)) { [void]$keys.Add($k) }
        }
    }
    return ,@($keys.ToArray())
}

function Add-EpisodeKeysFromText {
    param([string]$Text, $Keys)
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    foreach ($m in [regex]::Matches($Text, "(?i)S(\d{1,2})E(\d{1,3})")) {
        $Keys[([int]$m.Groups[1].Value).ToString() + "x" + ([int]$m.Groups[2].Value).ToString()] = $true
    }
    foreach ($m in [regex]::Matches($Text, "(?i)season\s*(\d{1,2})\D{0,12}episode\s*(\d{1,3})")) {
        $Keys[([int]$m.Groups[1].Value).ToString() + "x" + ([int]$m.Groups[2].Value).ToString()] = $true
    }
    foreach ($m in [regex]::Matches($Text, "(?<!\d)(\d{1,2})x(\d{2,3})(?!\d)")) {
        $Keys[([int]$m.Groups[1].Value).ToString() + "x" + ([int]$m.Groups[2].Value).ToString()] = $true
    }
}

function Get-ItemEpisodeKeys {
    # Every shape a library item may carry episodes in: flat
    # season/episode, nested episodes[], seasons[].episodes[],
    # and SxxExx / 54x26 / "Season 54 Episode 26" in any text field.
    param($Item)
    $keys = @{}
    $season = ConvertTo-IntOrZero (Get-Prop $Item "season" 0)
    $episode = ConvertTo-IntOrZero (Get-Prop $Item "episode" 0)
    if ($season -gt 0 -and $episode -gt 0) { $keys[("$season" + "x" + "$episode")] = $true }
    foreach ($ep in @(Get-Prop $Item "episodes" @())) {
        if ($null -eq $ep) { continue }
        $es = ConvertTo-IntOrZero (Get-Prop $ep "season" 0)
        $ee = ConvertTo-IntOrZero (Get-Prop $ep "episode" 0)
        if ($es -gt 0 -and $ee -gt 0) { $keys[("$es" + "x" + "$ee")] = $true }
        foreach ($field in @("path","file","filename","name","title")) {
            Add-EpisodeKeysFromText ([string](Get-Prop $ep $field "")) $keys
        }
    }
    foreach ($seasonObj in @(Get-Prop $Item "seasons" @())) {
        if ($null -eq $seasonObj) { continue }
        $sn = ConvertTo-IntOrZero (Get-Prop $seasonObj "season" 0)
        if ($sn -le 0) { $sn = ConvertTo-IntOrZero (Get-Prop $seasonObj "n" 0) }
        if ($sn -le 0) { $sn = ConvertTo-IntOrZero (Get-Prop $seasonObj "seasonNumber" 0) }
        if ($sn -le 0) { $sn = ConvertTo-IntOrZero (Get-Prop $seasonObj "season_number" 0) }
        foreach ($ep in @(Get-Prop $seasonObj "episodes" @())) {
            if ($null -eq $ep) { continue }
            $es = ConvertTo-IntOrZero (Get-Prop $ep "season" 0)
            if ($es -le 0) { $es = $sn }
            $ee = ConvertTo-IntOrZero (Get-Prop $ep "episode" 0)
            if ($es -gt 0 -and $ee -gt 0) { $keys[("$es" + "x" + "$ee")] = $true }
            foreach ($field in @("path","file","filename","name","title")) {
                Add-EpisodeKeysFromText ([string](Get-Prop $ep $field "")) $keys
            }
        }
    }
    foreach ($field in @("path","file","filename","name","title")) {
        Add-EpisodeKeysFromText ([string](Get-Prop $Item $field "")) $keys
    }
    return $keys
}

function Test-LibraryHasEpisode {
    param($Wanted, $LibraryItems, [int]$Season, [int]$Episode)
    if ($Season -le 0 -or $Episode -le 0) { return $false }
    if ($null -eq $LibraryItems -or @($LibraryItems).Count -eq 0) { return $false }
    $wantKey = ConvertTo-LibraryTitleKey ([string](Get-Prop $Wanted "title" ""))
    $epKey = "$Season" + "x" + "$Episode"
    foreach ($item in @($LibraryItems)) {
        if ($null -eq $item) { continue }
        $titleOk = $false
        foreach ($k in @(Get-LibraryTitleKeys $item)) {
            if (Test-LibraryTitleMatch $wantKey $k) { $titleOk = $true; break }
        }
        if (-not $titleOk) { continue }
        $keys = Get-ItemEpisodeKeys $item
        if ($keys.ContainsKey($epKey)) { return $true }
    }
    return $false
}

function Test-LibraryHasSeason {
    param($Wanted, $LibraryItems, [int]$Season)
    if ($Season -le 0) { return $false }
    if ($null -eq $LibraryItems -or @($LibraryItems).Count -eq 0) { return $false }
    $wantKey = ConvertTo-LibraryTitleKey ([string](Get-Prop $Wanted "title" ""))
    foreach ($item in @($LibraryItems)) {
        if ($null -eq $item) { continue }
        $titleOk = $false
        foreach ($k in @(Get-LibraryTitleKeys $item)) {
            if (Test-LibraryTitleMatch $wantKey $k) { $titleOk = $true; break }
        }
        if (-not $titleOk) { continue }
        $keys = Get-ItemEpisodeKeys $item
        foreach ($ek in @($keys.Keys)) {
            if ($ek.StartsWith("$Season" + "x")) { return $true }
        }
    }
    return $false
}

function Get-CandidateEpisodeKeys {
    # Every SxxExx in a candidate title (multi-episode packs list
    # several). Returns hashtable "seasonxepisode" -> $true.
    param([string]$Title)
    $keys = @{}
    Add-EpisodeKeysFromText $Title $keys
    return $keys
}

function Test-AlreadyHave {
    param($Wanted, $Profile, $LibraryItems)
    $result = [pscustomobject][ordered]@{
        have = $false; upgrade = $false; detail = "not in library"; existingQuality = ""
        libraryKnown = $false; missing = $false
    }
    if ($null -eq $LibraryItems -or @($LibraryItems).Count -eq 0) {
        $result.detail = "no library data (NovaLibraryJsonPath not set or empty)"
        return $result
    }
    $wantKey = ConvertTo-LibraryTitleKey ([string](Get-Prop $Wanted "title" ""))
    $wantYear = ConvertTo-IntOrZero (Get-Prop $Wanted "year" 0)
    $wantType = [string](Get-Prop $Wanted "type" "movie")
    $wantSeason = ConvertTo-IntOrZero (Get-Prop $Wanted "season" 0)
    $wantEpisode = ConvertTo-IntOrZero (Get-Prop $Wanted "episode" 0)
    $scope = [string](Get-Prop $Wanted "scope" "")
    $bestRank = -1
    $bestQuality = ""
    $foundTitle = $false
    $foundWanted = $false

    foreach ($item in @($LibraryItems)) {
        if ($null -eq $item) { continue }
        $titleOk = $false
        foreach ($k in @(Get-LibraryTitleKeys $item)) {
            if (Test-LibraryTitleMatch $wantKey $k) { $titleOk = $true; break }
        }
        if (-not $titleOk) { continue }
        # Year only filters movies. For shows the wanted year is the
        # premiere year while library items often carry the episode
        # year, so a year mismatch must not hide existing episodes.
        if ($wantType -eq "movie") {
            $itemYear = ConvertTo-IntOrZero (Get-Prop $item "year" 0)
            if ($wantYear -gt 0 -and $itemYear -gt 0 -and $itemYear -ne $wantYear) { continue }
        }
        $foundTitle = $true
        if ($wantType -eq "show" -and $scope -eq "episode" -and $wantSeason -gt 0) {
            $keys = Get-ItemEpisodeKeys $item
            if (-not $keys.ContainsKey("$wantSeason" + "x" + "$wantEpisode")) { continue }
        }
        if ($wantType -eq "show" -and ($scope -eq "season" -or $scope -eq "seasonPack") -and $wantSeason -gt 0) {
            $keys = Get-ItemEpisodeKeys $item
            $seasonFound = $false
            foreach ($ek in @($keys.Keys)) {
                if ($ek.StartsWith("$wantSeason" + "x")) { $seasonFound = $true; break }
            }
            if (-not $seasonFound) { continue }
        }
        $foundWanted = $true
        $qText = [string](Get-Prop $item "quality" "")
        if ([string]::IsNullOrWhiteSpace($qText)) { $qText = [string](Get-Prop $item "resolution" "") }
        if ([string]::IsNullOrWhiteSpace($qText)) { $qText = [string](Get-Prop $item "path" "") }
        if ([string]::IsNullOrWhiteSpace($qText)) { $qText = [string](Get-Prop $item "file" "") }
        $q = (Parse-ReleaseName $qText).quality
        $rank = Get-QualityRank $q
        if ($rank -gt $bestRank) { $bestRank = $rank; $bestQuality = $q }
    }

    $result.libraryKnown = $true
    if (-not $foundWanted) {
        $result.missing = $true
        if ($foundTitle -and $wantType -eq "show" -and $scope -eq "episode") {
            $result.detail = "show in library but S" + $wantSeason + "E" + $wantEpisode + " is missing"
        }
        return $result
    }
    # Whole-show wanted items are never "have" just because the title
    # exists - new episodes may still be missing. The monitor checks
    # each candidate episode against the library instead, so existing
    # episodes are skipped and only missing ones can be grabbed.
    if ($wantType -eq "show" -and $scope -eq "all") {
        $result.detail = "show in library; checking candidates episode by episode"
        return $result
    }
    $result.have = $true
    $result.existingQuality = $bestQuality

    $p = Normalize-Profile $Profile
    $qualities = @($p.qualities)
    if ($qualities.Count -gt 0) {
        $topRank = Get-QualityRank $qualities[0]
        $existingOk = $false
        foreach ($q in $qualities) { if ($q -eq $bestQuality) { $existingOk = $true; break } }
        if ($bestRank -gt 0 -and (-not $existingOk -or $bestRank -lt $topRank)) {
            $result.upgrade = $true
            $result.detail = "have " + $bestQuality + ", profile top quality is " + $qualities[0] + " - upgrade wanted"
            return $result
        }
    }
    $result.detail = "already have " + $bestQuality + " meeting profile"
    return $result
}

# ---------------- provider adapters (user-configured index APIs only) ----------------
# Novarr ships NO indexers and scrapes nothing. The user may configure
# their own Torznab, Newznab, or generic JSON index API in
# novagrab-config.ps1. Prowlarr is NOT required: a direct Torznab indexer
# or an optional Jackett Torznab feed both speak the same Torznab shape.
# Manual paste in Score Test always works with no provider configured.
$script:ProviderStatus = @{}

function Get-ProviderType {
    param($Provider)
    $t = ([string](Get-Prop $Provider "Type" "")).Trim().ToLowerInvariant()
    if (@("torznab","newznab","json","manual") -contains $t) { return $t }
    return "json"
}

function Get-ProviderBaseUrl {
    param($Provider)
    $base = [string](Get-Prop $Provider "BaseUrl" "")
    if ([string]::IsNullOrWhiteSpace($base)) { $base = [string](Get-Prop $Provider "Url" "") }
    if ([string]::IsNullOrWhiteSpace($base)) {
        $tpl = [string](Get-Prop $Provider "UrlTemplate" "")
        if ($tpl -notmatch "\{") { $base = $tpl }
    }
    return $base.Trim()
}

function Test-ProviderConfigured {
    param($Provider)
    $type = Get-ProviderType $Provider
    if ($type -eq "manual") { return $true }
    if ($type -eq "json") {
        $tpl = [string](Get-Prop $Provider "UrlTemplate" "")
        if ([string]::IsNullOrWhiteSpace($tpl)) { $tpl = Get-ProviderBaseUrl $Provider }
        return (-not [string]::IsNullOrWhiteSpace($tpl) -and $tpl -notmatch "example\.invalid")
    }
    $base = Get-ProviderBaseUrl $Provider
    return (-not [string]::IsNullOrWhiteSpace($base) -and $base -notmatch "example\.invalid")
}

function Test-ProviderKeyPlaceholder {
    param($Provider)
    # Enabled-by-default safety: a provider whose ApiKey is still the
    # example placeholder (or empty) must never search or grab.
    if ((Get-ProviderType $Provider) -eq "manual") { return $false }
    $key = [string](Get-Prop $Provider "ApiKey" "")
    if ([string]::IsNullOrWhiteSpace($key)) { return $false }
    return (Test-PlaceholderKey $key)
}

function Get-ProviderCategories {
    param($Provider, $Wanted)
    $type = [string](Get-Prop $Wanted "type" "movie")
    $cats = ""
    if ($type -eq "show") {
        $cats = [string](Get-Prop $Provider "TvCategories" "")
        if ([string]::IsNullOrWhiteSpace($cats)) { $cats = [string](Get-Prop $Provider "CategoriesTv" "") }
        if ([string]::IsNullOrWhiteSpace($cats)) { $cats = "5000,5010,5020,5030,5040,5045,5050,5060,5070,5080" }
    } else {
        $cats = [string](Get-Prop $Provider "MovieCategories" "")
        if ([string]::IsNullOrWhiteSpace($cats)) { $cats = [string](Get-Prop $Provider "CategoriesMovie" "") }
        if ([string]::IsNullOrWhiteSpace($cats)) { $cats = "2000,2010,2020,2030,2040,2045,2050,2060" }
    }
    $clean = @()
    foreach ($part in ($cats -split ",")) {
        $p = $part.Trim()
        if ($p -match "^\d+$") { $clean += $p }
    }
    return ($clean -join ",")
}

function Get-WantedQuery {
    param($Wanted)
    $title = [string](Get-Prop $Wanted "title" "")
    $query = $title
    $season = ConvertTo-IntOrZero (Get-Prop $Wanted "season" 0)
    $episode = ConvertTo-IntOrZero (Get-Prop $Wanted "episode" 0)
    $scope = [string](Get-Prop $Wanted "scope" "")
    if ($season -gt 0 -and $episode -gt 0 -and $scope -eq "episode") {
        $query = $title + " S" + $season.ToString("00") + "E" + $episode.ToString("00")
    }
    return $query
}

function Test-IsDmmSponsorProvider {
    param($Provider)
    $preset = ([string](Get-Prop $Provider "Preset" "")).Trim().ToLowerInvariant()
    if ($preset -eq "dmm-sponsor") { return $true }
    $name = ([string](Get-Prop $Provider "Name" "")).Trim().ToLowerInvariant()
    if ($name -eq "dmm-sponsor") { return $true }
    $base = (Get-ProviderBaseUrl $Provider).ToLowerInvariant()
    return ($base -match "debridmediamanager\.com/api/(torznab|newznab)")
}

function ConvertTo-ImdbId {
    param([string]$Value)
    $v = ([string]$Value).Trim().ToLowerInvariant()
    if ($v -match "^(?:tt)?(\d{5,10})$") {
        # DMM normalizes padding itself; keep a canonical tt + digits.
        return ("tt" + $Matches[1])
    }
    return ""
}

function ConvertTo-NumericId {
    param([string]$Value)
    $v = ([string]$Value).Trim()
    if ($v -match "^\d{1,12}$") { return $v }
    return ""
}

function Build-ProviderUrl {
    param($Provider, $Wanted, [string]$Mode = "search")
    $type = Get-ProviderType $Provider
    $apiKey = [string](Get-Prop $Provider "ApiKey" "")
    if (Test-PlaceholderKey $apiKey) { $apiKey = "" }
    $title = [string](Get-Prop $Wanted "title" "")
    $query = Get-WantedQuery $Wanted
    $season = ConvertTo-IntOrZero (Get-Prop $Wanted "season" 0)
    $episode = ConvertTo-IntOrZero (Get-Prop $Wanted "episode" 0)
    $wantType = [string](Get-Prop $Wanted "type" "movie")
    $cats = Get-ProviderCategories $Provider $Wanted

    if ($type -eq "json") {
        $url = [string](Get-Prop $Provider "UrlTemplate" "")
        if ([string]::IsNullOrWhiteSpace($url)) { $url = Get-ProviderBaseUrl $Provider }
        $url = $url.Replace("{query}", [uri]::EscapeDataString($query))
        $url = $url.Replace("{title}", [uri]::EscapeDataString($title))
        $url = $url.Replace("{year}", [string](ConvertTo-IntOrZero (Get-Prop $Wanted "year" 0)))
        $url = $url.Replace("{type}", [uri]::EscapeDataString($wantType))
        $url = $url.Replace("{season}", [string]$season)
        $url = $url.Replace("{episode}", [string]$episode)
        $url = $url.Replace("{cat}", [uri]::EscapeDataString($cats))
        $url = $url.Replace("{imdbid}", [uri]::EscapeDataString((ConvertTo-ImdbId ([string](Get-Prop $Wanted "imdbId" "")))))
        $url = $url.Replace("{tmdbid}", [uri]::EscapeDataString((ConvertTo-NumericId ([string](Get-Prop $Wanted "tmdbId" "")))))
        $url = $url.Replace("{tvdbid}", [uri]::EscapeDataString((ConvertTo-NumericId ([string](Get-Prop $Wanted "tvdbId" "")))))
        $url = $url.Replace("{apikey}", [uri]::EscapeDataString($apiKey))
        return $url
    }

    # Torznab / Newznab: GET {base}/api?t=...&apikey=...&q=...&cat=...
    # Jackett feed shape: http://127.0.0.1:9117/api/v2.0/indexers/<id>/results/torznab/
    # becomes .../results/torznab/api?t=...  Direct indexer base may
    # already end in /api; both are normalized here.
    $base = (Get-ProviderBaseUrl $Provider).TrimEnd("/")
    if ($base -notmatch "(?i)/api$") { $base = $base + "/api" }
    $fn = "search"
    if ($Mode -eq "caps") { $fn = "caps" }
    elseif ($wantType -eq "show") { $fn = "tvsearch" }
    elseif ($wantType -eq "movie") { $fn = "movie" }
    $limit = ConvertTo-IntOrZero (Get-Prop $Provider "Limit" 100)
    if ($limit -le 0) { $limit = 100 }
    if ($limit -gt 100) { $limit = 100 }
    $parts = @("t=" + $fn)
    if (-not [string]::IsNullOrWhiteSpace($apiKey)) {
        $parts += "apikey=" + [uri]::EscapeDataString($apiKey)
    }
    if ($Mode -ne "caps") {
        if (-not [string]::IsNullOrWhiteSpace($query)) {
            $parts += "q=" + [uri]::EscapeDataString($query)
        }
        if (-not [string]::IsNullOrWhiteSpace($cats)) { $parts += "cat=" + $cats }
        # ID search: DMM sponsor Torznab supports imdbid (movie + tv)
        # and tvdbid (tv); it does not document tmdbid, so tmdbid is
        # only sent when the provider opts in with SupportsTmdbId.
        $imdbId = ConvertTo-ImdbId ([string](Get-Prop $Wanted "imdbId" ""))
        if (-not [string]::IsNullOrWhiteSpace($imdbId)) { $parts += "imdbid=" + $imdbId }
        if ($wantType -eq "show") {
            $tvdbId = ConvertTo-NumericId ([string](Get-Prop $Wanted "tvdbId" ""))
            if (-not [string]::IsNullOrWhiteSpace($tvdbId)) { $parts += "tvdbid=" + $tvdbId }
        }
        if ([bool](Get-Prop $Provider "SupportsTmdbId" $false)) {
            $tmdbId = ConvertTo-NumericId ([string](Get-Prop $Wanted "tmdbId" ""))
            if (-not [string]::IsNullOrWhiteSpace($tmdbId)) { $parts += "tmdbid=" + $tmdbId }
        }
        if ($wantType -eq "show" -and $season -gt 0) { $parts += "season=" + $season }
        if ($wantType -eq "show" -and $episode -gt 0 -and ([string](Get-Prop $Wanted "scope" "")) -eq "episode") {
            $parts += "ep=" + $episode
        }
        $parts += "extended=1"
        $parts += "limit=" + $limit
        $parts += "offset=0"
    }
    $sep = "?"
    if ($base.Contains("?")) { $sep = "&" }
    return ($base + $sep + ($parts -join "&"))
}

function Set-ProviderStatus {
    param([string]$Name, [bool]$Ok, [string]$Detail, [int]$Count = -1)
    $script:ProviderStatus[$Name] = [pscustomobject][ordered]@{
        at = Get-NowIso; ok = $Ok; detail = (Protect-Text $Detail); count = $Count
    }
}

function Invoke-ProviderHttp {
    param($Provider, [string]$Url)
    $name = [string](Get-Prop $Provider "Name" "provider")
    $hostName = "provider"
    try { $hostName = ([uri]$Url).Host } catch { }
    $minGap = ConvertTo-IntOrZero $script:NGConfig.ProviderMinIntervalSeconds
    if ($minGap -gt 0 -and $script:LastProviderCall.ContainsKey($name)) {
        $elapsed = ((Get-Date) - $script:LastProviderCall[$name]).TotalSeconds
        if ($elapsed -lt $minGap) { Start-Sleep -Seconds ([int][Math]::Ceiling($minGap - $elapsed)) }
    }
    $maxRetries = ConvertTo-IntOrZero $script:NGConfig.MaxApiRetries
    if ($maxRetries -lt 0) { $maxRetries = 0 }
    $attempt = 0
    while ($true) {
        $script:LastProviderCall[$name] = Get-Date
        try {
            $resp = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 30 -Headers @{ "User-Agent" = "Novarr/1.6.3" }
            return [pscustomobject][ordered]@{
                ok = $true; status = [int]$resp.StatusCode
                content = [string]$resp.Content; error = ""; host = $hostName
            }
        } catch {
            $status = 0
            try { $status = [int]$_.Exception.Response.StatusCode } catch { $status = 0 }
            if ($status -eq 429 -and $attempt -lt $maxRetries) {
                $wait = [int]([Math]::Pow(2, $attempt + 1) * 5)
                try {
                    $retryAfter = $_.Exception.Response.Headers["Retry-After"]
                    if (-not [string]::IsNullOrWhiteSpace([string]$retryAfter)) {
                        $wait = [Math]::Min(120, [Math]::Max(1, (ConvertTo-IntOrZero $retryAfter)))
                    }
                } catch { }
                Write-NGLog ("Provider " + $name + " (" + $hostName + ") rate limited (429); backing off " + $wait + "s")
                Start-Sleep -Seconds $wait
                $attempt++
                continue
            }
            $detail = "Provider " + $name + " (" + $hostName + ") request failed"
            if ($status -gt 0) { $detail = $detail + " with HTTP " + $status }
            if ($status -eq 401 -or $status -eq 403) {
                $detail = $detail + " - check the provider API key in novagrab-config.ps1"
            } elseif ($status -eq 404) {
                $detail = $detail + " - check the provider BaseUrl / API path"
            } elseif ($status -eq 429) {
                $detail = $detail + " - rate limited, try again later"
            } else {
                $detail = $detail + ": " + $_.Exception.Message
            }
            return [pscustomobject][ordered]@{
                ok = $false; status = $status; content = ""
                error = (Protect-Text $detail); host = $hostName
            }
        }
    }
}

function ConvertTo-LanguageName {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return "" }
    $v = $Value.Trim()
    $map = @{
        "en" = "English"; "eng" = "English"; "english" = "English"
        "fr" = "French"; "fre" = "French"; "fra" = "French"; "french" = "French"
        "de" = "German"; "ger" = "German"; "deu" = "German"; "german" = "German"
        "es" = "Spanish"; "spa" = "Spanish"; "spanish" = "Spanish"
        "it" = "Italian"; "ita" = "Italian"; "italian" = "Italian"
        "pt" = "Portuguese"; "por" = "Portuguese"; "portuguese" = "Portuguese"
        "ru" = "Russian"; "rus" = "Russian"; "russian" = "Russian"
        "hi" = "Hindi"; "hin" = "Hindi"; "hindi" = "Hindi"
        "ko" = "Korean"; "kor" = "Korean"; "korean" = "Korean"
        "ja" = "Japanese"; "jpn" = "Japanese"; "japanese" = "Japanese"
        "zh" = "Chinese"; "chi" = "Chinese"; "zho" = "Chinese"; "chinese" = "Chinese"
        "nl" = "Dutch"; "dut" = "Dutch"; "nld" = "Dutch"; "dutch" = "Dutch"
        "multi" = "MULTI"; "dual" = "DUAL"
    }
    $key = $v.ToLowerInvariant()
    if ($map.ContainsKey($key)) { return $map[$key] }
    return $v
}

function New-NormalizedCandidate {
    param([string]$Title, [string]$Magnet, [string]$Hash, [double]$SizeGB,
          [int]$Seeders, [string]$Language, [string]$ProviderName,
          [string]$DownloadUrl = "", [string]$Category = "",
          $Cached = $null, [string]$CachedOn = "",
          [bool]$CachedOnly = $false, [int]$CachedBonus = 20)
    $cleanHash = Get-HashFromMagnet $Magnet $Hash
    return [pscustomobject][ordered]@{
        title = $Title; magnet = $Magnet; hash = $cleanHash
        sizeGB = $SizeGB; seeders = $Seeders
        language = (ConvertTo-LanguageName $Language)
        provider = $ProviderName; downloadUrl = $DownloadUrl
        category = $Category
        cached = $Cached; cachedOn = $CachedOn
        cachedOnly = $CachedOnly; cachedBonus = $CachedBonus
        grabbable = (-not [string]::IsNullOrWhiteSpace($Magnet) -or -not [string]::IsNullOrWhiteSpace($cleanHash))
    }
}

function ConvertFrom-JsonCandidates {
    param([string]$Content, [string]$ProviderName, $Provider = $null)
    $parsed = $Content | ConvertFrom-Json
    $items = @()
    if ($parsed -is [array]) { $items = @($parsed) }
    else {
        foreach ($key in @("results","candidates","items")) {
            $v = Get-Prop $parsed $key $null
            if ($null -ne $v) { $items = @($v); break }
        }
    }
    $out = New-Object System.Collections.ArrayList
    foreach ($item in @($items)) {
        $title = [string](Get-Prop $item "title" "")
        if ([string]::IsNullOrWhiteSpace($title)) { $title = [string](Get-Prop $item "releaseName" "") }
        if ([string]::IsNullOrWhiteSpace($title)) { $title = [string](Get-Prop $item "name" "") }
        if ([string]::IsNullOrWhiteSpace($title)) { continue }
        $sizeGB = ConvertTo-DoubleOrZero (Get-Prop $item "sizeGB" 0)
        if ($sizeGB -le 0) {
            $bytes = ConvertTo-DoubleOrZero (Get-Prop $item "size" 0)
            if ($bytes -gt 0) { $sizeGB = [Math]::Round($bytes / 1073741824, 3) }
        }
        $magnet = [string](Get-Prop $item "magnet" "")
        if ([string]::IsNullOrWhiteSpace($magnet)) { $magnet = [string](Get-Prop $item "magnetUrl" "") }
        $lang = [string](Get-Prop $item "language" "")
        if ([string]::IsNullOrWhiteSpace($lang)) { $lang = [string](Get-Prop $item "lang" "") }
        $cachedRaw = Get-Prop $item "cached" $null
        $cachedOn = [string](Get-Prop $item "cachedOn" "")
        if ([string]::IsNullOrWhiteSpace($cachedOn)) { $cachedOn = [string](Get-Prop $item "cachedon" "") }
        if ($null -eq $cachedRaw -and -not [string]::IsNullOrWhiteSpace($cachedOn)) { $cachedRaw = $true }
        $cachedOnly = $false; $cachedBonus = 20
        if ($null -ne $Provider) {
            $cachedOnly = [bool](Get-Prop $Provider "CachedOnly" $false)
            $cachedBonus = ConvertTo-IntOrZero (Get-Prop $Provider "CachedBonus" 20)
        }
        [void]$out.Add((New-NormalizedCandidate $title $magnet `
            ([string](Get-Prop $item "hash" "")) $sizeGB `
            (ConvertTo-IntOrZero (Get-Prop $item "seeders" 0)) $lang $ProviderName `
            ([string](Get-Prop $item "downloadUrl" "")) ([string](Get-Prop $item "category" "")) `
            $cachedRaw $cachedOn $cachedOnly $cachedBonus))
    }
    return ,@($out.ToArray())
}

function Get-XmlChildText {
    param($Node, [string]$LocalName)
    foreach ($child in @($Node.ChildNodes)) {
        if ($child.LocalName -eq $LocalName) { return ([string]$child.InnerText).Trim() }
    }
    return ""
}

function Get-NabErrorDetail {
    param([string]$Code, [string]$Desc)
    # Plain-English indexer errors. Never includes the URL or API key.
    switch ($Code) {
        "100" { return "indexer error 100 - API key missing or wrong; copy the DMM API key from Gatekeeper into novagrab-config.ps1 locally" }
        "101" { return "indexer error 101 - sponsorship lapsed or key not active; check Gatekeeper, then copy the current DMM API key locally" }
        "102" { return "indexer error 102 - a linked provider key is missing (TorBox/Premiumize/Offcloud feeds need that key linked on the DMM Torznab page), or use the rd/cached feed" }
        "202" { return "indexer error 202 - no such function; check the BaseUrl feed path (for DMM: /api/torznab/rd/cached, Novarr appends /api itself)" }
        "500" { return "indexer error 500 - search rate limit reached (DMM sponsor feed allows about 20 searches/minute per key); wait a minute and retry" }
        default {
            $d = ([string]$Desc).Trim()
            if ($d.Length -gt 160) { $d = $d.Substring(0, 160) }
            return ("indexer returned an error" + $(if ($Code) { " " + $Code } else { "" }) + $(if ($d) { ": " + $d } else { "" }))
        }
    }
}

function ConvertFrom-NabXmlCandidates {
    param([string]$Content, [string]$ProviderName, $Provider = $null)
    $doc = New-Object System.Xml.XmlDocument
    $doc.XmlResolver = $null
    $doc.LoadXml($Content)
    $errorNodes = $doc.SelectNodes("//*[local-name()='error']")
    if ($errorNodes.Count -gt 0) {
        $code = [string]$errorNodes[0].GetAttribute("code")
        $desc = [string]$errorNodes[0].GetAttribute("description")
        if ([string]::IsNullOrWhiteSpace($desc)) { $desc = ([string]$errorNodes[0].InnerText).Trim() }
        throw (Get-NabErrorDetail $code $desc)
    }
    $out = New-Object System.Collections.ArrayList
    foreach ($item in @($doc.SelectNodes("//*[local-name()='item']"))) {
        $title = Get-XmlChildText $item "title"
        if ([string]::IsNullOrWhiteSpace($title)) { continue }
        $attrs = @{}
        foreach ($node in @($item.SelectNodes("./*[local-name()='attr']"))) {
            $attrName = ([string]$node.GetAttribute("name")).ToLowerInvariant()
            $attrValue = [string]$node.GetAttribute("value")
            if ([string]::IsNullOrWhiteSpace($attrName)) { continue }
            if ($attrs.ContainsKey($attrName)) {
                $attrs[$attrName] = $attrs[$attrName] + "," + $attrValue
            } else {
                $attrs[$attrName] = $attrValue
            }
        }
        $guid = Get-XmlChildText $item "guid"
        $link = Get-XmlChildText $item "link"
        $enclosureUrl = ""
        $enclosureLength = [double]0
        foreach ($enc in @($item.SelectNodes("./*[local-name()='enclosure']"))) {
            $enclosureUrl = [string]$enc.GetAttribute("url")
            $enclosureLength = ConvertTo-DoubleOrZero $enc.GetAttribute("length")
            break
        }
        $magnet = ""
        foreach ($candidateUrl in @([string]$attrs["magneturl"], $guid, $link, $enclosureUrl)) {
            if ($candidateUrl -match "(?i)^magnet:\?") { $magnet = $candidateUrl; break }
        }
        $hash = ""
        if ($attrs.ContainsKey("infohash")) { $hash = [string]$attrs["infohash"] }
        $sizeBytes = [double]0
        if ($attrs.ContainsKey("size")) { $sizeBytes = ConvertTo-DoubleOrZero $attrs["size"] }
        if ($sizeBytes -le 0) { $sizeBytes = $enclosureLength }
        $sizeGB = [double]0
        if ($sizeBytes -gt 0) { $sizeGB = [Math]::Round($sizeBytes / 1073741824, 3) }
        $seeders = 0
        if ($attrs.ContainsKey("seeders")) { $seeders = ConvertTo-IntOrZero $attrs["seeders"] }
        $language = ""
        if ($attrs.ContainsKey("language")) { $language = [string]$attrs["language"] }
        $category = ""
        if ($attrs.ContainsKey("category")) { $category = [string]$attrs["category"] }
        $downloadUrl = ""
        if ([string]::IsNullOrWhiteSpace($magnet)) {
            if (-not [string]::IsNullOrWhiteSpace($enclosureUrl)) { $downloadUrl = $enclosureUrl }
            elseif ($link -match "(?i)^https?://") { $downloadUrl = $link }
        }
        # Cached signal: cachedon attr (multi-provider DMM feeds), a
        # cached attr if present, DMM seeders convention (100 = cached
        # instantly, 1 = not cached), or a /cached feed variant which
        # only returns cached releases by definition.
        $cachedOn = ""
        if ($attrs.ContainsKey("cachedon")) { $cachedOn = [string]$attrs["cachedon"] }
        $cached = $null
        if (-not [string]::IsNullOrWhiteSpace($cachedOn)) {
            $cached = $true
        } elseif ($attrs.ContainsKey("cached")) {
            $cached = ([string]$attrs["cached"] -match "(?i)^(1|true|yes)$")
        }
        $cachedOnly = $false; $cachedBonus = 20; $isDmm = $false; $feedCachedOnly = $false
        if ($null -ne $Provider) {
            $cachedOnly = [bool](Get-Prop $Provider "CachedOnly" $false)
            $cachedBonus = ConvertTo-IntOrZero (Get-Prop $Provider "CachedBonus" 20)
            $isDmm = Test-IsDmmSponsorProvider $Provider
            $feedCachedOnly = ((Get-ProviderBaseUrl $Provider) -match "(?i)/cached/?$")
        }
        if ($null -eq $cached -and $feedCachedOnly) { $cached = $true }
        if ($null -eq $cached -and $isDmm -and $seeders -ge 100) { $cached = $true }
        if ($null -eq $cached -and $isDmm -and $seeders -eq 1) { $cached = $false }
        [void]$out.Add((New-NormalizedCandidate $title $magnet $hash $sizeGB `
            $seeders $language $ProviderName $downloadUrl $category `
            $cached $cachedOn $cachedOnly $cachedBonus))
    }
    return ,@($out.ToArray())
}

function Invoke-ProviderFetch {
    param($Provider, $Wanted)
    $name = [string](Get-Prop $Provider "Name" "provider")
    $type = Get-ProviderType $Provider
    if ($type -eq "manual") { return ,@() }
    if (-not (Test-ProviderConfigured $Provider)) {
        $detail = "Provider " + $name + " (" + $type + ") is not configured yet - set its BaseUrl/UrlTemplate in novagrab-config.ps1"
        Write-NGLog $detail
        Set-ProviderStatus $name $false $detail 0
        return ,@()
    }
    if (Test-ProviderKeyPlaceholder $Provider) {
        $detail = "Provider " + $name + " is enabled but its ApiKey is still the placeholder in novagrab-config.ps1 - skipped, nothing searched or grabbed. Put the real key in locally and restart Novarr."
        Write-NGLog $detail
        Set-ProviderStatus $name $false $detail 0
        return ,@()
    }
    $url = Build-ProviderUrl $Provider $Wanted "search"
    $resp = Invoke-ProviderHttp $Provider $url
    if (-not $resp.ok) {
        Write-NGLog $resp.error
        Set-ProviderStatus $name $false $resp.error 0
        return ,@()
    }
    try {
        if ($type -eq "json") {
            $items = ConvertFrom-JsonCandidates $resp.content $name $Provider
        } else {
            $items = ConvertFrom-NabXmlCandidates $resp.content $name $Provider
        }
    } catch {
        $detail = "Provider " + $name + " (" + $resp.host + ") returned data Novarr could not parse as " + $type + ": " + $_.Exception.Message
        Write-NGLog $detail
        Set-ProviderStatus $name $false $detail 0
        return ,@()
    }
    $title = [string](Get-Prop $Wanted "title" "")
    $detail = "Provider " + $name + " (" + $type + ") returned " + @($items).Count + " candidate(s) for " + $title
    Write-NGLog $detail
    Set-ProviderStatus $name $true $detail @($items).Count
    return ,@($items)
}

function Test-Provider {
    param($Provider)
    $name = [string](Get-Prop $Provider "Name" "provider")
    $type = Get-ProviderType $Provider
    $result = [pscustomobject][ordered]@{
        name = $name; type = $type
        enabled = [bool](Get-Prop $Provider "Enabled" $false)
        configured = (Test-ProviderConfigured $Provider)
        ok = $false; status = 0; count = 0
        detail = ""; categories = ""; searchModes = ""
    }
    if ($type -eq "manual") {
        $result.ok = $true
        $result.detail = "Manual paste needs no provider - use Score Test."
        Set-ProviderStatus $name $true $result.detail 0
        return $result
    }
    if (-not $result.configured) {
        $result.detail = "Not configured yet - set BaseUrl (Torznab/Newznab) or UrlTemplate (JSON) in novagrab-config.ps1, then restart Novarr."
        Set-ProviderStatus $name $false $result.detail 0
        return $result
    }
    if (Test-ProviderKeyPlaceholder $Provider) {
        $result.detail = "ApiKey is still the placeholder in novagrab-config.ps1 - put the real key in locally and restart Novarr, then Test again. Nothing was searched or grabbed."
        Set-ProviderStatus $name $false $result.detail 0
        return $result
    }
    $dummy = [pscustomobject]@{
        title = "test"; year = 0; type = "movie"; scope = "movie"; season = 0; episode = 0
    }
    if ($type -eq "json") {
        $url = Build-ProviderUrl $Provider $dummy "search"
        $resp = Invoke-ProviderHttp $Provider $url
        $result.status = $resp.status
        if (-not $resp.ok) {
            $result.detail = $resp.error
            Set-ProviderStatus $name $false $result.detail 0
            return $result
        }
        try {
            $items = ConvertFrom-JsonCandidates $resp.content $name $Provider
            $result.ok = $true
            $result.count = @($items).Count
            $result.detail = "JSON provider answered and parsed cleanly (" + $result.count + " candidate(s) for the test search). Dry-run unchanged - nothing was grabbed."
        } catch {
            $result.detail = "Provider answered but the JSON did not parse: " + $_.Exception.Message
        }
        Set-ProviderStatus $name $result.ok $result.detail $result.count
        return $result
    }
    # Torznab / Newznab caps test: proves URL + API key + XML shape.
    $url = Build-ProviderUrl $Provider $dummy "caps"
    $resp = Invoke-ProviderHttp $Provider $url
    $result.status = $resp.status
    if (-not $resp.ok) {
        $result.detail = $resp.error
        Set-ProviderStatus $name $false $result.detail 0
        return $result
    }
    try {
        $doc = New-Object System.Xml.XmlDocument
        $doc.XmlResolver = $null
        $doc.LoadXml($resp.content)
        $errorNodes = $doc.SelectNodes("//*[local-name()='error']")
        if ($errorNodes.Count -gt 0) {
            $desc = [string]$errorNodes[0].GetAttribute("description")
            $code = [string]$errorNodes[0].GetAttribute("code")
            throw (Get-NabErrorDetail $code $desc)
        }
        $modes = @()
        foreach ($modeNode in @($doc.SelectNodes("//*[local-name()='searching']/*"))) {
            if ([string]$modeNode.GetAttribute("available") -ne "no") { $modes += $modeNode.LocalName }
        }
        $cats = @()
        foreach ($catNode in @($doc.SelectNodes("//*[local-name()='category']"))) {
            $catId = [string]$catNode.GetAttribute("id")
            $catName = [string]$catNode.GetAttribute("name")
            if (-not [string]::IsNullOrWhiteSpace($catId)) { $cats += ($catId + " " + $catName).Trim() }
            if ($cats.Count -ge 12) { break }
        }
        $result.ok = $true
        $result.searchModes = ($modes -join ", ")
        $result.categories = ($cats -join "; ")
        $result.detail = $type + " provider answered caps cleanly. Search modes: " +
            $(if ($result.searchModes) { $result.searchModes } else { "not listed" }) +
            ". Dry-run unchanged - nothing was grabbed."
        # DMM sponsor caps is unauthenticated, so caps alone does not
        # prove the key. Validate with one tiny search (limit stays
        # provider-sized; counts against the sponsor search budget).
        $validateKey = [bool](Get-Prop $Provider "ValidateKeyOnTest" $false)
        if ((Test-IsDmmSponsorProvider $Provider) -or $validateKey) {
            $searchUrl = Build-ProviderUrl $Provider $dummy "search"
            $searchResp = Invoke-ProviderHttp $Provider $searchUrl
            $result.status = $searchResp.status
            if (-not $searchResp.ok) {
                $result.ok = $false
                $result.detail = "Caps answered, but the key-check search failed: " + $searchResp.error
            } else {
                try {
                    $found = ConvertFrom-NabXmlCandidates $searchResp.content $name $Provider
                    $result.count = @($found).Count
                    $result.detail = "DMM sponsor feed answered caps AND the key-check search - API key and sponsorship look good (" +
                        $result.count + " candidate(s) for the test search). Dry-run unchanged - nothing was grabbed."
                } catch {
                    $result.ok = $false
                    $result.detail = "Caps answered, but the key-check search was refused by " + $searchResp.host + ": " + $_.Exception.Message
                }
            }
        }
    } catch {
        $result.detail = "Provider answered but caps XML did not parse: " + $_.Exception.Message
    }
    Set-ProviderStatus $name $result.ok $result.detail $result.count
    return $result
}


# ---------------- debrid grab APIs ----------------
function Invoke-ApiForm {
    param([string]$Url, [hashtable]$Headers, [hashtable]$Form, [string]$Label)
    $maxRetries = ConvertTo-IntOrZero $script:NGConfig.MaxApiRetries
    if ($maxRetries -lt 0) { $maxRetries = 0 }
    $attempt = 0
    while ($true) {
        try {
            $resp = Invoke-WebRequest -Uri $Url -Method Post -UseBasicParsing -TimeoutSec 60 -Headers $Headers -Body $Form
            $data = $null
            if (-not [string]::IsNullOrWhiteSpace([string]$resp.Content)) {
                try { $data = $resp.Content | ConvertFrom-Json } catch { $data = $resp.Content }
            }
            return [pscustomobject][ordered]@{ ok = $true; status = [int]$resp.StatusCode; data = $data; error = "" }
        } catch {
            $status = 0
            $bodyText = ""
            try {
                $status = [int]$_.Exception.Response.StatusCode
                $stream = $_.Exception.Response.GetResponseStream()
                $reader = New-Object System.IO.StreamReader($stream)
                $bodyText = $reader.ReadToEnd()
            } catch { }
            if ($status -eq 429 -and $attempt -lt $maxRetries) {
                $wait = [int]([Math]::Pow(2, $attempt + 1) * 5)
                try {
                    $retryAfter = $_.Exception.Response.Headers["Retry-After"]
                    if (-not [string]::IsNullOrWhiteSpace([string]$retryAfter)) {
                        $wait = [Math]::Min(120, [Math]::Max(1, (ConvertTo-IntOrZero $retryAfter)))
                    }
                } catch { }
                Write-NGLog ($Label + " rate limited (429); backing off " + $wait + "s")
                Start-Sleep -Seconds $wait
                $attempt++
                continue
            }
            $msg = $_.Exception.Message
            if (-not [string]::IsNullOrWhiteSpace($bodyText)) { $msg = $msg + " " + $bodyText }
            return [pscustomobject][ordered]@{ ok = $false; status = $status; data = $null; error = (Protect-Text $msg) }
        }
    }
}

function Invoke-RealDebridGrab {
    param([string]$Magnet, [string]$Title)
    $key = [string]$script:NGConfig.RealDebridApiKey
    if (Test-PlaceholderKey $key) {
        return [pscustomobject][ordered]@{ ok = $false; service = "Real-Debrid"; detail = "no Real-Debrid key configured in novagrab-config.ps1" }
    }
    $headers = @{ "Authorization" = "Bearer " + $key }
    # Step 1: addMagnet. Step 2 (required): selectFiles files=all, or the
    # torrent sits unselected and never starts.
    $add = Invoke-ApiForm "https://api.real-debrid.com/rest/1.0/torrents/addMagnet" $headers @{ magnet = $Magnet } "Real-Debrid addMagnet"
    if (-not $add.ok) {
        return [pscustomobject][ordered]@{ ok = $false; service = "Real-Debrid"; detail = ("addMagnet failed (" + $add.status + "): " + $add.error) }
    }
    $id = [string](Get-Prop $add.data "id" "")
    if ([string]::IsNullOrWhiteSpace($id)) {
        return [pscustomobject][ordered]@{ ok = $false; service = "Real-Debrid"; detail = "addMagnet returned no torrent id" }
    }
    $selectUrl = "https://api.real-debrid.com/rest/1.0/torrents/selectFiles/" + [uri]::EscapeDataString($id)
    $sel = Invoke-ApiForm $selectUrl $headers @{ files = "all" } "Real-Debrid selectFiles"
    if (-not $sel.ok) {
        return [pscustomobject][ordered]@{ ok = $false; service = "Real-Debrid"; detail = ("added id " + $id + " but selectFiles failed (" + $sel.status + "): " + $sel.error) }
    }
    return [pscustomobject][ordered]@{ ok = $true; service = "Real-Debrid"; detail = ("added + files selected, torrent id " + $id) }
}

function Invoke-TorBoxGrab {
    param([string]$Magnet, [string]$Title, [string]$Hash)
    $key = [string]$script:NGConfig.TorBoxApiKey
    if (Test-PlaceholderKey $key) {
        return [pscustomobject][ordered]@{ ok = $false; service = "TorBox"; detail = "no TorBox key configured in novagrab-config.ps1" }
    }
    $headers = @{ "Authorization" = "Bearer " + $key }
    if (-not [string]::IsNullOrWhiteSpace($Hash)) {
        try {
            $checkUrl = "https://api.torbox.app/v1/api/torrents/checkcached?hash=" + [uri]::EscapeDataString($Hash)
            $check = Invoke-WebRequest -Uri $checkUrl -UseBasicParsing -TimeoutSec 30 -Headers $headers
            Write-NGLog ("TorBox checkcached for hash " + $Hash.Substring(0, [Math]::Min(8, $Hash.Length)) + "...: " + (Protect-Text ([string]$check.Content)))
        } catch {
            Write-NGLog ("TorBox checkcached failed (continuing to create): " + $_.Exception.Message)
        }
    }
    $allowZip = "false"
    if ([bool]$script:NGConfig.TorBoxAllowZip) { $allowZip = "true" }
    $onlyCached = "false"
    if ([bool]$script:NGConfig.TorBoxAddOnlyIfCached) { $onlyCached = "true" }
    $form = @{
        magnet = $Magnet
        name = $Title
        seed = [string](ConvertTo-IntOrZero $script:NGConfig.TorBoxSeed)
        allow_zip = $allowZip
        add_only_if_cached = $onlyCached
    }
    $create = Invoke-ApiForm "https://api.torbox.app/v1/api/torrents/createtorrent" $headers $form "TorBox createtorrent"
    if (-not $create.ok) {
        return [pscustomobject][ordered]@{ ok = $false; service = "TorBox"; detail = ("createtorrent failed (" + $create.status + "): " + $create.error) }
    }
    $detail = "created"
    $dataObj = Get-Prop $create.data "data" $null
    if ($null -ne $dataObj) {
        $tid = [string](Get-Prop $dataObj "torrent_id" "")
        if ([string]::IsNullOrWhiteSpace($tid)) { $tid = [string](Get-Prop $dataObj "id" "") }
        if (-not [string]::IsNullOrWhiteSpace($tid)) { $detail = "created, torrent id " + $tid }
    }
    return [pscustomobject][ordered]@{ ok = $true; service = "TorBox"; detail = $detail }
}


function Invoke-GenericDebridGrab {
    param([string]$Id, [string]$Magnet, [string]$Title, [string]$Hash)
    $label = $Id
    foreach ($def in @(Get-DebridServiceDefs)) { if ($def.id -eq $Id) { $label = $def.label } }
    $key = Get-DebridKey $Id
    if (Test-PlaceholderKey $key) {
        return [pscustomobject][ordered]@{ ok = $false; service = $label; detail = ("no " + $label + " key configured") }
    }
    $bearer = @{ "Authorization" = "Bearer " + $key }
    $resp = $null
    # Official APIs (checked Dec 2026):
    # AllDebrid docs.alldebrid.com, Premiumize premiumize.me/api,
    # Offcloud offcloud.com/api, Debrid-Link API v2, put.io devs.put.io.
    if ($Id -eq "AllDebrid") {
        $resp = Invoke-ApiForm "https://api.alldebrid.com/v4/magnet/upload" $bearer @{ "magnets[]" = $Magnet } "AllDebrid magnet/upload"
    } elseif ($Id -eq "Premiumize") {
        $resp = Invoke-ApiForm "https://www.premiumize.me/api/transfer/create" $bearer @{ src = $Magnet } "Premiumize transfer/create"
    } elseif ($Id -eq "Offcloud") {
        $url = "https://offcloud.com/api/cloud?key=" + [uri]::EscapeDataString($key)
        $resp = Invoke-ApiForm $url @{} @{ url = $Magnet } "Offcloud cloud"
    } elseif ($Id -eq "DebridLink") {
        $resp = Invoke-ApiForm "https://debrid-link.com/api/v2/seedbox/add" $bearer @{ url = $Magnet } "Debrid-Link seedbox/add"
    } elseif ($Id -eq "PutIo") {
        $resp = Invoke-ApiForm "https://api.put.io/v2/transfers/add" $bearer @{ url = $Magnet; save_parent_id = "0" } "put.io transfers/add"
    } else {
        return [pscustomobject][ordered]@{ ok = $false; service = $label; detail = "unknown debrid service" }
    }
    if (-not $resp.ok) {
        return [pscustomobject][ordered]@{ ok = $false; service = $label; detail = ("add failed (" + $resp.status + "): " + $resp.error) }
    }
    # Some APIs answer HTTP 200 with an error payload.
    $data = $resp.data
    $errText = ""
    if ($null -ne $data -and $data -isnot [string]) {
        $statusVal = [string](Get-Prop $data "status" "")
        $successVal = Get-Prop $data "success" $null
        if ($statusVal -eq "error" -or $successVal -eq $false) {
            $errText = [string](Get-Prop $data "error" "")
            if ([string]::IsNullOrWhiteSpace($errText)) { $errText = [string](Get-Prop $data "message" "") }
            if ([string]::IsNullOrWhiteSpace($errText)) { $errText = [string](Get-Prop $data "error_message" "") }
        }
        $notAvail = Get-Prop $data "not_available" $null
        if ($null -ne $notAvail -and [string]$notAvail -ne "" -and [string]$notAvail -ne "False") {
            $errText = "not_available: " + [string]$notAvail
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($errText)) {
        return [pscustomobject][ordered]@{ ok = $false; service = $label; detail = (Protect-Text ("add refused: " + $errText)) }
    }
    return [pscustomobject][ordered]@{ ok = $true; service = $label; detail = "added" }
}
function Invoke-DebridGrab {
    param([string]$Id, [string]$Magnet, [string]$Title, [string]$Hash)
    if ($Id -eq "RD") { return (Invoke-RealDebridGrab $Magnet $Title) }
    if ($Id -eq "TorBox") { return (Invoke-TorBoxGrab $Magnet $Title $Hash) }
    return (Invoke-GenericDebridGrab $Id $Magnet $Title $Hash)
}

# ---------------- TMDB metadata (poster picker) ----------------
# Server-side only: the TMDB key lives in novagrab-config.ps1 and is
# never sent to the UI or written to logs. Search/details responses are
# cached in memory; calls are throttled and HTTP 429 backs off once.
function Test-TmdbConfigured {
    return (-not (Test-PlaceholderKey ([string](Get-Prop $script:NGConfig "TmdbApiKey" ""))))
}

function ConvertTo-PosterUrl {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return "" }
    $v = $Value.Trim()
    if ($v -match "^https://image\.tmdb\.org/t/p/(w92|w185|w342|w500)/[A-Za-z0-9._\-]+$") { return $v }
    return ""
}

function Invoke-TmdbHttp {
    param([string]$Path, [hashtable]$Query)
    if (-not (Test-TmdbConfigured)) {
        return [pscustomobject][ordered]@{ ok = $false; status = 0; data = $null
            error = "No TMDB API key set - add TmdbApiKey to novagrab-config.ps1 and restart Novarr, or type the title manually." }
    }
    $cacheKey = $Path
    foreach ($k in @($Query.Keys | Sort-Object)) { $cacheKey = $cacheKey + "|" + $k + "=" + [string]$Query[$k] }
    if ($script:TmdbCache.ContainsKey($cacheKey)) {
        $hit = $script:TmdbCache[$cacheKey]
        if (((Get-Date) - $hit.at).TotalMinutes -lt 30) {
            return [pscustomobject][ordered]@{ ok = $true; status = 200; data = $hit.data; error = "" }
        }
        $script:TmdbCache.Remove($cacheKey)
    }
    # Throttle: at most one TMDB call every 300 ms from this server.
    if ($null -ne $script:LastTmdbCall) {
        $elapsedMs = ((Get-Date) - $script:LastTmdbCall).TotalMilliseconds
        if ($elapsedMs -lt 300) { Start-Sleep -Milliseconds ([int](300 - $elapsedMs)) }
    }
    $parts = @("api_key=" + [uri]::EscapeDataString([string](Get-Prop $script:NGConfig "TmdbApiKey" "")))
    foreach ($k in @($Query.Keys | Sort-Object)) {
        $parts += ($k + "=" + [uri]::EscapeDataString([string]$Query[$k]))
    }
    $url = "https://api.themoviedb.org/3" + $Path + "?" + ($parts -join "&")
    $attempt = 0
    while ($true) {
        $script:LastTmdbCall = Get-Date
        try {
            $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 20 -Headers @{ "User-Agent" = "Novarr/1.6.3" }
            $data = ([string]$resp.Content) | ConvertFrom-Json
            $script:TmdbCache[$cacheKey] = [pscustomobject]@{ at = (Get-Date); data = $data }
            if ($script:TmdbCache.Count -gt 200) { $script:TmdbCache.Clear() }
            return [pscustomobject][ordered]@{ ok = $true; status = [int]$resp.StatusCode; data = $data; error = "" }
        } catch {
            $status = 0
            try { $status = [int]$_.Exception.Response.StatusCode } catch { $status = 0 }
            if ($status -eq 429 -and $attempt -lt 1) {
                $wait = 2
                try {
                    $retryAfter = $_.Exception.Response.Headers["Retry-After"]
                    if (-not [string]::IsNullOrWhiteSpace([string]$retryAfter)) {
                        $wait = [Math]::Min(10, [Math]::Max(1, (ConvertTo-IntOrZero $retryAfter)))
                    }
                } catch { }
                Write-NGLog ("TMDB (api.themoviedb.org) rate limited (429); backing off " + $wait + "s")
                Start-Sleep -Seconds $wait
                $attempt++
                continue
            }
            $detail = "TMDB (api.themoviedb.org) request failed"
            if ($status -gt 0) { $detail = $detail + " with HTTP " + $status }
            if ($status -eq 401 -or $status -eq 403) {
                $detail = $detail + " - check TmdbApiKey in novagrab-config.ps1"
            } elseif ($status -eq 404) {
                $detail = $detail + " - title not found on TMDB"
            } elseif ($status -eq 429) {
                $detail = $detail + " - rate limited, try again in a moment"
            }
            return [pscustomobject][ordered]@{ ok = $false; status = $status; data = $null; error = (Protect-Text $detail) }
        }
    }
}

function ConvertFrom-TmdbSearchResults {
    param($Data, [string]$WantType)
    $out = @()
    foreach ($item in @(Get-Prop $Data "results" @())) {
        if ($null -eq $item) { continue }
        $media = [string](Get-Prop $item "media_type" "")
        $type = ""
        if ($media -eq "movie") { $type = "movie" }
        elseif ($media -eq "tv") { $type = "show" }
        elseif (-not [string]::IsNullOrWhiteSpace($media)) { continue }
        elseif ($WantType -eq "movie" -or $WantType -eq "show") { $type = $WantType }
        else { continue }
        if (($WantType -eq "movie" -or $WantType -eq "show") -and $type -ne $WantType) { continue }
        $title = [string](Get-Prop $item "title" "")
        if ([string]::IsNullOrWhiteSpace($title)) { $title = [string](Get-Prop $item "name" "") }
        if ([string]::IsNullOrWhiteSpace($title)) { continue }
        $dateText = [string](Get-Prop $item "release_date" "")
        if ([string]::IsNullOrWhiteSpace($dateText)) { $dateText = [string](Get-Prop $item "first_air_date" "") }
        $year = 0
        if ($dateText -match "^(\d{4})") { $year = ConvertTo-IntOrZero $Matches[1] }
        $posterPath = [string](Get-Prop $item "poster_path" "")
        $poster92 = ""; $poster185 = ""
        if ($posterPath -match "^/[A-Za-z0-9._\-]+$") {
            $poster92 = "https://image.tmdb.org/t/p/w92" + $posterPath
            $poster185 = "https://image.tmdb.org/t/p/w185" + $posterPath
        }
        $overview = ([string](Get-Prop $item "overview" "")).Trim()
        if ($overview.Length -gt 180) { $overview = $overview.Substring(0, 177).TrimEnd() + "..." }
        $out += [pscustomobject][ordered]@{
            title = $title.Trim(); year = $year; type = $type
            releaseDate = (ConvertTo-ReleaseDateText $dateText)
            tmdbId = [string](ConvertTo-IntOrZero (Get-Prop $item "id" 0))
            posterUrl = $poster92; posterUrlLarge = $poster185
            overview = $overview
            popularity = ConvertTo-DoubleOrZero (Get-Prop $item "popularity" 0)
            voteAverage = ConvertTo-DoubleOrZero (Get-Prop $item "vote_average" 0)
        }
    }
    $sorted = @($out | Sort-Object -Property popularity -Descending | Select-Object -First 10)
    return ,@($sorted)
}

function Invoke-TmdbSearch {
    param([string]$QueryText, [string]$WantType)
    $q = ([string]$QueryText).Trim()
    if ($q.Length -lt 2) {
        return [pscustomobject][ordered]@{ ok = $true; configured = (Test-TmdbConfigured); results = @(); error = "" }
    }
    if (-not (Test-TmdbConfigured)) {
        return [pscustomobject][ordered]@{ ok = $false; configured = $false; results = @()
            error = "Poster search is off - add TmdbApiKey to novagrab-config.ps1 and restart Novarr. Manual entry still works." }
    }
    $path = "/search/multi"
    if ($WantType -eq "movie") { $path = "/search/movie" }
    elseif ($WantType -eq "show") { $path = "/search/tv" }
    $resp = Invoke-TmdbHttp $path @{ query = $q; include_adult = "false"; page = "1" }
    if (-not $resp.ok) {
        return [pscustomobject][ordered]@{ ok = $false; configured = $true; results = @(); error = $resp.error }
    }
    $results = ConvertFrom-TmdbSearchResults $resp.data $WantType
    return [pscustomobject][ordered]@{ ok = $true; configured = $true; results = @($results); error = "" }
}

function Invoke-TmdbDetails {
    param([string]$TmdbId, [string]$WantType)
    $id = ConvertTo-NumericId $TmdbId
    if ([string]::IsNullOrWhiteSpace($id)) {
        return [pscustomobject][ordered]@{ ok = $false; imdbId = ""; tvdbId = ""; releaseDate = ""; error = "No TMDB ID to look up" }
    }
    $kind = "movie"
    if ($WantType -eq "show") { $kind = "tv" }
    $resp = Invoke-TmdbHttp ("/" + $kind + "/" + $id + "/external_ids") @{}
    if (-not $resp.ok) {
        return [pscustomobject][ordered]@{ ok = $false; imdbId = ""; tvdbId = ""; releaseDate = ""; error = $resp.error }
    }
    $tvdb = ""
    if ($kind -eq "tv") { $tvdb = ConvertTo-NumericId ([string](Get-Prop $resp.data "tvdb_id" "")) }
    $releaseDate = ""
    $main = Invoke-TmdbHttp ("/" + $kind + "/" + $id) @{}
    if ($main.ok) {
        $dateText = [string](Get-Prop $main.data "release_date" "")
        if ([string]::IsNullOrWhiteSpace($dateText)) { $dateText = [string](Get-Prop $main.data "first_air_date" "") }
        $releaseDate = ConvertTo-ReleaseDateText $dateText
    }
    return [pscustomobject][ordered]@{
        ok = $true
        imdbId = (ConvertTo-ImdbId ([string](Get-Prop $resp.data "imdb_id" "")))
        tvdbId = $tvdb
        releaseDate = $releaseDate
        error = ""
    }
}

# ---------------- wanted / profile records ----------------
function Normalize-Wanted {
    param($InputObj)
    $type = [string](Get-Prop $InputObj "type" "movie")
    if (@("movie","show") -notcontains $type) { $type = "movie" }
    $scope = [string](Get-Prop $InputObj "scope" "")
    if (@("movie","all","season","episode","seasonPack") -notcontains $scope) {
        if ($type -eq "movie") { $scope = "movie" } else { $scope = "all" }
    }
    $id = [string](Get-Prop $InputObj "id" "")
    if ([string]::IsNullOrWhiteSpace($id)) { $id = New-NGId }
    $enabledRaw = Get-Prop $InputObj "enabled" $true
    return [pscustomobject][ordered]@{
        id = $id
        title = ([string](Get-Prop $InputObj "title" "")).Trim()
        year = ConvertTo-IntOrZero (Get-Prop $InputObj "year" 0)
        type = $type; scope = $scope
        season = ConvertTo-IntOrZero (Get-Prop $InputObj "season" 0)
        episode = ConvertTo-IntOrZero (Get-Prop $InputObj "episode" 0)
        imdbId = ConvertTo-ImdbId ([string](Get-Prop $InputObj "imdbId" ""))
        tmdbId = ConvertTo-NumericId ([string](Get-Prop $InputObj "tmdbId" ""))
        tvdbId = ConvertTo-NumericId ([string](Get-Prop $InputObj "tvdbId" ""))
        posterUrl = ConvertTo-PosterUrl ([string](Get-Prop $InputObj "posterUrl" ""))
        profileId = [string](Get-Prop $InputObj "profileId" "")
        enabled = [bool]$enabledRaw
        releaseDate = ConvertTo-ReleaseDateText ([string](Get-Prop $InputObj "releaseDate" ""))
        releaseDateOverride = [bool](Get-Prop $InputObj "releaseDateOverride" $false)
        releaseDateCheckedAt = [string](Get-Prop $InputObj "releaseDateCheckedAt" "")
        manualTotalEpisodes = ConvertTo-IntOrZero (Get-Prop $InputObj "manualTotalEpisodes" 0)
        totalEpisodes = ConvertTo-IntOrZero (Get-Prop $InputObj "totalEpisodes" 0)
        totalCheckedAt = [string](Get-Prop $InputObj "totalCheckedAt" "")
        addedAt = [string](Get-Prop $InputObj "addedAt" "")
    }
}

function Get-ProfileById {
    param([string]$Id)
    foreach ($p in @($script:State.profiles)) {
        if ([string](Get-Prop $p "id" "") -eq $Id) { return $p }
    }
    if (@($script:State.profiles).Count -gt 0) { return @($script:State.profiles)[0] }
    return (New-DefaultState).profiles[0]
}

function Save-WantedReleaseDate {
    param([string]$Id, [string]$ReleaseDate, [string]$CheckedAt)
    if ($null -eq $script:State) { return }
    foreach ($stored in @($script:State.wanted)) {
        if ([string](Get-Prop $stored "id" "") -eq $Id) {
            if (-not [string]::IsNullOrWhiteSpace($ReleaseDate)) {
                $stored | Add-Member -NotePropertyName "releaseDate" -NotePropertyValue $ReleaseDate -Force
            }
            $stored | Add-Member -NotePropertyName "releaseDateCheckedAt" -NotePropertyValue $CheckedAt -Force
        }
    }
}

function Get-ReleaseGateDecision {
    # Unreleased movies are never searched or grabbed: anything
    # claiming to be a 1080p WEB copy before release day is a fake,
    # a trailer, or a short clip. Date comes from the wanted record
    # (poster picker) or a TMDB lookup by TMDB ID, cached on the
    # record. Unknown date + future year also waits. Override per
    # wanted item (releaseDateOverride) or per profile
    # (allowEarlyReleases); ReleaseDateGraceDays opens the gate a
    # few days early when set in config.
    param($Wanted, $Profile, $Now = $null)
    $decision = [pscustomobject][ordered]@{
        blocked = $false; reason = ""; releaseDate = ""; source = ""
    }
    if ([string](Get-Prop $Wanted "type" "movie") -ne "movie") { return $decision }
    if ([bool](Get-Prop $Wanted "releaseDateOverride" $false)) {
        $decision.reason = "release-date gate overridden on this wanted item"
        return $decision
    }
    if ([bool](Get-Prop $Profile "allowEarlyReleases" $false)) {
        $decision.reason = "release-date gate overridden by profile"
        return $decision
    }
    $nowDt = Get-Date
    if ($null -ne $Now) { $nowDt = $Now }
    $dateText = ConvertTo-ReleaseDateText ([string](Get-Prop $Wanted "releaseDate" ""))
    if (-not [string]::IsNullOrWhiteSpace($dateText)) { $decision.source = "wanted record" }
    if ([string]::IsNullOrWhiteSpace($dateText)) {
        $tmdbId = ConvertTo-NumericId ([string](Get-Prop $Wanted "tmdbId" ""))
        $checkedAt = [string](Get-Prop $Wanted "releaseDateCheckedAt" "")
        $stale = $true
        if (-not [string]::IsNullOrWhiteSpace($checkedAt)) {
            try { $stale = (($nowDt - [datetime]$checkedAt).TotalDays -gt 7) } catch { $stale = $true }
        }
        if (-not [string]::IsNullOrWhiteSpace($tmdbId) -and $stale -and (Test-TmdbConfigured)) {
            $resp = Invoke-TmdbHttp ("/movie/" + $tmdbId) @{}
            if ($resp.ok) {
                $dateText = ConvertTo-ReleaseDateText ([string](Get-Prop $resp.data "release_date" ""))
                if (-not [string]::IsNullOrWhiteSpace($dateText)) { $decision.source = "TMDB" }
                Save-WantedReleaseDate ([string](Get-Prop $Wanted "id" "")) $dateText (Get-NowIso)
                $Wanted | Add-Member -NotePropertyName "releaseDate" -NotePropertyValue $dateText -Force
                $Wanted | Add-Member -NotePropertyName "releaseDateCheckedAt" -NotePropertyValue (Get-NowIso) -Force
            }
        }
    }
    $decision.releaseDate = $dateText
    if (-not [string]::IsNullOrWhiteSpace($dateText)) {
        $releaseDt = [datetime]::ParseExact($dateText, "yyyy-MM-dd",
            [System.Globalization.CultureInfo]::InvariantCulture)
        $grace = Get-ReleaseDateGraceDays
        $gateDt = $releaseDt.AddDays(-$grace)
        if ($nowDt.Date -lt $gateDt.Date) {
            $decision.blocked = $true
            $decision.reason = "not released yet (release date " + $dateText +
                ", source: " + $decision.source + ") - skipped, Novarr will search from " +
                $gateDt.ToString("yyyy-MM-dd") + ". Anything claiming to be this movie before then is fake/short. Tick Allow early on the wanted item or profile to override."
            return $decision
        }
        $decision.reason = "released " + $dateText
        return $decision
    }
    $wantYear = ConvertTo-IntOrZero (Get-Prop $Wanted "year" 0)
    if ($wantYear -gt $nowDt.Year) {
        $decision.blocked = $true
        $decision.reason = "release year " + $wantYear + " is in the future and no exact TMDB release date is known - waiting instead of grabbing a fake. Add the TMDB ID/date or tick Allow early to override."
        return $decision
    }
    $decision.reason = "no release date known; size/trailer checks still apply"
    return $decision
}

function Test-Blocklisted {
    param([string]$Hash, [string]$Title)
    $normTitle = ConvertTo-NormalizedTitle $Title
    foreach ($b in @($script:State.blocklist)) {
        $bh = ([string](Get-Prop $b "hash" "")).ToLowerInvariant()
        if (-not [string]::IsNullOrWhiteSpace($bh) -and -not [string]::IsNullOrWhiteSpace($Hash) -and $bh -eq $Hash.ToLowerInvariant()) { return $true }
        $bt = ConvertTo-NormalizedTitle ([string](Get-Prop $b "title" ""))
        if (-not [string]::IsNullOrWhiteSpace($bt) -and $bt -eq $normTitle) { return $true }
    }
    return $false
}

function Get-GrabDedupeDecision {
    # History/queue dedupe, with the re-grab-if-missing exception:
    # if the wanted title/episode is confirmed missing from the
    # library and re-grab is on, a previously grabbed hash may be
    # grabbed again - but only once per cooldown window, so a grab
    # that has not landed in the library yet cannot loop hourly.
    # A queued (in-flight) hash always blocks. The blocklist is
    # checked separately in the monitor and always wins.
    param([string]$Hash, [bool]$Missing = $false, $Now = $null)
    $decision = [pscustomobject][ordered]@{
        blocked = $false; regrab = $false; reason = ""
    }
    if ([string]::IsNullOrWhiteSpace($Hash)) { return $decision }
    $hashLower = $Hash.ToLowerInvariant()
    $lastGrabAt = $null
    foreach ($q in @($script:State.queue)) {
        if (([string](Get-Prop $q "hash" "")).ToLowerInvariant() -ne $hashLower) { continue }
        $st = [string](Get-Prop $q "status" "")
        if ($st -eq "queued") {
            $decision.blocked = $true
            $decision.reason = "already queued hash skipped"
            return $decision
        }
        if ($st -eq "grabbed") {
            $at = [string](Get-Prop $q "at" "")
            if ($null -eq $lastGrabAt -or $at -gt $lastGrabAt) { $lastGrabAt = $at }
        }
    }
    foreach ($h in @($script:State.history)) {
        if (([string](Get-Prop $h "hash" "")).ToLowerInvariant() -ne $hashLower) { continue }
        if ([string](Get-Prop $h "status" "") -eq "grabbed") {
            $at = [string](Get-Prop $h "at" "")
            if ($null -eq $lastGrabAt -or $at -gt $lastGrabAt) { $lastGrabAt = $at }
        }
    }
    if ($null -eq $lastGrabAt) { return $decision }
    if (-not $Missing -or -not (Test-RegrabIfMissing)) {
        $decision.blocked = $true
        $decision.reason = "already grabbed/queued hash skipped"
        return $decision
    }
    $cooldown = Get-RegrabCooldownHours
    $nowDt = Get-Date
    if ($null -ne $Now) { $nowDt = $Now }
    $lastDt = $null
    try { $lastDt = [datetime]::Parse($lastGrabAt) } catch { $lastDt = $null }
    if ($null -eq $lastDt) {
        $decision.blocked = $true
        $decision.reason = "already grabbed hash skipped (previous grab time unknown, re-grab cooldown cannot be checked)"
        return $decision
    }
    $ageHours = ($nowDt - $lastDt).TotalHours
    if ($ageHours -lt $cooldown) {
        $decision.blocked = $true
        $decision.reason = "missing from library, but this hash was grabbed " + [math]::Round($ageHours, 1) + "h ago - re-grab cooldown is " + $cooldown + "h, skipped for now"
        return $decision
    }
    $decision.regrab = $true
    $decision.reason = "re-grab allowed: missing from library and previous grab was " + [math]::Round($ageHours, 1) + "h ago (cooldown " + $cooldown + "h)"
    return $decision
}

function Test-AlreadyGrabbedHash {
    param([string]$Hash)
    return [bool](Get-GrabDedupeDecision $Hash $false).blocked
}

function Get-GrabbedTitleDecision {
    # Same wanted title/episode already grabbed under a DIFFERENT
    # hash: block while the library has not caught up, so hourly
    # runs cannot queue copy after copy of an episode that is
    # already downloaded but not yet scanned into Nova. Re-grab
    # rules mirror the hash dedupe: confirmed missing + cooldown.
    param($Wanted, [int]$Season, [int]$Episode, [bool]$Missing = $false)
    $decision = [pscustomobject][ordered]@{ blocked = $false; regrab = $false; reason = "" }
    $wantKey = ConvertTo-LibraryTitleKey ([string](Get-Prop $Wanted "title" ""))
    if ($wantKey.Length -eq 0) { return $decision }
    $lastGrabAt = $null
    $entries = @()
    foreach ($q in @($script:State.queue)) {
        if ([string](Get-Prop $q "status" "") -ne "grabbed") { continue }
        $entries += [pscustomobject]@{ title = [string](Get-Prop $q "title" ""); wantedTitle = [string](Get-Prop $q "wantedTitle" ""); at = [string](Get-Prop $q "at" "") }
    }
    foreach ($h in @($script:State.history)) {
        if ([string](Get-Prop $h "status" "") -ne "grabbed") { continue }
        $entries += [pscustomobject]@{ title = [string](Get-Prop $h "title" ""); wantedTitle = ""; at = [string](Get-Prop $h "at" "") }
    }
    foreach ($e in $entries) {
        $titleOk = $false
        foreach ($text in @($e.wantedTitle, $e.title)) {
            if ([string]::IsNullOrWhiteSpace($text)) { continue }
            if (Test-LibraryTitleMatch $wantKey (ConvertTo-LibraryTitleKey $text)) { $titleOk = $true; break }
        }
        if (-not $titleOk) { continue }
        if ($Season -gt 0 -and $Episode -gt 0) {
            $keys = Get-CandidateEpisodeKeys $e.title
            if (-not $keys.ContainsKey("$Season" + "x" + "$Episode")) { continue }
        }
        if ($null -eq $lastGrabAt -or $e.at -gt $lastGrabAt) { $lastGrabAt = $e.at }
    }
    if ($null -eq $lastGrabAt) { return $decision }
    $what = [string](Get-Prop $Wanted "title" "")
    if ($Season -gt 0 -and $Episode -gt 0) { $what = $what + " S" + $Season + "E" + $Episode }
    if (-not $Missing -or -not (Test-RegrabIfMissing)) {
        $decision.blocked = $true
        $decision.reason = "already grabbed " + $what + " (different copy) - waiting for it to appear in the library"
        return $decision
    }
    $cooldown = Get-RegrabCooldownHours
    $lastDt = $null
    try { $lastDt = [datetime]::Parse($lastGrabAt) } catch { $lastDt = $null }
    if ($null -eq $lastDt) {
        $decision.blocked = $true
        $decision.reason = "already grabbed " + $what + " (previous grab time unknown, re-grab cooldown cannot be checked)"
        return $decision
    }
    $ageHours = ((Get-Date) - $lastDt).TotalHours
    if ($ageHours -lt $cooldown) {
        $decision.blocked = $true
        $decision.reason = "missing from library, but " + $what + " was grabbed " + [math]::Round($ageHours, 1) + "h ago - re-grab cooldown is " + $cooldown + "h, skipped for now"
        return $decision
    }
    $decision.regrab = $true
    $decision.reason = "re-grab allowed: " + $what + " missing from library and previous grab was " + [math]::Round($ageHours, 1) + "h ago (cooldown " + $cooldown + "h)"
    return $decision
}

# ---------------- monitor ----------------
function Invoke-Monitor {
    param([string]$Source = "manual")
    $dry = Test-DryRun
    $summary = [pscustomobject][ordered]@{
        at = Get-NowIso; source = $Source; dryRun = $dry
        wantedChecked = 0; candidatesSeen = 0; accepted = 0
        dryRunWouldGrab = 0; grabbed = 0; skippedHave = 0
        skippedBlocklistOrDupe = 0; regrabAllowed = 0; errors = 0; notes = @()
        skippedUnreleased = 0; skippedExistingEpisode = 0
    }
    $notes = New-Object System.Collections.ArrayList
    if (-not $script:InstanceMutexHeld) {
        [void]$notes.Add("Another Novarr is already running - this copy will not search or grab anything.")
        $summary.notes = $notes.ToArray()
        Write-NGLog "Monitor skipped: this copy does not hold the single-instance lock, so it will not search or grab."
        return $summary
    }
    if (Test-SetupNeeded) {
        [void]$notes.Add("Setup not finished - open Novarr in your browser and complete the first-run wizard (keys + login). Nothing was searched or grabbed.")
        $summary.notes = $notes.ToArray()
        Write-NGLog "Monitor skipped: first-run setup not finished"
        return $summary
    }
    $libraryLoad = Get-LibraryLoadResult
    $library = @($libraryLoad.items)
    $requireLibrary = [bool](Get-Prop $script:NGConfig "RequireLibraryForGrabs" $true)
    if ($libraryLoad.configured -and -not $libraryLoad.ok -and $requireLibrary) {
        [void]$notes.Add("Library check unavailable (" + $libraryLoad.detail + ") - monitor skipped all grabs so existing titles/episodes are not grabbed again. Fix the library file/path, then Monitor Now.")
        $summary.notes = $notes.ToArray()
        Write-NGLog ("Monitor fail-safe stop: " + $libraryLoad.detail)
        return $summary
    }
    if (-not $libraryLoad.configured) {
        [void]$notes.Add("Warning: no library file configured (NovaLibraryJsonPath), so Novarr cannot tell what you already have - duplicates are possible.")
    }
    $providers = @()
    if ($null -ne $script:NGConfig.Providers) { $providers = @($script:NGConfig.Providers) }
    $enabledProviders = @($providers | Where-Object { [bool](Get-Prop $_ "Enabled" $false) })
    $placeholderProviders = @($enabledProviders | Where-Object { Test-ProviderKeyPlaceholder $_ })
    foreach ($pp in $placeholderProviders) {
        [void]$notes.Add("Provider " + [string](Get-Prop $pp "Name" "provider") + " is enabled but its ApiKey is still the placeholder in novagrab-config.ps1 - skipped, nothing searched or grabbed. Put the real key in locally and restart Novarr.")
    }
    if ($placeholderProviders.Count -gt 0) {
        $enabledProviders = @($enabledProviders | Where-Object { -not (Test-ProviderKeyPlaceholder $_) })
    }
    if ($enabledProviders.Count -eq 0 -and $placeholderProviders.Count -eq 0) {
        [void]$notes.Add("No providers enabled in novagrab-config.ps1 - nothing to search. Enable a Torznab/Newznab/JSON provider there (dmm-sponsor defaults to Enabled = $true in the example config), or use Score Test to paste a magnet manually.")
    }
    Write-NGLog ("Monitor (" + $Source + ") start, dryRun=" + $dry + ", providers=" + $enabledProviders.Count + ", " + $libraryLoad.detail)

    foreach ($wantedRaw in @($script:State.wanted)) {
        $wanted = Normalize-Wanted $wantedRaw
        if (-not $wanted.enabled) { continue }
        if ([string]::IsNullOrWhiteSpace($wanted.title)) { continue }
        $summary.wantedChecked++
        $profile = Normalize-Profile (Get-ProfileById $wanted.profileId)

        $have = Test-AlreadyHave $wanted $profile $library
        if ($have.have -and -not $have.upgrade) {
            $summary.skippedHave++
            [void]$notes.Add($wanted.title + ": " + $have.detail + " - skipped")
            continue
        }
        if ($have.upgrade) { [void]$notes.Add($wanted.title + ": " + $have.detail) }

        $gate = Get-ReleaseGateDecision $wanted $profile
        if ($gate.blocked) {
            $summary.skippedUnreleased++
            [void]$notes.Add($wanted.title + ": " + $gate.reason)
            $recentGateNote = $false
            foreach ($h in @($script:State.history)) {
                if ([string](Get-Prop $h "status" "") -eq "skipped-unreleased" -and
                    [string](Get-Prop $h "title" "") -eq $wanted.title) {
                    try {
                        if (((Get-Date) - [datetime](Get-Prop $h "at" "")).TotalHours -lt 24) { $recentGateNote = $true }
                    } catch { }
                    break
                }
            }
            if (-not $recentGateNote) {
                [void](Add-History "skipped-unreleased" $wanted.title "" $gate.reason 0)
            }
            continue
        }

        $allCandidates = @()
        foreach ($provider in $enabledProviders) {
            $fetched = Invoke-ProviderFetch $provider $wanted
            $allCandidates = @($allCandidates) + @($fetched)
        }
        $summary.candidatesSeen += $allCandidates.Count
        if ($allCandidates.Count -eq 0) {
            [void]$notes.Add($wanted.title + ": no candidates returned")
            continue
        }

        $scored = @()
        foreach ($cand in $allCandidates) {
            $s = Score-Candidate $cand $profile $wanted
            # Carry the magnet through for a possible grab; never log it.
            $s | Add-Member -NotePropertyName "magnet" -NotePropertyValue ([string](Get-Prop $cand "magnet" "")) -Force
            $s | Add-Member -NotePropertyName "provider" -NotePropertyValue ([string](Get-Prop $cand "provider" "")) -Force
            $s | Add-Member -NotePropertyName "downloadUrl" -NotePropertyValue ([string](Get-Prop $cand "downloadUrl" "")) -Force
            $grabbable = Get-Prop $cand "grabbable" $null
            if ($null -eq $grabbable) {
                $grabbable = (-not [string]::IsNullOrWhiteSpace($s.magnet) -or -not [string]::IsNullOrWhiteSpace($s.hash))
            }
            $s | Add-Member -NotePropertyName "grabbable" -NotePropertyValue ([bool]$grabbable) -Force
            $scored += $s
        }
        $ranked = @($scored | Sort-Object -Property score -Descending)
        $summary.accepted += @($ranked | Where-Object { $_.accepted }).Count
        $picked = $null
        foreach ($s in $ranked) {
            if (-not $s.accepted) { continue }
            if (Test-Blocklisted $s.hash $s.title) {
                $summary.skippedBlocklistOrDupe++
                [void]$notes.Add($wanted.title + ": blocklisted candidate skipped: " + $s.title)
                continue
            }
            if ($wanted.type -eq "show" -and $s.parsed.season -gt 0 -and $s.parsed.episode -gt 0) {
                $candKeys = Get-CandidateEpisodeKeys $s.title
                if ($candKeys.Count -eq 0) { $candKeys[([string]$s.parsed.season + "x" + [string]$s.parsed.episode)] = $true }
                $allHave = $true
                foreach ($ek in @($candKeys.Keys)) {
                    $parts = $ek -split "x"
                    if (-not (Test-LibraryHasEpisode $wanted $library ([int]$parts[0]) ([int]$parts[1]))) { $allHave = $false; break }
                }
                if ($allHave) {
                    $summary.skippedExistingEpisode++
                    [void]$notes.Add($wanted.title + ": already have " + (@($candKeys.Keys) -join ", ") + " in library, candidate skipped: " + $s.title)
                    continue
                }
            }
            if ($wanted.type -eq "show" -and $s.parsed.season -gt 0 -and $s.parsed.episode -le 0 -and
                (Test-LibraryHasSeason $wanted $library $s.parsed.season)) {
                $summary.skippedExistingEpisode++
                [void]$notes.Add($wanted.title + ": season pack skipped, season " + $s.parsed.season + " already in library: " + $s.title)
                continue
            }
            if (-not $s.grabbable) {
                [void]$notes.Add($wanted.title + ": candidate has no magnet/hash (for example a Newznab NZB link) so debrid cannot grab it; skipped: " + $s.title)
                continue
            }
            $candidateMissing = [bool](Get-Prop $have "missing" $false)
            if ($wanted.type -eq "show" -and $s.parsed.season -gt 0 -and $s.parsed.episode -gt 0) {
                # This episode is not in the library (checked above),
                # even when the show itself is - re-grab rules apply
                # per episode, not per show.
                $candidateMissing = $true
            }
            $titleDedupe = Get-GrabbedTitleDecision $wanted $s.parsed.season $s.parsed.episode $candidateMissing
            if ($titleDedupe.blocked) {
                $summary.skippedBlocklistOrDupe++
                [void]$notes.Add($wanted.title + ": " + $titleDedupe.reason + ": " + $s.title)
                continue
            }
            if ($titleDedupe.regrab) {
                $summary.regrabAllowed++
                [void]$notes.Add($wanted.title + ": " + $titleDedupe.reason + ": " + $s.title)
            }
            $dedupe = Get-GrabDedupeDecision $s.hash $candidateMissing
            if ($dedupe.blocked) {
                $summary.skippedBlocklistOrDupe++
                [void]$notes.Add($wanted.title + ": " + $dedupe.reason + ": " + $s.title)
                continue
            }
            if ($dedupe.regrab) {
                $summary.regrabAllowed++
                [void]$notes.Add($wanted.title + ": " + $dedupe.reason + ": " + $s.title)
                Write-NGLog ("Re-grab if missing: " + $wanted.title + " - " + $dedupe.reason + ": " + $s.title)
            }
            $picked = $s
            break
        }
        if ($null -eq $picked) {
            $example = ""
            foreach ($s in $ranked) {
                if (@($s.rejects).Count -gt 0) {
                    $example = "; for example rejected: " + $s.title + " - " + @($s.rejects)[0]
                    break
                }
            }
            [void]$notes.Add($wanted.title + ": no accepted candidate (" + $allCandidates.Count + " seen" + $example + ")")
            continue
        }

        $magnet = [string](Get-Prop $picked "magnet" "")
        if ([string]::IsNullOrWhiteSpace($magnet) -and -not [string]::IsNullOrWhiteSpace($picked.hash)) {
            $magnet = "magnet:?xt=urn:btih:" + $picked.hash
        }

        if ($dry) {
            $summary.dryRunWouldGrab++
            $queueEntry = [pscustomobject][ordered]@{
                id = New-NGId; at = Get-NowIso; status = "dry-run"
                wantedTitle = $wanted.title; title = $picked.title
                hash = $picked.hash; score = $picked.score
                reasons = @($picked.reasons); target = $profile.target
                detail = "DRY-RUN: would grab via " + (Get-TargetLabel @(Resolve-GrabTargets $profile)) + " (profile: " + $profile.target + "), no API called"
            }
            Add-QueueEntry $queueEntry
            [void](Add-History "dry-run" $picked.title $picked.hash $queueEntry.detail $picked.score)
            [void]$notes.Add($wanted.title + ": DRY-RUN would grab " + $picked.title + " (score " + $picked.score + ")")
            Write-NGLog ("DRY-RUN would grab: " + $picked.title + " score=" + $picked.score)
            continue
        }

        if ([string]::IsNullOrWhiteSpace($magnet)) {
            $summary.errors++
            [void](Add-History "error" $picked.title $picked.hash "Accepted candidate had no magnet or hash; cannot grab" $picked.score)
            [void]$notes.Add($wanted.title + ": accepted candidate has no magnet/hash")
            continue
        }

        $results = @()
        $resolvedTargets = @(Resolve-GrabTargets $profile)
        if ($resolvedTargets.Count -eq 0) {
            $results += [pscustomobject][ordered]@{ ok = $false; service = "Novarr"; detail = ("no configured debrid service matches profile target " + $profile.target + " - add a key in Settings") }
        }
        foreach ($targetId in $resolvedTargets) {
            $results += Invoke-DebridGrab $targetId $magnet $picked.title $picked.hash
        }
        $anyOk = $false
        $detailParts = @()
        foreach ($r in $results) {
            if ($r.ok) { $anyOk = $true }
            $detailParts += ($r.service + ": " + $r.detail)
        }
        $detail = $detailParts -join " | "
        $status = "error"
        if ($anyOk) { $status = "grabbed"; $summary.grabbed++ } else { $summary.errors++ }
        $queueEntry = [pscustomobject][ordered]@{
            id = New-NGId; at = Get-NowIso; status = $status
            wantedTitle = $wanted.title; title = $picked.title
            hash = $picked.hash; score = $picked.score
            reasons = @($picked.reasons); target = $profile.target
            detail = (Protect-Text $detail)
        }
        Add-QueueEntry $queueEntry
        [void](Add-History $status $picked.title $picked.hash $detail $picked.score)
        [void]$notes.Add($wanted.title + ": " + $status + " - " + $detail)
        Write-NGLog ("Grab " + $status + ": " + $picked.title + " - " + $detail)
    }

    [System.Threading.Monitor]::Enter($script:StateLock)
    try {
        if (@($script:State.queue).Count -gt 500) {
            $script:State.queue = @($script:State.queue | Select-Object -First 500)
        }
    } finally { [System.Threading.Monitor]::Exit($script:StateLock) }
    $summary.notes = $notes.ToArray()
    Save-State
    Write-NGLog ("Monitor done: checked=" + $summary.wantedChecked + " seen=" + $summary.candidatesSeen + " dryRunWouldGrab=" + $summary.dryRunWouldGrab + " grabbed=" + $summary.grabbed + " errors=" + $summary.errors)
    return $summary
}


# ---------------- first-run setup wizard + local login ----------------
# Keys entered in the wizard are stored ONLY in the local setup record
# inside novagrab-state.json on this PC, overlaid onto the config at
# startup. They are never sent back to the browser (masked last-4
# only), never logged (Protect-Text redacts them), and no key is
# embedded in this script. The login password is stored as a salted,
# iterated HMAC-SHA256 hash; sessions are random tokens in an
# HttpOnly cookie, kept in memory only.
function Get-SetupRecord {
    if ($null -eq $script:State) { return $null }
    return (Get-Prop (Get-Prop $script:State "settings" $null) "setup" $null)
}
function Get-AuthRecord {
    if ($null -eq $script:State) { return $null }
    return (Get-Prop (Get-Prop $script:State "settings" $null) "auth" $null)
}
function Test-AuthEnabled {
    $auth = Get-AuthRecord
    if ($null -eq $auth) { return $false }
    return ([bool](Get-Prop $auth "enabled" $false) -and
        -not [string]::IsNullOrWhiteSpace([string](Get-Prop $auth "hash" "")))
}
function Get-DmmProvider {
    if ($null -eq $script:NGConfig.Providers) { return $null }
    foreach ($prov in @($script:NGConfig.Providers)) {
        if (Test-IsDmmSponsorProvider $prov) { return $prov }
    }
    return $null
}
function Test-SetupNeeded {
    $anyDebrid = $false
    foreach ($def in @(Get-DebridServiceDefs)) {
        if (Test-DebridConfigured $def.id) { $anyDebrid = $true }
    }
    $dmmProv = Get-DmmProvider
    $dmm = $false
    if ($null -ne $dmmProv) {
        $dmm = -not (Test-PlaceholderKey ([string](Get-Prop $dmmProv "ApiKey" "")))
    }
    return (-not ($dmm -and $anyDebrid))
}
function Get-MaskedKey {
    param([string]$Key)
    if (Test-PlaceholderKey $Key) { return "" }
    $k = $Key.Trim()
    if ($k.Length -le 4) { return "********" }
    return ("********" + $k.Substring($k.Length - 4))
}
function Get-KeyStatus {
    $dmmProv = Get-DmmProvider
    $dmmKey = ""
    $dmmEnabled = $false
    if ($null -ne $dmmProv) {
        $dmmKey = [string](Get-Prop $dmmProv "ApiKey" "")
        $dmmEnabled = [bool](Get-Prop $dmmProv "Enabled" $false)
    }
    return [pscustomobject][ordered]@{
        realDebrid = [pscustomobject][ordered]@{ set = (-not (Test-PlaceholderKey ([string]$script:NGConfig.RealDebridApiKey))); masked = (Get-MaskedKey ([string]$script:NGConfig.RealDebridApiKey)) }
        torBox = [pscustomobject][ordered]@{ set = (-not (Test-PlaceholderKey ([string]$script:NGConfig.TorBoxApiKey))); masked = (Get-MaskedKey ([string]$script:NGConfig.TorBoxApiKey)) }
        allDebrid = [pscustomobject][ordered]@{ set = (Test-DebridConfigured "AllDebrid"); masked = (Get-MaskedKey (Get-DebridKey "AllDebrid")) }
        premiumize = [pscustomobject][ordered]@{ set = (Test-DebridConfigured "Premiumize"); masked = (Get-MaskedKey (Get-DebridKey "Premiumize")) }
        offcloud = [pscustomobject][ordered]@{ set = (Test-DebridConfigured "Offcloud"); masked = (Get-MaskedKey (Get-DebridKey "Offcloud")) }
        debridLink = [pscustomobject][ordered]@{ set = (Test-DebridConfigured "DebridLink"); masked = (Get-MaskedKey (Get-DebridKey "DebridLink")) }
        putIo = [pscustomobject][ordered]@{ set = (Test-DebridConfigured "PutIo"); masked = (Get-MaskedKey (Get-DebridKey "PutIo")) }
        dmm = [pscustomobject][ordered]@{ set = (-not (Test-PlaceholderKey $dmmKey)); masked = (Get-MaskedKey $dmmKey); enabled = $dmmEnabled }
        tmdb = [pscustomobject][ordered]@{ set = (Test-TmdbConfigured); masked = (Get-MaskedKey ([string](Get-Prop $script:NGConfig "TmdbApiKey" ""))) }
    }
}
function Set-ProviderField {
    param($Provider, [string]$Name, $Value)
    if ($Provider -is [hashtable]) { $Provider[$Name] = $Value; return }
    $Provider | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
}
function Apply-SetupOverlay {
    $setup = Get-SetupRecord
    if ($null -eq $setup) { return }
    $dmm = [string](Get-Prop $setup "dmmKey" "")
    $tmdb = [string](Get-Prop $setup "tmdbKey" "")
    foreach ($def in @(Get-DebridServiceDefs)) {
        $v = [string](Get-Prop $setup $def.setupKey "")
        if (-not (Test-PlaceholderKey $v)) { $script:NGConfig[$def.configKey] = $v }
    }
    if (-not (Test-PlaceholderKey $tmdb)) { $script:NGConfig.TmdbApiKey = $tmdb }
    if (-not (Test-PlaceholderKey $dmm)) {
        $prov = Get-DmmProvider
        if ($null -eq $prov) {
            $prov = @{
                Name = "dmm-sponsor"; Preset = "dmm-sponsor"; Type = "torznab"
                Enabled = $true
                BaseUrl = "https://debridmediamanager.com/api/torznab/rd/cached"
                ApiKey = $dmm
                MovieCategories = "2000,2030,2040,2045"
                TvCategories = "5000,5030,5040,5045"
                Limit = 100; CachedOnly = $true; CachedBonus = 20
                ValidateKeyOnTest = $true; SupportsTmdbId = $false
            }
            $existing = @()
            if ($null -ne $script:NGConfig.Providers) { $existing = @($script:NGConfig.Providers) }
            $script:NGConfig.Providers = @($prov) + @($existing)
        } else {
            Set-ProviderField $prov "ApiKey" $dmm
            Set-ProviderField $prov "Enabled" $true
        }
    }
}
function ConvertTo-HexString {
    param([byte[]]$Bytes)
    return ([System.BitConverter]::ToString($Bytes)).Replace("-", "").ToLowerInvariant()
}
function ConvertFrom-HexString {
    param([string]$Hex)
    $h = ([string]$Hex).Trim()
    if ($h.Length -eq 0 -or ($h.Length % 2) -ne 0) { return ,([byte[]]@()) }
    $bytes = New-Object byte[] ($h.Length / 2)
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        $bytes[$i] = [Convert]::ToByte($h.Substring($i * 2, 2), 16)
    }
    return ,$bytes
}
function Get-PasswordHash {
    param([string]$Password, [byte[]]$Salt, [int]$Iterations)
    if ($Iterations -lt 1) { $Iterations = 1 }
    $pwBytes = [System.Text.Encoding]::UTF8.GetBytes($Password)
    $hmac = New-Object System.Security.Cryptography.HMACSHA256
    $hmac.Key = $pwBytes
    $block = New-Object byte[] ($Salt.Length + 4)
    [Array]::Copy($Salt, 0, $block, 0, $Salt.Length)
    $block[$Salt.Length + 3] = [byte]1
    $u = $hmac.ComputeHash($block)
    $result = New-Object byte[] $u.Length
    [Array]::Copy($u, 0, $result, 0, $u.Length)
    for ($i = 1; $i -lt $Iterations; $i++) {
        $u = $hmac.ComputeHash($u)
        for ($j = 0; $j -lt $result.Length; $j++) {
            $result[$j] = [byte]($result[$j] -bxor $u[$j])
        }
    }
    $hmac.Dispose()
    return (ConvertTo-HexString $result)
}
function New-AuthRecord {
    param([string]$Password)
    $salt = New-Object byte[] 16
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($salt)
    $rng.Dispose()
    $iterations = 100000
    return [pscustomobject][ordered]@{
        enabled = $true
        salt = (ConvertTo-HexString $salt)
        hash = (Get-PasswordHash $Password $salt $iterations)
        iterations = $iterations
        createdAt = Get-NowIso
    }
}
function Test-Password {
    param([string]$Password)
    $auth = Get-AuthRecord
    if ($null -eq $auth) { return $false }
    $salt = ConvertFrom-HexString ([string](Get-Prop $auth "salt" ""))
    $iterations = ConvertTo-IntOrZero (Get-Prop $auth "iterations" 0)
    $expected = ([string](Get-Prop $auth "hash" "")).Trim().ToLowerInvariant()
    if ($salt.Length -eq 0 -or $iterations -lt 1 -or $expected.Length -eq 0) { return $false }
    $actual = Get-PasswordHash $Password $salt $iterations
    if ($actual.Length -ne $expected.Length) { return $false }
    $diff = 0
    for ($i = 0; $i -lt $actual.Length; $i++) {
        $diff = $diff -bor ([int][char]$actual[$i] -bxor [int][char]$expected[$i])
    }
    return ($diff -eq 0)
}
function New-SessionCookie {
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($bytes)
    $rng.Dispose()
    $token = [Convert]::ToBase64String($bytes).Replace("+", "-").Replace("/", "_").TrimEnd("=")
    $script:Sessions[$token] = (Get-Date).AddDays(7)
    return ("NovarrSession=" + $token + "; Path=/; HttpOnly; SameSite=Strict; Max-Age=604800")
}
function Test-Session {
    param($Context)
    $header = [string]$Context.Request.Headers["Cookie"]
    if ([string]::IsNullOrWhiteSpace($header)) { return $false }
    foreach ($part in ($header -split ";")) {
        $p = $part.Trim()
        if ($p.StartsWith("NovarrSession=")) {
            $token = $p.Substring("NovarrSession=".Length)
            if ($script:Sessions.ContainsKey($token)) {
                if ((Get-Date) -lt [datetime]$script:Sessions[$token]) { return $true }
                $script:Sessions.Remove($token)
            }
        }
    }
    return $false
}
function Remove-Session {
    param($Context)
    $header = [string]$Context.Request.Headers["Cookie"]
    foreach ($part in ($header -split ";")) {
        $p = $part.Trim()
        if ($p.StartsWith("NovarrSession=")) {
            $script:Sessions.Remove($p.Substring("NovarrSession=".Length))
        }
    }
}
function Test-CleanKey {
    param([string]$Key)
    if ([string]::IsNullOrWhiteSpace($Key)) { return $false }
    if ($Key.Length -gt 512) { return $false }
    if ($Key -match "\s") { return $false }
    return $true
}
function Invoke-KeyTestHttp {
    param([string]$Url, [hashtable]$Headers, [string]$Label)
    try {
        $resp = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 30 -Headers $Headers
        return [pscustomobject][ordered]@{ ok = $true; status = [int]$resp.StatusCode; detail = ($Label + " key works.") }
    } catch {
        $status = 0
        try { $status = [int]$_.Exception.Response.StatusCode } catch { }
        $hostName = ""
        try { $hostName = ([uri]$Url).Host } catch { }
        $detail = $Label + " test failed"
        if ($status -gt 0) { $detail = $detail + " (HTTP " + $status + " from " + $hostName + ")" }
        if ($status -eq 401 -or $status -eq 403) { $detail = $detail + " - key refused; check it was copied whole." }
        elseif ($status -eq 429) { $detail = $detail + " - rate limited; wait a minute and test again." }
        return [pscustomobject][ordered]@{ ok = $false; status = $status; detail = (Protect-Text $detail) }
    }
}
function Test-ServiceKey {
    param([string]$Service, [string]$Key)
    $svc = ([string]$Service).Trim().ToLowerInvariant()
    $k = ([string]$Key).Trim()
    if (Test-PlaceholderKey $k) {
        return [pscustomobject][ordered]@{ ok = $false; service = $svc; detail = "No key entered yet." }
    }
    if (-not (Test-CleanKey $k)) {
        return [pscustomobject][ordered]@{ ok = $false; service = $svc; detail = "That key contains spaces or is too long - paste just the key itself." }
    }
    $script:TransientSecrets = @($script:TransientSecrets) + @($k)
    try {
        if ($svc -eq "realdebrid") {
            $r = Invoke-KeyTestHttp "https://api.real-debrid.com/rest/1.0/user" @{ "Authorization" = "Bearer " + $k } "Real-Debrid"
            return [pscustomobject][ordered]@{ ok = $r.ok; service = $svc; detail = $r.detail }
        }
        if ($svc -eq "torbox") {
            $r = Invoke-KeyTestHttp "https://api.torbox.app/v1/api/user/me" @{ "Authorization" = "Bearer " + $k } "TorBox"
            return [pscustomobject][ordered]@{ ok = $r.ok; service = $svc; detail = $r.detail }
        }
        if ($svc -eq "alldebrid") {
            $r = Invoke-KeyTestHttp "https://api.alldebrid.com/v4/user" @{ "Authorization" = "Bearer " + $k } "AllDebrid"
            return [pscustomobject][ordered]@{ ok = $r.ok; service = $svc; detail = $r.detail }
        }
        if ($svc -eq "premiumize") {
            $r = Invoke-KeyTestHttp "https://www.premiumize.me/api/account/info" @{ "Authorization" = "Bearer " + $k } "Premiumize"
            return [pscustomobject][ordered]@{ ok = $r.ok; service = $svc; detail = $r.detail }
        }
        if ($svc -eq "offcloud") {
            $url = "https://offcloud.com/api/cloud/history?key=" + [uri]::EscapeDataString($k)
            $r = Invoke-KeyTestHttp $url @{} "Offcloud"
            return [pscustomobject][ordered]@{ ok = $r.ok; service = $svc; detail = $r.detail }
        }
        if ($svc -eq "debridlink") {
            $r = Invoke-KeyTestHttp "https://debrid-link.com/api/v2/account/infos" @{ "Authorization" = "Bearer " + $k } "Debrid-Link"
            return [pscustomobject][ordered]@{ ok = $r.ok; service = $svc; detail = $r.detail }
        }
        if ($svc -eq "putio") {
            $r = Invoke-KeyTestHttp "https://api.put.io/v2/account/info" @{ "Authorization" = "Bearer " + $k } "put.io"
            return [pscustomobject][ordered]@{ ok = $r.ok; service = $svc; detail = $r.detail }
        }
        if ($svc -eq "tmdb") {
            $url = "https://api.themoviedb.org/3/configuration?api_key=" + [uri]::EscapeDataString($k)
            $r = Invoke-KeyTestHttp $url @{} "TMDB"
            return [pscustomobject][ordered]@{ ok = $r.ok; service = $svc; detail = $r.detail }
        }
        if ($svc -eq "dmm") {
            $prov = @{
                Name = "dmm-sponsor"; Preset = "dmm-sponsor"; Type = "torznab"
                Enabled = $true
                BaseUrl = "https://debridmediamanager.com/api/torznab/rd/cached"
                ApiKey = $k
                MovieCategories = "2000,2030,2040,2045"
                TvCategories = "5000,5030,5040,5045"
                Limit = 100; CachedOnly = $true; CachedBonus = 20
                ValidateKeyOnTest = $true; SupportsTmdbId = $false
            }
            $r = Test-Provider $prov
            return [pscustomobject][ordered]@{ ok = [bool]$r.ok; service = $svc; detail = (Protect-Text ([string]$r.detail)) }
        }
        return [pscustomobject][ordered]@{ ok = $false; service = $svc; detail = "Unknown service." }
    } finally {
        $script:TransientSecrets = @($script:TransientSecrets | Where-Object { $_ -ne $k })
    }
}
function Save-SetupKeys {
    param($Body, [bool]$RequireComplete)
    $setup = Get-SetupRecord
    if ($null -eq $setup) {
        $setup = [pscustomobject][ordered]@{
            realDebridKey = ""; torBoxKey = ""; allDebridKey = ""; premiumizeKey = ""; offcloudKey = ""; debridLinkKey = ""; putIoKey = ""; dmmKey = ""; tmdbKey = ""
            completedAt = ""
        }
    }
    $fields = @(
        @("realDebridKey", "realDebridKey"), @("torBoxKey", "torBoxKey"),
        @("allDebridKey", "allDebridKey"), @("premiumizeKey", "premiumizeKey"),
        @("offcloudKey", "offcloudKey"), @("debridLinkKey", "debridLinkKey"),
        @("putIoKey", "putIoKey"),
        @("dmmKey", "dmmKey"), @("tmdbKey", "tmdbKey")
    )
    foreach ($pair in $fields) {
        $incoming = ([string](Get-Prop $Body $pair[0] "")).Trim()
        if (-not [string]::IsNullOrWhiteSpace($incoming)) {
            if (-not (Test-CleanKey $incoming)) {
                return [pscustomobject][ordered]@{ ok = $false; error = "One of the keys contains spaces or is too long - paste just the key itself." }
            }
            $setup | Add-Member -NotePropertyName $pair[1] -NotePropertyValue $incoming -Force
            $script:TransientSecrets = @($script:TransientSecrets) + @($incoming)
        }
    }
    # Effective keys after this save (config counts too).
    $anyDebridEff = $false
    foreach ($def in @(Get-DebridServiceDefs)) {
        $eff = [string](Get-Prop $setup $def.setupKey "")
        if (Test-PlaceholderKey $eff) { $eff = [string](Get-Prop $script:NGConfig $def.configKey "") }
        if (-not (Test-PlaceholderKey $eff)) { $anyDebridEff = $true }
    }
    $dmmEff = [string](Get-Prop $setup "dmmKey" "")
    if (Test-PlaceholderKey $dmmEff) {
        $prov = Get-DmmProvider
        if ($null -ne $prov) { $dmmEff = [string](Get-Prop $prov "ApiKey" "") }
    }
    if ($RequireComplete) {
        if (Test-PlaceholderKey $dmmEff) {
            return [pscustomobject][ordered]@{ ok = $false; error = "DMM sponsor key is required - it is the search feed Novarr uses." }
        }
        if (-not $anyDebridEff) {
            return [pscustomobject][ordered]@{ ok = $false; error = "Add at least one debrid key (Real-Debrid, TorBox, AllDebrid, Premiumize, Offcloud, Debrid-Link, or put.io)." }
        }
    }
    $setup | Add-Member -NotePropertyName "completedAt" -NotePropertyValue (Get-NowIso) -Force
    $script:State.settings | Add-Member -NotePropertyName "setup" -NotePropertyValue $setup -Force
    Apply-SetupOverlay
    Save-State
    Write-NGLog "Setup keys saved locally (values never logged). dmm-sponsor enabled."
    return [pscustomobject][ordered]@{ ok = $true; error = "" }
}

# ---------------- HTTP server ----------------
function Send-Response {
    param($Context, [int]$StatusCode, [string]$ContentType, [string]$Body)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $Context.Response.StatusCode = $StatusCode
    $Context.Response.ContentType = $ContentType
    $Context.Response.ContentLength64 = $bytes.Length
    if (-not [string]::IsNullOrWhiteSpace($script:PendingCookie)) {
        $Context.Response.Headers.Add("Set-Cookie", $script:PendingCookie)
        $script:PendingCookie = ""
    }
    $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Context.Response.OutputStream.Close()
}

function Send-Json {
    param($Context, [int]$StatusCode, $Obj)
    Send-Response $Context $StatusCode "application/json; charset=utf-8" ($Obj | ConvertTo-Json -Depth 12)
}

function Read-JsonBody {
    param($Context)
    $reader = New-Object System.IO.StreamReader($Context.Request.InputStream, [System.Text.Encoding]::UTF8)
    $text = $reader.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return ($text | ConvertFrom-Json)
}


# ---------------- wanted progress (have / total) ----------------
# Have-count comes from the Nova library JSON (episode items, nested
# episodes arrays, or SxxExx in paths). Total aired episodes comes from
# TMDB (server proxy, cached in state for 7 days, refreshed at most 20
# stale shows per progress request so a big list never stalls the UI),
# with the manual total on the wanted record as fallback.
function Add-EpisodeKeys {
    param($Item, $Keys)
    $season = ConvertTo-IntOrZero (Get-Prop $Item "season" 0)
    $episode = ConvertTo-IntOrZero (Get-Prop $Item "episode" 0)
    if ($season -gt 0 -and $episode -gt 0) { $Keys[("$season" + "x" + "$episode")] = $true; return }
    foreach ($field in @("path","file","filename","name","title")) {
        $text = [string](Get-Prop $Item $field "")
        if ($text -match "(?i)S(\d{1,2})E(\d{1,3})") {
            $Keys[([int]$Matches[1]).ToString() + "x" + ([int]$Matches[2]).ToString()] = $true
            return
        }
    }
}
function Get-LibraryHave {
    param($Wanted, $LibraryItems)
    $wantKey = ConvertTo-LibraryTitleKey ([string](Get-Prop $Wanted "title" ""))
    $keys = @{}
    $found = $false
    $countFallback = 0
    foreach ($item in @($LibraryItems)) {
        if ($null -eq $item) { continue }
        $titleOk = $false
        foreach ($k in @(Get-LibraryTitleKeys $item)) {
            if (Test-LibraryTitleMatch $wantKey $k) { $titleOk = $true; break }
        }
        if (-not $titleOk) { continue }
        $found = $true
        $itemKeys = Get-ItemEpisodeKeys $item
        foreach ($ek in @($itemKeys.Keys)) { $keys[$ek] = $true }
        foreach ($field in @("episodeCount","episodesCount","totalEpisodes","haveEpisodes")) {
            $n = ConvertTo-IntOrZero (Get-Prop $item $field 0)
            if ($n -gt $countFallback) { $countFallback = $n }
        }
    }
    $have = $keys.Count
    if ($have -eq 0 -and $countFallback -gt 0) { $have = $countFallback }
    return [pscustomobject][ordered]@{ found = $found; have = $have }
}
function Get-TmdbAiredTotal {
    param([string]$TmdbId)
    $id = ConvertTo-NumericId $TmdbId
    if ([string]::IsNullOrWhiteSpace($id)) { return 0 }
    $resp = Invoke-TmdbHttp ("/tv/" + $id) @{}
    if (-not $resp.ok) { return 0 }
    $total = ConvertTo-IntOrZero (Get-Prop $resp.data "number_of_episodes" 0)
    # number_of_episodes counts announced unaired too on some shows;
    # last_episode_to_air caps it to aired when season data is present.
    $aired = 0
    foreach ($seasonObj in @(Get-Prop $resp.data "seasons" @())) {
        if ($null -eq $seasonObj) { continue }
        $sn = ConvertTo-IntOrZero (Get-Prop $seasonObj "season_number" 0)
        if ($sn -le 0) { continue }
        $aired += ConvertTo-IntOrZero (Get-Prop $seasonObj "episode_count" 0)
    }
    if ($aired -gt 0 -and $aired -lt $total) { $total = $aired }
    return $total
}
function Get-WantedProgress {
    $library = Load-LibraryItems
    $librarySet = (-not [string]::IsNullOrWhiteSpace([string]$script:NGConfig.NovaLibraryJsonPath))
    $out = @()
    $refreshed = 0
    $dirty = $false
    foreach ($raw in @($script:State.wanted)) {
        $w = Normalize-Wanted $raw
        $haveInfo = Get-LibraryHave $w $library
        $total = $w.manualTotalEpisodes
        $totalSource = ""
        if ($total -gt 0) { $totalSource = "manual" }
        if ($w.type -eq "show") {
            $stale = $true
            if ($w.totalEpisodes -gt 0 -and -not [string]::IsNullOrWhiteSpace($w.totalCheckedAt)) {
                try { $stale = (((Get-Date) - [datetime]$w.totalCheckedAt).TotalDays -gt 7) } catch { $stale = $true }
            }
            if ($stale -and $refreshed -lt 20 -and -not [string]::IsNullOrWhiteSpace($w.tmdbId) -and (Test-TmdbConfigured)) {
                $fetched = Get-TmdbAiredTotal $w.tmdbId
                $refreshed++
                if ($fetched -gt 0) {
                    $w.totalEpisodes = $fetched
                    $w.totalCheckedAt = Get-NowIso
                    $dirty = $true
                }
            }
            if ($w.totalEpisodes -gt 0 -and $total -le 0) { $total = $w.totalEpisodes; $totalSource = "tmdb" }
            elseif ($w.totalEpisodes -gt 0 -and $totalSource -eq "manual") { $totalSource = "manual" }
        }
        $have = 0
        if ($w.type -eq "show") { $have = $haveInfo.have }
        elseif ($haveInfo.found) { $have = 1 }
        $missing = -1
        if ($w.type -eq "show" -and $total -gt 0) { $missing = [Math]::Max(0, $total - $have) }
        $status = "missing"
        if ($w.type -eq "movie") { if ($haveInfo.found) { $status = "have" } }
        elseif ($total -gt 0 -and $have -ge $total) { $status = "complete" }
        elseif ($have -gt 0) { $status = "partial" }
        $out += [pscustomobject][ordered]@{
            id = $w.id; have = $have; total = $total; missing = $missing
            found = [bool]$haveInfo.found; status = $status
            totalSource = $totalSource; librarySet = $librarySet
        }
        # persist refreshed totals back onto the stored record
        if ($dirty) {
            foreach ($stored in @($script:State.wanted)) {
                if ([string](Get-Prop $stored "id" "") -eq $w.id) {
                    $stored | Add-Member -NotePropertyName "totalEpisodes" -NotePropertyValue $w.totalEpisodes -Force
                    $stored | Add-Member -NotePropertyName "totalCheckedAt" -NotePropertyValue $w.totalCheckedAt -Force
                }
            }
        }
    }
    if ($dirty) { Save-State }
    return ,@($out)
}


function Complete-ProgressBackground {
    if ($null -ne $script:ProgressHandle -and $script:ProgressHandle.IsCompleted) {
        try { [void]$script:ProgressPowerShell.EndInvoke($script:ProgressHandle) } catch {
            Write-NGLog ("Background progress ended with error: " + $_.Exception.Message)
        }
        try { $script:ProgressPowerShell.Dispose() } catch { }
        $script:ProgressPowerShell = $null
        $script:ProgressHandle = $null
    }
}

function Start-ProgressBackground {
    Complete-ProgressBackground
    if ([bool]$script:ProgressStatus.running) { return $false }
    $script:ProgressStatus.running = $true
    $script:ProgressStatus.error = ""
    $scriptPath = Join-Path $script:Root "novagrab.ps1"
    $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $runspace.ApartmentState = "MTA"
    $runspace.ThreadOptions = "ReuseThread"
    $runspace.Open()
    $runspace.SessionStateProxy.SetVariable("SharedState", $script:State)
    $runspace.SessionStateProxy.SetVariable("SharedStateLock", $script:StateLock)
    $runspace.SessionStateProxy.SetVariable("SharedProgressStatus", $script:ProgressStatus)
    $runspace.SessionStateProxy.SetVariable("SharedScriptPath", $scriptPath)
    $runspace.SessionStateProxy.SetVariable("SharedRoot", $script:Root)
    $ps = [System.Management.Automation.PowerShell]::Create()
    $ps.Runspace = $runspace
    [void]$ps.AddScript({
        try {
            . $SharedScriptPath -LibraryOnly -RootOverride $SharedRoot
            $script:State = $SharedState
            $script:StateLock = $SharedStateLock
            $script:InstanceMutexHeld = $true
            Apply-SetupOverlay
            $progress = Get-WantedProgress
            $SharedProgressStatus.progressJson = (ConvertTo-Json -InputObject @($progress) -Depth 6 -Compress)
            $SharedProgressStatus.computedAt = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss")
        } catch {
            $SharedProgressStatus.error = $_.Exception.Message
            try { Write-NGLog ("Background progress failed: " + $_.Exception.Message) } catch { }
        } finally {
            $SharedProgressStatus.running = $false
        }
    })
    $script:ProgressPowerShell = $ps
    $script:ProgressHandle = $ps.BeginInvoke()
    return $true
}

function Get-WantedProgressForUi {
    # Never compute inline: library scan + TMDB refresh can take
    # far longer than a UI request should wait, and the listener
    # is single-threaded, so inline progress used to block every
    # other request (including Clear Queue) behind it. Serve the
    # cache immediately and refresh in the background.
    Complete-ProgressBackground
    $computedAt = [string]$script:ProgressStatus.computedAt
    $stale = $true
    if (-not [string]::IsNullOrWhiteSpace($computedAt)) {
        try { $stale = (((Get-Date) - [datetime]$computedAt).TotalSeconds -gt 60) } catch { $stale = $true }
    }
    if ($stale -and -not [bool]$script:ProgressStatus.running) {
        try { [void](Start-ProgressBackground) } catch {
            Write-NGLog ("Progress refresh failed to start: " + $_.Exception.Message)
            $script:ProgressStatus.running = $false
        }
    }
    $progress = @()
    $json = [string]$script:ProgressStatus.progressJson
    if (-not [string]::IsNullOrWhiteSpace($json)) {
        try { $progress = @($json | ConvertFrom-Json) } catch { $progress = @() }
    }
    return [pscustomobject][ordered]@{
        ok = $true; progress = @($progress)
        refreshing = [bool]$script:ProgressStatus.running
        computedAt = $computedAt
        error = [string]$script:ProgressStatus.error
    }
}

function Get-StateForUi {
    $providers = @()
    if ($null -ne $script:NGConfig.Providers) {
        foreach ($prov in @($script:NGConfig.Providers)) {
            $provName = [string](Get-Prop $prov "Name" "provider")
            $lastTest = $null
            if ($script:ProviderStatus.ContainsKey($provName)) { $lastTest = $script:ProviderStatus[$provName] }
            $providers += [pscustomobject][ordered]@{
                name = $provName
                type = (Get-ProviderType $prov)
                enabled = [bool](Get-Prop $prov "Enabled" $false)
                configured = (Test-ProviderConfigured $prov)
                hasApiKey = (-not (Test-PlaceholderKey ([string](Get-Prop $prov "ApiKey" ""))))
                apiKeyPlaceholder = (Test-ProviderKeyPlaceholder $prov)
                movieCategories = (Get-ProviderCategories $prov ([pscustomobject]@{ type = "movie" }))
                tvCategories = (Get-ProviderCategories $prov ([pscustomobject]@{ type = "show" }))
                lastStatus = $lastTest
            }
        }
    }
    return [pscustomobject][ordered]@{
        wanted = @($script:State.wanted)
        profiles = @($script:State.profiles)
        queue = @($script:State.queue)
        history = @($script:State.history)
        blocklist = @($script:State.blocklist)
        settings = [pscustomobject][ordered]@{
            dryRun = (Test-DryRun)
            liveConfirmed = [bool](Get-Prop $script:State.settings "liveConfirmed" $false)
            regrabIfMissing = (Test-RegrabIfMissing)
            regrabCooldownHours = (Get-RegrabCooldownHours)
            releaseDateGraceDays = (Get-ReleaseDateGraceDays)
        }
        dryRun = (Test-DryRun)
        monitorRunning = [bool]$script:MonitorStatus.running
        config = [pscustomobject][ordered]@{
            port = [int]$script:NGConfig.Port
            dryRunDefault = [bool]$script:NGConfig.DryRun
            monitorIntervalMinutes = ConvertTo-IntOrZero $script:NGConfig.MonitorIntervalMinutes
            hasRealDebridKey = (-not (Test-PlaceholderKey ([string]$script:NGConfig.RealDebridApiKey)))
            hasTorBoxKey = (-not (Test-PlaceholderKey ([string]$script:NGConfig.TorBoxApiKey)))
            debridServices = @(@(Get-DebridServiceDefs) | ForEach-Object { [pscustomobject][ordered]@{ id = $_.id; label = $_.label; set = (Test-DebridConfigured $_.id) } })
            hasTmdbKey = (Test-TmdbConfigured)
            libraryPathSet = (-not [string]::IsNullOrWhiteSpace([string]$script:NGConfig.NovaLibraryJsonPath))
            setupNeeded = (Test-SetupNeeded)
            authEnabled = (Test-AuthEnabled)
            keys = (Get-KeyStatus)
            providers = @($providers)
        }
    }
}

function Complete-MonitorBackground {
    if ($null -ne $script:MonitorHandle -and $script:MonitorHandle.IsCompleted) {
        try { [void]$script:MonitorPowerShell.EndInvoke($script:MonitorHandle) } catch {
            Write-NGLog ("Background monitor ended with error: " + $_.Exception.Message)
        }
        try { $script:MonitorPowerShell.Dispose() } catch { }
        $script:MonitorPowerShell = $null
        $script:MonitorHandle = $null
    }
}

function Start-MonitorBackground {
    param([string]$Source = "manual")
    Complete-MonitorBackground
    if ([bool]$script:MonitorStatus.running) { return $false }
    $script:MonitorStatus.running = $true
    $script:MonitorStatus.source = $Source
    $script:MonitorStatus.startedAt = Get-NowIso
    $script:MonitorStatus.finishedAt = ""
    $script:MonitorStatus.summaryJson = ""
    $script:MonitorStatus.error = ""
    $scriptPath = Join-Path $script:Root "novagrab.ps1"
    $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $runspace.ApartmentState = "MTA"
    $runspace.ThreadOptions = "ReuseThread"
    $runspace.Open()
    $runspace.SessionStateProxy.SetVariable("SharedState", $script:State)
    $runspace.SessionStateProxy.SetVariable("SharedStateLock", $script:StateLock)
    $runspace.SessionStateProxy.SetVariable("SharedMonitorStatus", $script:MonitorStatus)
    $runspace.SessionStateProxy.SetVariable("SharedScriptPath", $scriptPath)
    $runspace.SessionStateProxy.SetVariable("SharedRoot", $script:Root)
    $runspace.SessionStateProxy.SetVariable("SharedSource", $Source)
    $ps = [System.Management.Automation.PowerShell]::Create()
    $ps.Runspace = $runspace
    [void]$ps.AddScript({
        try {
            . $SharedScriptPath -LibraryOnly -RootOverride $SharedRoot
            $script:State = $SharedState
            $script:StateLock = $SharedStateLock
            $script:InstanceMutexHeld = $true
            Apply-SetupOverlay
            $summary = Invoke-Monitor $SharedSource
            $SharedMonitorStatus.summaryJson = ($summary | ConvertTo-Json -Depth 12 -Compress)
        } catch {
            $SharedMonitorStatus.error = $_.Exception.Message
            try { Write-NGLog ("Background monitor failed: " + $_.Exception.Message) } catch { }
        } finally {
            $SharedMonitorStatus.finishedAt = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss")
            $SharedMonitorStatus.running = $false
        }
    })
    $script:MonitorPowerShell = $ps
    $script:MonitorHandle = $ps.BeginInvoke()
    Write-NGLog ("Monitor (" + $Source + ") started in background; UI stays responsive")
    return $true
}

function Get-MonitorStatusForUi {
    Complete-MonitorBackground
    $summary = $null
    if (-not [string]::IsNullOrWhiteSpace([string]$script:MonitorStatus.summaryJson)) {
        try { $summary = ([string]$script:MonitorStatus.summaryJson) | ConvertFrom-Json } catch { }
    }
    return [pscustomobject][ordered]@{
        ok = $true
        running = [bool]$script:MonitorStatus.running
        source = [string]$script:MonitorStatus.source
        startedAt = [string]$script:MonitorStatus.startedAt
        finishedAt = [string]$script:MonitorStatus.finishedAt
        error = [string]$script:MonitorStatus.error
        summary = $summary
    }
}

function Handle-Request {
    param($Context)
    $path = $Context.Request.Url.AbsolutePath
    $method = $Context.Request.HttpMethod.ToUpperInvariant()
    $requestTimer = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $setupNeeded = Test-SetupNeeded
        $authEnabled = Test-AuthEnabled
        $authed = Test-Session $Context
        $publicPath = ($path -eq "/" -or $path -eq "/index.html" -or
            $path -eq "/api/auth/status" -or $path -eq "/api/auth/login" -or
            (($path -eq "/api/setup/test" -or $path -eq "/api/setup/save") -and $setupNeeded -and -not $authEnabled))
        if ($authEnabled -and -not $authed -and -not $publicPath) {
            Send-Json $Context 401 ([pscustomobject]@{ ok = $false; authRequired = $true; error = "Login required" })
            return
        }
        if ($method -eq "GET" -and $path -eq "/api/auth/status") {
            Send-Json $Context 200 ([pscustomobject][ordered]@{
                ok = $true; setupNeeded = $setupNeeded
                authEnabled = $authEnabled; authenticated = $authed
                keys = (Get-KeyStatus)
            })
            return
        }
        if ($method -eq "GET" -and ($path -eq "/" -or $path -eq "/index.html")) {
            if (Test-Path -LiteralPath $script:UiPath) {
                $html = Get-Content -LiteralPath $script:UiPath -Raw -Encoding UTF8
                Send-Response $Context 200 "text/html; charset=utf-8" $html
            } else {
                Send-Response $Context 404 "text/plain" "novagrab-ui.html not found beside novagrab.ps1"
            }
            return
        }
        if ($method -eq "GET" -and $path -eq "/api/monitor/status") {
            Send-Json $Context 200 (Get-MonitorStatusForUi)
            return
        }
        if ($method -eq "GET" -and $path -eq "/api/state") {
            Send-Json $Context 200 (Get-StateForUi)
            return
        }
        if ($method -ne "POST") {
            Send-Json $Context 404 ([pscustomobject]@{ ok = $false; error = "not found" })
            return
        }

        $body = Read-JsonBody $Context

        if ($path -eq "/api/auth/login") {
            if (-not $authEnabled) {
                Send-Json $Context 400 ([pscustomobject]@{ ok = $false; error = "Login is not enabled on this Novarr" }); return
            }
            $pw = [string](Get-Prop $body "password" "")
            if (-not (Test-Password $pw)) {
                Write-NGLog "Login failed (wrong password)"
                Send-Json $Context 401 ([pscustomobject]@{ ok = $false; error = "Wrong password" }); return
            }
            $script:PendingCookie = New-SessionCookie
            Write-NGLog "Login OK"
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true })
            return
        }
        if ($path -eq "/api/auth/logout") {
            Remove-Session $Context
            $script:PendingCookie = "NovarrSession=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0"
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true })
            return
        }
        if ($path -eq "/api/setup/test") {
            if (-not $setupNeeded -and $authEnabled -and -not $authed) {
                Send-Json $Context 401 ([pscustomobject]@{ ok = $false; authRequired = $true; error = "Login required" }); return
            }
            $result = Test-ServiceKey ([string](Get-Prop $body "service" "")) ([string](Get-Prop $body "key" ""))
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true; result = $result })
            return
        }
        if ($path -eq "/api/setup/save") {
            $pw = [string](Get-Prop $body "password" "")
            $pw2 = [string](Get-Prop $body "passwordConfirm" "")
            if ($setupNeeded) {
                if ($pw.Length -lt 8) {
                    Send-Json $Context 400 ([pscustomobject]@{ ok = $false; error = "Choose a login password of at least 8 characters" }); return
                }
                if ($pw -ne $pw2) {
                    Send-Json $Context 400 ([pscustomobject]@{ ok = $false; error = "Passwords do not match" }); return
                }
            }
            $saved = Save-SetupKeys $body $setupNeeded
            if (-not $saved.ok) {
                Send-Json $Context 400 ([pscustomobject]@{ ok = $false; error = $saved.error }); return
            }
            if ($setupNeeded) {
                $script:State.settings | Add-Member -NotePropertyName "auth" -NotePropertyValue (New-AuthRecord $pw) -Force
                Save-State
                $script:PendingCookie = New-SessionCookie
                Write-NGLog "First-run setup complete; local login enabled"
            }
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true; setupNeeded = (Test-SetupNeeded); keys = (Get-KeyStatus) })
            return
        }
        if ($path -eq "/api/settings/keys") {
            $saved = Save-SetupKeys $body $false
            if (-not $saved.ok) {
                Send-Json $Context 400 ([pscustomobject]@{ ok = $false; error = $saved.error }); return
            }
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true; keys = (Get-KeyStatus) })
            return
        }
        if ($path -eq "/api/settings/password") {
            $action = ([string](Get-Prop $body "action" "")).Trim().ToLowerInvariant()
            $current = [string](Get-Prop $body "currentPassword" "")
            $pw = [string](Get-Prop $body "password" "")
            $pw2 = [string](Get-Prop $body "passwordConfirm" "")
            if ($authEnabled -and -not (Test-Password $current)) {
                Send-Json $Context 400 ([pscustomobject]@{ ok = $false; error = "Current password is wrong" }); return
            }
            if ($action -eq "disable") {
                $script:State.settings | Add-Member -NotePropertyName "auth" -Force -NotePropertyValue ([pscustomobject][ordered]@{ enabled = $false; salt = ""; hash = ""; iterations = 0 })
                $script:Sessions = @{}
                Save-State
                Write-NGLog "Local login disabled via Settings"
                Send-Json $Context 200 ([pscustomobject]@{ ok = $true; authEnabled = $false })
                return
            }
            if ($pw.Length -lt 8) {
                Send-Json $Context 400 ([pscustomobject]@{ ok = $false; error = "Choose a password of at least 8 characters" }); return
            }
            if ($pw -ne $pw2) {
                Send-Json $Context 400 ([pscustomobject]@{ ok = $false; error = "Passwords do not match" }); return
            }
            $script:State.settings | Add-Member -NotePropertyName "auth" -NotePropertyValue (New-AuthRecord $pw) -Force
            Save-State
            $script:PendingCookie = New-SessionCookie
            Write-NGLog "Local login password set via Settings"
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true; authEnabled = $true })
            return
        }
        if ($path -eq "/api/wanted") {
            $w = Normalize-Wanted $body
            if ([string]::IsNullOrWhiteSpace($w.title)) {
                Send-Json $Context 400 ([pscustomobject]@{ ok = $false; error = "title is required" }); return
            }
            $existing = @($script:State.wanted | Where-Object { [string](Get-Prop $_ "id" "") -ne $w.id })
            if ([string]::IsNullOrWhiteSpace($w.addedAt)) {
                $prior = @($script:State.wanted | Where-Object { [string](Get-Prop $_ "id" "") -eq $w.id })
                if ($prior.Count -gt 0) {
                    $w.addedAt = [string](Get-Prop $prior[0] "addedAt" "")
                    if ($w.totalEpisodes -le 0) { $w.totalEpisodes = ConvertTo-IntOrZero (Get-Prop $prior[0] "totalEpisodes" 0) }
                    if ([string]::IsNullOrWhiteSpace($w.totalCheckedAt)) { $w.totalCheckedAt = [string](Get-Prop $prior[0] "totalCheckedAt" "") }
                    if ([string]::IsNullOrWhiteSpace($w.releaseDate)) { $w.releaseDate = ConvertTo-ReleaseDateText ([string](Get-Prop $prior[0] "releaseDate" "")) }
                    if ([string]::IsNullOrWhiteSpace($w.releaseDateCheckedAt)) { $w.releaseDateCheckedAt = [string](Get-Prop $prior[0] "releaseDateCheckedAt" "") }
                }
                if ([string]::IsNullOrWhiteSpace($w.addedAt)) { $w.addedAt = Get-NowIso }
            }
            $script:State.wanted = @($existing) + @($w)
            Save-State
            $script:ProgressStatus.computedAt = ""
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true; wanted = $w })
            return
        }
        if ($path -eq "/api/metadata/search") {
            $result = Invoke-TmdbSearch ([string](Get-Prop $body "query" "")) ([string](Get-Prop $body "type" ""))
            Send-Json $Context 200 ([pscustomobject]@{
                ok = $true; configured = $result.configured
                results = @($result.results); error = $result.error
            })
            return
        }
        if ($path -eq "/api/metadata/details") {
            $result = Invoke-TmdbDetails ([string](Get-Prop $body "tmdbId" "")) ([string](Get-Prop $body "type" ""))
            Send-Json $Context 200 ([pscustomobject]@{
                ok = $true; found = $result.ok
                imdbId = $result.imdbId; tvdbId = $result.tvdbId
                releaseDate = $result.releaseDate; error = $result.error
            })
            return
        }
        if ($path -eq "/api/wanted/progress") {
            Send-Json $Context 200 (Get-WantedProgressForUi)
            return
        }
        if ($path -eq "/api/wanted/delete") {
            $id = [string](Get-Prop $body "id" "")
            $script:State.wanted = @($script:State.wanted | Where-Object { [string](Get-Prop $_ "id" "") -ne $id })
            Save-State
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true })
            return
        }
        if ($path -eq "/api/profiles") {
            $p = Normalize-Profile $body
            if ([string]::IsNullOrWhiteSpace($p.id)) { $p.id = New-NGId }
            if ([string]::IsNullOrWhiteSpace($p.name)) {
                Send-Json $Context 400 ([pscustomobject]@{ ok = $false; error = "profile name is required" }); return
            }
            $existing = @($script:State.profiles | Where-Object { [string](Get-Prop $_ "id" "") -ne $p.id })
            $script:State.profiles = @($existing) + @($p)
            Save-State
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true; profile = $p })
            return
        }
        if ($path -eq "/api/profiles/delete") {
            $id = [string](Get-Prop $body "id" "")
            $remaining = @($script:State.profiles | Where-Object { [string](Get-Prop $_ "id" "") -ne $id })
            if ($remaining.Count -eq 0) {
                Send-Json $Context 400 ([pscustomobject]@{ ok = $false; error = "keep at least one profile" }); return
            }
            $script:State.profiles = @($remaining)
            Save-State
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true })
            return
        }
        if ($path -eq "/api/score") {
            $profileInput = Get-Prop $body "profile" $null
            if ($null -eq $profileInput) {
                $profileInput = Get-ProfileById ([string](Get-Prop $body "profileId" ""))
            }
            $candidate = [pscustomobject][ordered]@{
                title = [string](Get-Prop $body "title" "")
                magnet = [string](Get-Prop $body "magnet" "")
                hash = [string](Get-Prop $body "hash" "")
                sizeGB = ConvertTo-DoubleOrZero (Get-Prop $body "sizeGB" 0)
                seeders = ConvertTo-IntOrZero (Get-Prop $body "seeders" 0)
                language = [string](Get-Prop $body "language" "")
            }
            if ([string]::IsNullOrWhiteSpace($candidate.title)) {
                $candidate.title = [string](Get-Prop $body "releaseName" "")
            }
            $wantedInput = Get-Prop $body "wanted" $null
            $result = Score-Candidate $candidate $profileInput $wantedInput
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true; result = $result })
            return
        }
        if ($path -eq "/api/providers/test") {
            $wantName = [string](Get-Prop $body "name" "")
            $results = @()
            $allProviders = @()
            if ($null -ne $script:NGConfig.Providers) { $allProviders = @($script:NGConfig.Providers) }
            foreach ($prov in $allProviders) {
                $provName = [string](Get-Prop $prov "Name" "provider")
                if (-not [string]::IsNullOrWhiteSpace($wantName) -and $provName -ne $wantName) { continue }
                $results += Test-Provider $prov
            }
            if ($results.Count -eq 0) {
                Send-Json $Context 400 ([pscustomobject]@{ ok = $false; error = "No matching provider in novagrab-config.ps1" }); return
            }
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true; dryRun = (Test-DryRun); results = @($results) })
            return
        }
        if ($path -eq "/api/monitor") {
            $started = Start-MonitorBackground "manual"
            Send-Json $Context 200 ([pscustomobject][ordered]@{
                ok = $true; started = [bool]$started
                running = [bool]$script:MonitorStatus.running
                error = $(if ($started) { "" } else { "A monitor run is already in progress." })
            })
            return
        }
        if ($path -eq "/api/settings/dryrun") {
            $wantDry = [bool](Get-Prop $body "dryRun" $true)
            $confirm = [string](Get-Prop $body "confirm" "")
            $settings = $script:State.settings
            if (-not $wantDry) {
                $alreadyConfirmed = [bool](Get-Prop $settings "liveConfirmed" $false)
                if (-not $alreadyConfirmed -and $confirm -ne "ENABLE LIVE GRABS") {
                    Send-Json $Context 400 ([pscustomobject]@{
                        ok = $false
                        error = "First time turning dry-run OFF requires typing ENABLE LIVE GRABS to confirm"
                    })
                    return
                }
                $settings.liveConfirmed = $true
            }
            $settings.dryRun = $wantDry
            Save-State
            Write-NGLog ("Dry-run set to " + $wantDry + " via UI")
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true; dryRun = $wantDry })
            return
        }
        if ($path -eq "/api/settings/regrab") {
            $wantRegrab = [bool](Get-Prop $body "regrabIfMissing" $true)
            $script:State.settings | Add-Member -NotePropertyName "regrabIfMissing" -NotePropertyValue $wantRegrab -Force
            Save-State
            Write-NGLog ("Re-grab if missing set to " + $wantRegrab + " via UI")
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true; regrabIfMissing = $wantRegrab })
            return
        }
        if ($path -eq "/api/blocklist") {
            $entry = [pscustomobject][ordered]@{
                id = New-NGId; at = Get-NowIso
                hash = ([string](Get-Prop $body "hash" "")).Trim().ToLowerInvariant()
                title = ([string](Get-Prop $body "title" "")).Trim()
            }
            if ([string]::IsNullOrWhiteSpace($entry.hash) -and [string]::IsNullOrWhiteSpace($entry.title)) {
                Send-Json $Context 400 ([pscustomobject]@{ ok = $false; error = "hash or title required" }); return
            }
            $script:State.blocklist = @($entry) + @($script:State.blocklist)
            Save-State
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true; entry = $entry })
            return
        }
        if ($path -eq "/api/blocklist/delete") {
            $id = [string](Get-Prop $body "id" "")
            $script:State.blocklist = @($script:State.blocklist | Where-Object { [string](Get-Prop $_ "id" "") -ne $id })
            Save-State
            Send-Json $Context 200 ([pscustomobject]@{ ok = $true })
            return
        }
        if ($path -eq "/api/queue/clear") {
            # Minimal O(queue) path: no library/progress/TMDB work,
            # no state payload in the response. Only the save
            # serializes state, under the lock, timed in the log.
            $clearTimer = [System.Diagnostics.Stopwatch]::StartNew()
            $lockWaitMs = 0; $saveMs = 0; $clearedCount = 0
            $gotLock = [System.Threading.Monitor]::TryEnter($script:StateLock, 5000)
            $lockWaitMs = $clearTimer.ElapsedMilliseconds
            if (-not $gotLock) {
                Send-Json $Context 503 ([pscustomobject]@{ ok = $false; error = "Novarr is busy saving state; try Clear Queue again" })
                Write-NGLog ("Queue clear timed out waiting for state lock after " + $lockWaitMs + " ms")
                return
            }
            try {
                $clearedCount = @($script:State.queue).Count
                $script:State.queue = @()
                $saveTimer = [System.Diagnostics.Stopwatch]::StartNew()
                Save-StateLocked
                $saveTimer.Stop(); $saveMs = $saveTimer.ElapsedMilliseconds
            } finally { [System.Threading.Monitor]::Exit($script:StateLock) }
            $clearTimer.Stop()
            Send-Json $Context 200 ([pscustomobject][ordered]@{
                ok = $true; cleared = $clearedCount; queueCount = 0
                elapsedMs = $clearTimer.ElapsedMilliseconds
            })
            Write-NGLog ("Queue cleared via UI: " + $clearedCount + " item(s) removed, queue now 0 (total " + $clearTimer.ElapsedMilliseconds + " ms, lock wait " + $lockWaitMs + " ms, save " + $saveMs + " ms)")
            return
        }
        Send-Json $Context 404 ([pscustomobject]@{ ok = $false; error = "unknown route " + $path })
    } catch {
        Write-NGLog ("Request failed " + $method + " " + $path + ": " + $_.Exception.Message)
        try {
            Send-Json $Context 500 ([pscustomobject]@{ ok = $false; error = (Protect-Text $_.Exception.Message) })
        } catch { }
    } finally {
        $requestTimer.Stop()
        if ($requestTimer.ElapsedMilliseconds -gt 1000) {
            Write-NGLog ("Slow request " + $method + " " + $path + " took " + $requestTimer.ElapsedMilliseconds + " ms")
        }
    }
}

function Start-NovaGrabServer {
    $port = [int]$script:NGConfig.Port
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://127.0.0.1:" + $port + "/")
    try {
        $listener.Start()
    } catch {
        Write-NGLog ("Could not start listener on 127.0.0.1:" + $port + " - " + $_.Exception.Message)
        Write-NGLog "Another Novarr is probably already running, or the port is in use. This copy is exiting now - it will not run the monitor or grab anything."
        Release-InstanceMutex
        exit 1
    }
    $intervalMin = ConvertTo-IntOrZero $script:NGConfig.MonitorIntervalMinutes
    $nextMonitor = $null
    if ($intervalMin -gt 0) { $nextMonitor = (Get-Date).AddMinutes($intervalMin) }
    Write-NGLog ("Novarr v1.6.7 listening on http://127.0.0.1:" + $port + "/ dryRun=" + (Test-DryRun))
    if ($intervalMin -gt 0) {
        Write-NGLog ("Interval monitor every " + $intervalMin + " minute(s); first run at " + $nextMonitor.ToString("HH:mm:ss"))
    } else {
        Write-NGLog "Interval monitor disabled (MonitorIntervalMinutes = 0); use Monitor Now"
    }
    Write-NGLog "Press Ctrl+C to stop."
    try {
        while ($listener.IsListening) {
            $task = $listener.GetContextAsync()
            $gotContext = $false
            while (-not $gotContext) {
                try {
                    if ($task.Wait(500)) { $gotContext = $true }
                } catch {
                    $gotContext = $true
                }
                Complete-MonitorBackground
                Complete-ProgressBackground
                if (-not $gotContext -and $null -ne $nextMonitor -and (Get-Date) -ge $nextMonitor) {
                    try {
                        if (-not (Start-MonitorBackground "interval")) {
                            Write-NGLog "Interval monitor skipped: a monitor run is already in progress."
                        }
                    } catch {
                        Write-NGLog ("Interval monitor failed to start: " + $_.Exception.Message)
                        $script:MonitorStatus.running = $false
                    }
                    $nextMonitor = (Get-Date).AddMinutes($intervalMin)
                }
            }
            if ($task.IsFaulted -or $task.IsCanceled) { continue }
            $context = $task.Result
            Handle-Request $context
        }
    } finally {
        try { $listener.Stop() } catch { }
        try { $listener.Close() } catch { }
    }
}

# ---------------- CLI modes + main ----------------
function Invoke-ScoreTest {
    if (-not [string]::IsNullOrWhiteSpace($ScoreTestJson)) {
        $inputObj = $ScoreTestJson | ConvertFrom-Json
        $profileInput = Get-Prop $inputObj "profile" $null
        if ($null -eq $profileInput) { $profileInput = Get-ProfileById ([string](Get-Prop $inputObj "profileId" "")) }
        $candidate = Get-Prop $inputObj "candidate" $null
        if ($null -eq $candidate) { $candidate = $inputObj }
        $result = Score-Candidate $candidate $profileInput (Get-Prop $inputObj "wanted" $null)
        Write-Output ($result | ConvertTo-Json -Depth 12)
        return
    }
    $profile = [pscustomobject][ordered]@{
        id = "test"; name = "ScoreTest profile"
        qualities = @("1080p","720p")
        allowedReleaseTypes = @("WEB-DL","BluRay","WEBRip","HDTV")
        language = "English"; maxSizeGB = 15; hdrPreference = "Any"
        preferredGroups = @("FLUX"); rejectGroups = @("BADGRP")
        target = "Any configured"; targets = @("Any"); minScore = 0
    }
    $samples = @(
        [pscustomobject]@{ title = "Example.Movie.2024.1080p.WEB-DL.x265-FLUX"; sizeGB = 4.2; seeders = 120; hash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" },
        [pscustomobject]@{ title = "Example.Movie.2024.HDCAM.x264-BADGRP"; sizeGB = 1.1; seeders = 500; hash = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" },
        [pscustomobject]@{ title = "Example.Movie.2024.2160p.BluRay.REMUX.HDR.x265-GRP"; sizeGB = 55; seeders = 40; hash = "cccccccccccccccccccccccccccccccccccccccc" },
        [pscustomobject]@{ title = "Example.Movie.2024.FRENCH.1080p.WEB-DL.x264-GRP"; sizeGB = 3.0; seeders = 80; hash = "dddddddddddddddddddddddddddddddddddddddd" },
        [pscustomobject]@{ title = "Family.Guy.S08E20.Ger.Eng.AC3.DL.1080p.BluRay.x265-FuN.mkv"; sizeGB = 2.0; seeders = 50; hash = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee" },
        [pscustomobject]@{ title = "Example.Show.S01E01.MULTi.1080p.WEB-DL.x265-GRP"; sizeGB = 2.0; seeders = 50; hash = "ffffffffffffffffffffffffffffffffffffffff" },
        [pscustomobject]@{ title = "Example.Show.S01E01.English.1080p.WEB-DL.x265-GRP"; sizeGB = 2.0; seeders = 50; hash = "1111111111111111111111111111111111111111" },
        [pscustomobject]@{ title = "Example.Show.S01E01.1080p.WEB-DL.Eng.Subs.x265-GRP"; sizeGB = 2.0; seeders = 50; hash = "2222222222222222222222222222222222222222" }
    )
    $results = @()
    foreach ($s in $samples) { $results += Score-Candidate $s $profile $null }
    Write-Output (@($results) | ConvertTo-Json -Depth 12)
}

if ($LibraryOnly) { return }
if ($ScoreTest) {
    Load-State
    Apply-SetupOverlay
    Invoke-ScoreTest
    return
}
# Server and MonitorOnce both need the single-instance lock BEFORE any
# state load, monitor run, or grab. A duplicate exits here.
if (-not (Try-AcquireInstanceMutex 10)) {
    Write-NGLog "Another Novarr is already running. This copy is exiting now - it will not run the monitor or grab anything. Use the running copy (tray icon / http://127.0.0.1:8897/)."
    Release-InstanceMutex
    exit 1
}
try {
    Load-State
    Apply-SetupOverlay
    if (Test-SetupNeeded) { Write-NGLog "First-run setup needed: open Novarr in your browser to enter keys and create a login." }
    if ($MonitorOnce) {
        $summary = Invoke-Monitor "cli"
        Write-Output ($summary | ConvertTo-Json -Depth 12)
        return
    }
    Start-NovaGrabServer
} finally {
    Release-InstanceMutex
}
