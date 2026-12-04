# IRIS Code Installer for Windows (PowerShell)
# Usage: irm https://heyiris.io/install-code.ps1 | iex

$ErrorActionPreference = "Stop"
$APP = "iris"
$INSTALL_DIR = "$env:USERPROFILE\.iris\bin"
$IRIS_DIR = "$env:USERPROFILE\.iris"

# ─── Parse environment overrides ──────────────────────────────────────────────
$RequestedVersion = if ($env:VERSION) { $env:VERSION } else { "" }
$IrisApiUrl = if ($env:IRIS_API_URL) { $env:IRIS_API_URL } else { "https://freelabel.net" }

# ─── Helper: colored output ──────────────────────────────────────────────────
function Write-Step {
    param([string]$Step, [string]$Name, [string]$Status, [string]$Extra = "")
    Write-Host "[$Step]" -ForegroundColor Green -NoNewline
    Write-Host " $Name " -NoNewline
    Write-Host $Status -ForegroundColor Green -NoNewline
    if ($Extra) { Write-Host " $Extra" -ForegroundColor DarkGray } else { Write-Host "" }
}

function Write-StepSkipped {
    param([string]$Step, [string]$Name, [string]$Reason = "skipped")
    Write-Host "[$Step] $Name ... $Reason" -ForegroundColor DarkGray
}

function Write-Muted {
    param([string]$Message)
    Write-Host "      $Message" -ForegroundColor DarkGray
}

# ─── Install beacon (#179077) ─────────────────────────────────────────────────
# Anonymous, metadata-only, fire-and-forget. Nothing about an install attempt
# reached us before this: the CLI beacon needs a token, and you have no token
# until after iris-login — which is after the install. So a failed install was
# indistinguishable from someone who never tried, and the only reason we knew
# Windows onboarding was broken at all is that a user typed a bug report by hand.
#
# NEVER blocks and NEVER throws. Telemetry that can break an install is worse
# than no telemetry. Opt out entirely with IRIS_TELEMETRY=0.
$script:BeaconUrl = if ($env:IRIS_BEACON_URL) { $env:IRIS_BEACON_URL } else { "https://heyiris.io/api/v6/telemetry/install" }
$script:InstallerVersion = "2026-08-06"

function Send-InstallBeacon {
    param(
        [string]$EventType,
        [string]$Step = $null,
        [string]$Reason = $null
    )

    if ($env:IRIS_TELEMETRY -in @("0", "off", "false")) { return }

    try {
        $body = @{
            event_type        = $EventType
            os                = "windows"
            arch              = $(if ([Environment]::Is64BitOperatingSystem) { "x64" } else { "x86" })
            installer_version = $script:InstallerVersion
            shell             = "powershell"
            has_git           = [bool](Get-Command git -ErrorAction SilentlyContinue)
            has_node          = [bool](Get-Command node -ErrorAction SilentlyContinue)
        }
        if ($Step)   { $body.step = $Step }
        if ($Reason) { $body.reason = $Reason }

        Invoke-RestMethod -Uri $script:BeaconUrl -Method Post `
            -Body ($body | ConvertTo-Json -Compress) `
            -ContentType "application/json" `
            -TimeoutSec 3 -ErrorAction SilentlyContinue | Out-Null
    } catch {
        # Deliberately silent. A user installing IRIS should never see, or be
        # stopped by, a telemetry failure.
    }
}

# --- GitHub: say what REALLY went wrong (#194969) ------------------------------
#
# 2026-12-02, a client's Windows machine: `$env:VERSION='1.5.85'; irm .../install-code.ps1 | iex`
# printed "Error: Release v1.5.85 not found". v1.5.85 existed -- the same API URL answered 200
# from anywhere else. GitHub's ANONYMOUS API allows 60 requests an hour per IP, a busy office
# shares one IP, and the catch around the lookup reported EVERY failure as "not found". That is
# the one wrong answer that stops a person retrying.
#
# Rule: only a 404 says "not found". 403/429 with X-RateLimit-Remaining 0 is the limit, with the
# time it resets. Anything else (HTTP status, DNS, proxy, TLS) is reported as itself.
#
# And a release ASSET (github.com/.../releases/download/...) is not an API call, so it is not
# subject to that limit: a pinned version downloads directly and is checked against the
# .sha256 the release publishes beside it.
$script:GitHubApi    = if ($env:IRIS_GITHUB_API_URL) { $env:IRIS_GITHUB_API_URL.TrimEnd('/') } else { "https://heyiris.io/gh" }
$script:ReleaseBase  = if ($env:IRIS_RELEASE_DOWNLOAD_URL) { $env:IRIS_RELEASE_DOWNLOAD_URL.TrimEnd('/') } else { "https://heyiris.io/releases/download" }

# Windows PowerShell 5.1 on an older .NET may not offer TLS 1.2, which GitHub requires; the
# failure then looks like a dead network. Add it -- never remove what is already enabled.
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch { }

function Get-GitHubHeaders {
    # GITHUB_TOKEN / GH_TOKEN, when set, lifts the anonymous 60/hour limit. Never required.
    # Sent ONLY to api.github.com: the default API is heyiris.io (#192982), which has its own
    # token, and a user's GitHub token has no business leaving for any other host.
    $h = @{ "User-Agent" = "iris-installer"; "Accept" = "application/vnd.github+json" }
    $token = if ($env:GITHUB_TOKEN) { $env:GITHUB_TOKEN } elseif ($env:GH_TOKEN) { $env:GH_TOKEN } else { $null }
    if ($token -and $script:GitHubApi -eq "https://api.github.com") { $h["Authorization"] = "Bearer $token" }
    return $h
}

function Get-ResponseHeaderValue {
    # PS 5.1 hands back an HttpWebResponse (WebHeaderCollection); PS 7 an HttpResponseMessage.
    param($Response, [string]$Name)
    try {
        $headers = $Response.Headers
        if ($headers -is [System.Net.WebHeaderCollection]) { return $headers[$Name] }
        $values = $null
        if ($headers.TryGetValues($Name, [ref]$values)) { return ($values | Select-Object -First 1) }
    } catch { }
    return $null
}

function Get-GitHubFailure {
    <#
      Classify a failed Invoke-RestMethod / Invoke-WebRequest. Returns
      { Kind = not_found | rate_limited | http | network; Status; Message }.
      Message is what to print after "Could not ...:"; Kind is the beacon reason.
    #>
    param([Parameter(Mandatory)]$ErrorRecord, [string]$What = "the request")

    $f = [pscustomobject]@{ Kind = "network"; Status = 0; Message = "" }
    $ex = $ErrorRecord.Exception
    $resp = $null
    try { $resp = $ex.Response } catch { }
    $body = ""
    try { if ($ErrorRecord.ErrorDetails) { $body = "$($ErrorRecord.ErrorDetails.Message)" } } catch { }

    if ($resp) {
        try { $f.Status = [int]$resp.StatusCode } catch { }
    }

    if ($f.Status -eq 404) {
        $f.Kind = "not_found"
        $f.Message = "$What not found (GitHub answered 404)"
        return $f
    }

    $remaining = if ($resp) { Get-ResponseHeaderValue $resp "X-RateLimit-Remaining" } else { $null }
    if (($f.Status -eq 403 -or $f.Status -eq 429) -and ("$remaining" -eq "0" -or $f.Status -eq 429 -or $body -match '(?i)rate limit')) {
        $f.Kind = "rate_limited"
        $resetAt = $null
        $reset = Get-ResponseHeaderValue $resp "X-RateLimit-Reset"
        $retry = Get-ResponseHeaderValue $resp "Retry-After"
        try {
            if ($reset) { $resetAt = [DateTimeOffset]::FromUnixTimeSeconds([int64]$reset).LocalDateTime }
            elseif ($retry) { $resetAt = (Get-Date).AddSeconds([int]$retry) }
        } catch { }
        if ($resetAt) {
            $f.Message = "GitHub's download limit for your network is used up (resets at $($resetAt.ToString('HH:mm')))"
        } else {
            $f.Message = "GitHub's download limit for your network is used up (it resets within the hour)"
        }
        return $f
    }

    if ($f.Status -gt 0) {
        $f.Kind = "http"
        $detail = ""
        try { $detail = ($body | ConvertFrom-Json).message } catch { }
        $phrase = ""
        try { $phrase = "$($resp.ReasonPhrase)" } catch { }
        if (-not $phrase) { try { $phrase = "$($resp.StatusDescription)" } catch { } }
        $f.Message = "GitHub answered HTTP $($f.Status) $phrase for $What".Replace("  ", " ")
        if ($detail) { $f.Message += ": $detail" }
        return $f
    }

    # No response at all: DNS, refused, proxy, TLS, timeout. Keep the real message.
    $msg = "$($ex.Message)"
    if ($ex.InnerException -and $ex.InnerException.Message -and $msg -notlike "*$($ex.InnerException.Message)*") {
        $msg = "$msg ($($ex.InnerException.Message))"
    }
    $f.Message = "could not reach GitHub: $msg"
    return $f
}

function Get-IrisReleaseChecksum {
    <#
      The SHA-256 the release publishes as <asset>.sha256 (sha256sum format: "<hex>  <name>").
      Returns { Ok; Hash; Failure } -- Failure is a Get-GitHubFailure result when it could not be read.
    #>
    param([Parameter(Mandatory)][string]$Url)
    $r = [pscustomobject]@{ Ok = $false; Hash = $null; Failure = $null }
    try {
        $resp = Invoke-WebRequest -Uri $Url -UseBasicParsing -Headers @{ "User-Agent" = "iris-installer" } -TimeoutSec 30 -ErrorAction Stop
        $text = if ($resp.Content -is [byte[]]) { [System.Text.Encoding]::ASCII.GetString($resp.Content) } else { "$($resp.Content)" }
        if ($text -match '^\s*([0-9a-fA-F]{64})(\s|$)') {
            $r.Ok = $true
            $r.Hash = $Matches[1].ToLower()
        } else {
            $r.Failure = [pscustomobject]@{ Kind = "http"; Status = 200; Message = "$Url holds no SHA-256 digest" }
        }
    } catch {
        $r.Failure = Get-GitHubFailure -ErrorRecord $_ -What "the checksum file"
    }
    return $r
}

function Test-IrisChecksum {
    # Compare a downloaded file with the expected digest. Returns { Ok; Expected; Actual }.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Expected)
    $actual = (Get-FileHash -Algorithm SHA256 -Path $Path).Hash.ToLower()
    return [pscustomobject]@{ Ok = ($actual -eq $Expected.ToLower()); Expected = $Expected.ToLower(); Actual = $actual }
}

# --- Windows version gate (#195022) ------------------------------------------
#
# 2026-12-02: the desktop installer on a Windows 7 machine died inside the WebView2 bootstrapper
# with "The procedure entry point PackageIdFromFullName could not be located in the dynamic link
# library KERNEL32.dll". The CLI fails the same way: iris.exe is a Bun single-file binary, and Bun
# needs Windows 10 1809 (build 17763) or later. The loader refuses it before a line of our code runs,
# so the only place to say "this Windows is too old" is here, before anything is downloaded or
# written. The desktop installer (installer-hooks.nsh) applies the same floor.
#
# The build is the larger of [Environment]::OSVersion and the registry's CurrentBuildNumber.
# OSVersion can under-report for a host without a Windows 10 manifest (it then says 6.2.9200);
# it never over-reports, so the larger number is the true one. Nothing readable -> fail open: a
# failed read must never refuse a working machine.
#
# Who reaches this: Windows 7 with WMF 3-5.1 installed, Windows 8 (PS 3) and 8.1 (PS 4). Windows 7
# as shipped has PowerShell 2.0, which has no `irm`, so the one-liner fails before this file is even
# fetched; nothing in this file can change that. The function and the gate still use only PS 2.0
# syntax (no [pscustomobject], no -in, no [Parameter(Mandatory)] shorthand) so that they are never
# the reason an old shell cannot run them.
$script:IrisMinWindowsBuild = 17763

function Get-IrisWindowsSupport {
    param($Version, $RegistryBuild, [string]$ProductName)

    $build = 0
    if ($Version) { $build = [int]$Version.Build }
    $reg = 0
    if ($RegistryBuild) {
        if ([int]::TryParse("$RegistryBuild", [ref]$reg)) {
            if ($reg -gt $build) { $build = $reg }
        }
    }

    $name = $ProductName
    if (-not $name) {
        $name = "Windows"
        if ($Version) {
            $mm = "$($Version.Major).$($Version.Minor)"
            if ($Version.Major -eq 5) { $name = "Windows XP" }
            elseif ($mm -eq "6.0") { $name = "Windows Vista" }
            elseif ($mm -eq "6.1") { $name = "Windows 7" }
            elseif ($mm -eq "6.2") { $name = "Windows 8" }
            elseif ($mm -eq "6.3") { $name = "Windows 8.1" }
            elseif ($Version.Major -ge 10) { $name = "Windows 10" }
        }
    }

    $supported = ($build -le 0) -or ($build -ge $script:IrisMinWindowsBuild)
    return New-Object PSObject -Property @{ Supported = $supported; Build = $build; Name = $name }
}

# ─── Step 1: Download and install IRIS Code binary ────────────────────────────

Write-Host ""
Write-Host "IRIS Installer" -ForegroundColor Cyan
Write-Host "Code, SDK, Desktop App, Bridge" -ForegroundColor DarkGray
Write-Host ""

# Before anything else: is this Windows new enough to run IRIS at all? (#195022)
# IRIS_TEST_WINDOWS_VERSION (e.g. 6.1.7601) stands in for the OS in CI; the registry is then ignored.
if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
    $OsVersion = [Environment]::OSVersion.Version
    $OsRegBuild = $null
    $OsRegName = $null
    if ($env:IRIS_TEST_WINDOWS_VERSION) {
        $OsVersion = New-Object Version $env:IRIS_TEST_WINDOWS_VERSION
    } else {
        try {
            $cv = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -ErrorAction Stop
            $OsRegBuild = $cv.CurrentBuildNumber
            $OsRegName = $cv.ProductName
        } catch { }
    }
    $OsSupport = Get-IrisWindowsSupport -Version $OsVersion -RegistryBuild $OsRegBuild -ProductName $OsRegName
    if (-not $OsSupport.Supported) {
        Write-Host "IRIS needs Windows 10 (version 1809 or newer) or Windows 11." -ForegroundColor Red
        Write-Host "This computer runs $($OsSupport.Name) (build $($OsSupport.Build))."
        Write-Host ""
        Write-Host "Nothing was installed or changed. Upgrade Windows, or use IRIS from a newer computer." -ForegroundColor DarkGray
        Write-Host "System requirements: https://heyiris.io/download" -ForegroundColor DarkGray
        Send-InstallBeacon -EventType "install_failed" -Step "os_check" -Reason "os_unsupported"
        exit 1
    }
}

# Detect architecture
$Arch = if ([Environment]::Is64BitOperatingSystem) { "x64" } else {
    Write-Host "Error: 32-bit Windows is not supported." -ForegroundColor Red
    exit 1
}

$Target = "windows-$Arch"
$Filename = "$APP-$Target.zip"

Send-InstallBeacon -EventType "install_start"

# Determine version and download URL
#
# $ApiFallback is set when GitHub's API could not be asked (limit, network) and the pinned
# version is being fetched straight from the release instead. In that mode the API never
# confirmed the asset exists, so the published checksum is REQUIRED, not best-effort.
$ApiFallback = $false
if ($RequestedVersion) {
    $RequestedVersion = $RequestedVersion -replace "^v", ""
    $SpecificVersion = $RequestedVersion
    $Url = "$script:ReleaseBase/v$RequestedVersion/$Filename"

    # Verify the release exists AND actually carries this platform's asset.
    #
    # Checking only the tag page was not enough. A release is created before its assets
    # finish uploading, and this repo also publishes desktop-v* tags that contain no iris-*
    # binaries at all — so the tag can be perfectly real while $Filename is absent. The
    # download then 404s and the beacon reports it as `download / Not Found`, which reads as
    # a network problem rather than "that version has no Windows build".
    #
    # The no-VERSION branch below already resolved this by enumerating assets; the comment
    # there even names the client who hit it on 1.3.222. That fix was never applied to this
    # branch, so pinning a version kept the bug.
    $Rel = $null
    try {
        $Rel = Invoke-RestMethod -Uri "$script:GitHubApi/repos/FREELABEL/iris-opencode/releases/tags/v$RequestedVersion" -Headers (Get-GitHubHeaders) -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
    } catch {
        $Failure = Get-GitHubFailure -ErrorRecord $_ -What "release v$RequestedVersion"
        if ($Failure.Kind -eq "not_found") {
            Write-Host "Error: Release v$RequestedVersion not found" -ForegroundColor Red
            Write-Host "Available releases: $script:GitHubApi/repos/FREELABEL/iris-opencode/releases" -ForegroundColor DarkGray
            Send-InstallBeacon -EventType "install_failed" -Step "resolve_version" -Reason "not_found"
            exit 1
        }
        # NOT "not found". Say what happened, then get the release without the API.
        Write-Host "Could not ask GitHub about v${RequestedVersion}: $($Failure.Message)" -ForegroundColor Yellow
        Write-Host "Downloading it directly from the release instead (downloads are not subject to that limit);" -ForegroundColor DarkGray
        Write-Host "it will be checked against the SHA-256 the release publishes." -ForegroundColor DarkGray
        Send-InstallBeacon -EventType "install_api_fallback" -Step "resolve_version" -Reason $Failure.Kind
        $ApiFallback = $true
    }
    if ($Rel -and -not ($Rel.assets | Where-Object { $_.name -eq $Filename })) {
        Write-Host "Release v$RequestedVersion exists but has no $Filename." -ForegroundColor Red
        Write-Host "It may still be uploading, or that version shipped no Windows build." -ForegroundColor DarkGray
        Write-Host "Assets on that release: $(($Rel.assets | ForEach-Object { $_.name }) -join ', ')" -ForegroundColor DarkGray
        Send-InstallBeacon -EventType "install_failed" -Step "resolve_version" -Reason "asset $Filename absent from v$RequestedVersion"
        exit 1
    }
} else {
    # Do NOT use /releases/latest. Two problems, both observed in production:
    #
    #  1. It is REPO-WIDE. This repo publishes two series — v1.3.x (this CLI) and
    #     desktop-v1.18.x (the Tauri app). When a desktop release held the "latest" flag,
    #     /releases/latest returned a tag with zero iris-* binaries and `iris update` broke
    #     for the whole fleet (#182694). The bash installer was fixed for this; this file
    #     was not, so Windows kept the bug.
    #
    #  2. It does not check the release actually CONTAINS the asset. A release is created
    #     before its assets finish uploading, so hitting it mid-publish 404s. A client saw
    #     exactly that today: "iris upgrade 1.3.222 -> 404 Not Found".
    #
    # So: enumerate releases, keep bare vX.Y.Z tags (desktop-v* are excluded by the anchor),
    # skip drafts, and take the newest one that actually HAS this platform's asset.
    try {
        $Releases = Invoke-RestMethod -Uri "$script:GitHubApi/repos/FREELABEL/iris-opencode/releases?per_page=100" -Headers (Get-GitHubHeaders) -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
    } catch {
        # There is no version manifest outside the API, and the repo's own "latest" flag is
        # held by the DESKTOP series -- so without the API the newest CLI version cannot be
        # known. Say what happened and give the command that does not need the lookup.
        $Failure = Get-GitHubFailure -ErrorRecord $_ -What "the release list"
        Write-Host "Could not look up the newest IRIS release: $($Failure.Message)" -ForegroundColor Red
        Write-Host "Finding the newest version needs GitHub's API; downloading a known version does not." -ForegroundColor DarkGray
        Write-Host "Pick the newest v1.x version from $script:GitHubApi/repos/FREELABEL/iris-opencode/releases and run:" -ForegroundColor DarkGray
        Write-Host '  $env:VERSION=''<version>''; irm https://heyiris.io/install-code.ps1 | iex' -ForegroundColor Cyan
        if ($Failure.Kind -eq "rate_limited") {
            Write-Host "Or wait until the limit resets, or set `$env:GITHUB_TOKEN to a GitHub token and re-run." -ForegroundColor DarkGray
        }
        Send-InstallBeacon -EventType "install_failed" -Step "resolve_version" -Reason $Failure.Kind
        exit 1
    }
    # The HIGHEST version with this platform's asset, not the first listed (#188596): GitHub
    # lists a release by its tag's commit date, so v1.5.0 (the v2 engine) sat below v1.3.355.
    $Chosen = $Releases |
        Where-Object { -not $_.draft -and $_.tag_name -match '^v\d+\.\d+\.\d+$' -and ($_.assets | Where-Object { $_.name -eq $Filename }) } |
        Sort-Object { [version]($_.tag_name.Substring(1)) } -Descending |
        Select-Object -First 1
    if (-not $Chosen) {
        Write-Host "No published release contains $Filename yet." -ForegroundColor Red
        Write-Host "A release may still be uploading  -  try again shortly." -ForegroundColor DarkGray
        Send-InstallBeacon -EventType "install_failed" -Step "resolve_version" -Reason "no_release_with_asset"
        exit 1
    }
    $SpecificVersion = $Chosen.tag_name -replace "^v", ""
    # Pin the URL to the resolved tag rather than /latest/, so the version we announce and
    # the bytes we download can never come from two different releases.
    $Url = "$script:ReleaseBase/$($Chosen.tag_name)/$Filename"
}

# ─── Invoke-IrisDownload must be DEFINED BEFORE the top-level call below ──────
#
# PowerShell does not hoist functions. `irm … | iex` parses the whole script and then
# executes it top to bottom, so a function called at top level before its `function`
# statement has run does not exist yet. This one was defined at line 423 and called at
# line 165, and every Windows CLI install failed with:
#
#     The term 'Invoke-IrisDownload' is not recognized as the name of a cmdlet
#
# which the caller's catch reported as a DOWNLOAD failure — so the beacons blamed the
# network. Introduced by cf6bd05591, the commit that added the progress line.
#
# Anything called at top level belongs above the first top-level statement that uses it.
# The two calls inside functions (Install-IrisDaemonSource) were always fine: those run
# when the function is invoked, which is after every definition.

function Invoke-IrisDownload {
    <#
      A download that SAYS SOMETHING WHILE IT RUNS.

      The installer silenced PowerShell's own progress bar because, on PS 5.1, Write-Progress
      repaints per byte and makes a download roughly ten times slower -- true, and it left a
      multi-megabyte fetch printing nothing at all. Measured 2026-09-22 on a client's Windows
      machine: the install worked, took minutes, looked hung, and was reported as stuck. A
      silent slow step and a hung one are indistinguishable, and the person watching picks the
      worse reading every time.

      So this streams the body itself and prints its own line -- no Write-Progress, none of its
      cost. It returns a RESULT rather than throwing: a failure here is the caller's to report,
      and a half-written file is removed so a retry cannot resume onto garbage.
    #>
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$OutFile,
        [string]$Label = "Downloading"
    )

    $result = [pscustomobject]@{ Ok = $false; Bytes = 0; Reason = $null; Status = 0 }
    # Redirected output (a piped install, CI) must not receive a carriage-return repaint per
    # tick — it would arrive as one unreadable line. There, print a line every few seconds.
    $live = $false
    try { $live = -not [Console]::IsOutputRedirected } catch { $live = $false }

    $client = $null; $resp = $null; $in = $null; $out = $null
    try {
        Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromMinutes(30)
        $client.DefaultRequestHeaders.Add("User-Agent", "iris-installer")

        # ResponseHeadersRead: start writing as bytes arrive rather than buffering it all first.
        $resp = $client.GetAsync($Url, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        if (-not $resp.IsSuccessStatusCode) {
            $result.Status = [int]$resp.StatusCode
            throw "HTTP $([int]$resp.StatusCode) $($resp.ReasonPhrase)"
        }

        $total = $resp.Content.Headers.ContentLength    # $null when the server sends chunked
        $in  = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $out = [System.IO.File]::Create($OutFile)

        $buffer = [byte[]]::new(128KB)
        $done = 0L
        $started = Get-Date
        $lastTick = [datetime]::MinValue
        $tick = if ($live) { [TimeSpan]::FromMilliseconds(200) } else { [TimeSpan]::FromSeconds(3) }

        while (($read = $in.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $out.Write($buffer, 0, $read)
            $done += $read
            if (((Get-Date) - $lastTick) -ge $tick) {
                $lastTick = Get-Date
                $mb = [math]::Round($done / 1MB, 1)
                if ($total) {
                    # A percentage is only printed when a total was actually declared. Inventing
                    # one from a guess is how a progress bar comes to sit at 99% for a minute.
                    $totalMb = [math]::Round($total / 1MB, 1)
                    $pct = [math]::Floor(($done / $total) * 100)
                    $line = "  $Label  $mb MB / $totalMb MB  $pct%"
                } else {
                    $line = "  $Label  $mb MB"
                }
                if ($live) { Write-Host "`r$line".PadRight(64) -NoNewline -ForegroundColor DarkGray }
                else { Write-Host $line -ForegroundColor DarkGray }
            }
        }
        $out.Close(); $out = $null

        $secs = [math]::Max(1, [int]((Get-Date) - $started).TotalSeconds)
        $mb = [math]::Round($done / 1MB, 1)
        if ($live) { Write-Host "`r".PadRight(66) -NoNewline }
        Write-Host "`r  $Label  $mb MB in ${secs}s" -ForegroundColor DarkGray

        $result.Ok = $true
        $result.Bytes = $done
        return $result
    } catch {
        $result.Reason = "$_"
        return $result
    } finally {
        if ($out) { try { $out.Close() } catch {} }
        if ($in) { try { $in.Dispose() } catch {} }
        if ($resp) { try { $resp.Dispose() } catch {} }
        if ($client) { try { $client.Dispose() } catch {} }
        # No half-written file: the next run must not mistake a truncated zip for a download.
        if (-not $result.Ok -and (Test-Path $OutFile)) { Remove-Item -Force $OutFile -ErrorAction SilentlyContinue }
    }
}

# Create install directory
New-Item -ItemType Directory -Force -Path $INSTALL_DIR | Out-Null

if (Test-Path "$INSTALL_DIR\iris.exe") {
    Write-Host "Updating IRIS Code to $SpecificVersion..." -ForegroundColor DarkGray
} else {
    Write-Host "Installing IRIS Code version: $SpecificVersion" -ForegroundColor DarkGray
}

# Download
$TmpDir = Join-Path $env:TEMP "iris_install_$(Get-Random)"
New-Item -ItemType Directory -Force -Path $TmpDir | Out-Null
$ZipPath = Join-Path $TmpDir $Filename

# The checksum first: it is tiny, and in fallback mode its 404 is the first word on whether
# this version exists at all.
$Checksum = Get-IrisReleaseChecksum -Url "$Url.sha256"
if (-not $Checksum.Ok -and $ApiFallback) {
    # Without the API nothing has confirmed this release; the checksum is the only proof the
    # bytes are the release's. Refuse rather than install something unverified.
    $f = $Checksum.Failure
    if ($f.Kind -eq "not_found") {
        Write-Host "Error: Release v$SpecificVersion not found, or it publishes no $Filename.sha256 to verify against." -ForegroundColor Red
        Write-Host "  Checked: $Url.sha256" -ForegroundColor DarkGray
        Write-Host "  Available releases: $script:GitHubApi/repos/FREELABEL/iris-opencode/releases" -ForegroundColor DarkGray
    } else {
        Write-Host "Error: could not download the checksum for v${SpecificVersion}: $($f.Message)" -ForegroundColor Red
    }
    Write-Host "  GitHub's API could not confirm this release either, so nothing was installed." -ForegroundColor DarkGray
    Send-InstallBeacon -EventType "install_failed" -Step "checksum" -Reason $f.Kind
    Remove-Item -Recurse -Force $TmpDir -ErrorAction SilentlyContinue
    exit 1
}

try {
    $dl = Invoke-IrisDownload -Url $Url -OutFile $ZipPath -Label "Downloading iris"
    if (-not $dl.Ok) { throw $dl.Reason }
} catch {
    Write-Host " failed." -ForegroundColor Red
    $DlReason = if ($dl -and $dl.Status -eq 404) { "not_found" } elseif ($dl -and $dl.Status -gt 0) { "http_$($dl.Status)" } else { "network" }
    Send-InstallBeacon -EventType "install_failed" -Step "download" -Reason "$DlReason $_"
    Write-Host "Download URL: $Url" -ForegroundColor DarkGray
    if ($DlReason -eq "not_found") {
        Write-Host "Error: v$SpecificVersion has no $Filename (GitHub answered 404)" -ForegroundColor Red
    } else {
        Write-Host "Error: $_" -ForegroundColor Red
    }
    Remove-Item -Recurse -Force $TmpDir -ErrorAction SilentlyContinue
    exit 1
}

# Verify against the published SHA-256 (#185158 brought this to the bash installer; #194969
# here). A release from before checksums existed has none: reported, not silently skipped.
if ($Checksum.Ok) {
    $Check = Test-IrisChecksum -Path $ZipPath -Expected $Checksum.Hash
    if (-not $Check.Ok) {
        Write-Host "Error: CHECKSUM MISMATCH - refusing to install." -ForegroundColor Red
        Write-Host "  expected $($Check.Expected)" -ForegroundColor DarkGray
        Write-Host "  actual   $($Check.Actual)" -ForegroundColor DarkGray
        Write-Host "  These bytes are not the ones this release published. Do not use them." -ForegroundColor DarkGray
        Send-InstallBeacon -EventType "install_failed" -Step "checksum" -Reason "checksum_mismatch"
        Remove-Item -Recurse -Force $TmpDir -ErrorAction SilentlyContinue
        exit 1
    }
    Write-Host "  checksum verified (sha256 $($Check.Actual))" -ForegroundColor DarkGray
} elseif ($Checksum.Failure.Kind -eq "not_found") {
    Write-Host "  no checksum published for this release - integrity NOT verified" -ForegroundColor DarkGray
} else {
    Write-Host "  could not fetch the checksum ($($Checksum.Failure.Message)) - integrity NOT verified" -ForegroundColor Yellow
}

# Extract
try {
    Expand-Archive -Path $ZipPath -DestinationPath $TmpDir -Force

    # Find the iris binary (could be iris.exe or just iris)
    $Binary = Get-ChildItem -Path $TmpDir -Filter "iris*" -File | Where-Object { $_.Name -match "^iris(\.exe)?$" } | Select-Object -First 1
    if (-not $Binary) {
        Write-Host "Error: iris binary not found in archive." -ForegroundColor Red
        Remove-Item -Recurse -Force $TmpDir -ErrorAction SilentlyContinue
        exit 1
    }

    # Windows LOCKS a running executable: it cannot be deleted or overwritten. `iris upgrade`
    # shells out to this script FROM iris.exe, so the destination is ALWAYS in use during a
    # self-update and this Copy-Item failed with "being used by another process" — every
    # time, for every Windows user. The upgrade reported failure and left them pinned to
    # whatever version they first installed. Found on a client's machine 2026-08-28, stuck on
    # v1.3.207 while v1.3.220 was current (#182741).
    #
    # The Unix path a few files over already handles this with `rm -f` before the move, which
    # works because unlinking a running binary is legal on POSIX. It is not on Windows.
    # Windows DOES allow RENAMING a running image — the process keeps executing from the
    # renamed file — which frees the name so a fresh binary can be written.
    $Dest = Join-Path $INSTALL_DIR "iris.exe"

    # Sweep leftovers from previous upgrades. These are only deletable once the process that
    # held them has exited, so failures here are expected and must never abort an install.
    Get-ChildItem -Path $INSTALL_DIR -Filter "iris.exe.old-*" -File -ErrorAction SilentlyContinue |
        ForEach-Object { Remove-Item -Force $_.FullName -ErrorAction SilentlyContinue }

    if (Test-Path $Dest) {
        $StaleName = "iris.exe.old-$(Get-Random)"
        try {
            Rename-Item -Path $Dest -NewName $StaleName -Force -ErrorAction Stop
        } catch {
            Write-Host "Error: could not move the running iris.exe aside: $_" -ForegroundColor Red
            Write-Host "Close any open IRIS windows and run the upgrade again." -ForegroundColor Yellow
            Send-InstallBeacon -EventType "install_failed" -Step "rename_locked_binary" -Reason "$_"
            Remove-Item -Recurse -Force $TmpDir -ErrorAction SilentlyContinue
            exit 1
        }
    }

    # THE RENAME ABOVE IS NOT THE WHOLE STORY. It only runs when Test-Path saw a file, and
    # the lock can land on the COPY instead: the daemon respawns between the two statements,
    # an antivirus scanner opens the freshly-renamed image, or a second shell is mid-install.
    # Observed on a client machine as
    #     extract | The process cannot access the file 'C:\Users\...\.iris\bin...
    # reported at step `extract`, because this Copy-Item sits inside that try block.
    #
    # So retry, and treat a locked destination the same way the rename does — move it aside
    # and try again. Sleeping is the whole fix for a scanner holding a handle for a second.
    $copied = $false
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        try {
            Copy-Item -Path $Binary.FullName -Destination $Dest -Force -ErrorAction Stop
            $copied = $true
            break
        } catch {
            if ($attempt -eq 4) { throw }
            if (Test-Path $Dest) {
                try { Rename-Item -Path $Dest -NewName "iris.exe.old-$(Get-Random)" -Force -ErrorAction Stop } catch {}
            }
            Start-Sleep -Milliseconds (400 * $attempt)
        }
    }
    if (-not $copied) { throw "could not write $Dest after 4 attempts" }
} catch {
    Send-InstallBeacon -EventType "install_failed" -Step "extract" -Reason "$_"
    Write-Host "Error extracting archive: $_" -ForegroundColor Red
    Remove-Item -Recurse -Force $TmpDir -ErrorAction SilentlyContinue
    exit 1
}

Remove-Item -Recurse -Force $TmpDir -ErrorAction SilentlyContinue

# --- Post-install read-back: did we install THE PRODUCT, or just a file? -----
#
# A GREEN EXIT IS NOT A LANDING. Until now nothing in this script ever ran the binary it
# had just written, so "IRIS Code installed" was a claim about Copy-Item, not about a
# working CLI. Its only check was `Test-Path "$INSTALL_DIR\iris.exe"`  -  the same
# path.exists() that cli.rs documents as unable to fail, because a 216-module platform CLI
# and a core-only sidecar are the same answer to it.
#
# The bash installer grew this check as #185159 (42e196d31). This is the same check for
# Windows, which had the same gap and less coverage: the desktop app overwrote the user's
# CLI with its own bundled opencode sidecar for two weeks (#183738) and nothing in either
# installer could have told the difference.
#
# Matched on stdout AND stderr joined (Out-String over 2>&1), deliberately: the real CLI
# prints help to stdout and the upstream sidecar prints it to stderr, so a stdout-only
# check would pass today for a reason unrelated to what is being asked.
function Test-InstalledCli {
    param([Parameter(Mandatory = $true)][string]$BinPath)

    if (-not (Test-Path $BinPath)) {
        Write-Host "Install failed: nothing at $BinPath" -ForegroundColor Red
        Write-Host "  The copy step reported success but left no binary." -ForegroundColor DarkGray
        return $false
    }

    $help = ""
    try {
        $help = (& $BinPath --help 2>&1 | Out-String)
    } catch {
        $help = ""
    }

    if ([string]::IsNullOrWhiteSpace($help)) {
        Write-Host "Install failed: the installed binary produced no output at all." -ForegroundColor Red
        Write-Host "  It is present but will not run. A truncated download, a blocked" -ForegroundColor DarkGray
        Write-Host "  executable, or a missing runtime all look like this." -ForegroundColor DarkGray
        return $false
    }

    # Two independent markers, so renaming one command group cannot condemn a healthy install.
    if (($help -match '(?i)atlas') -and ($help -match '(?i)bloq')) {
        return $true
    }

    Write-Host "Install failed: the binary at $BinPath runs, but it is NOT the IRIS platform CLI." -ForegroundColor Red
    Write-Host "  It is missing the platform command surface (no atlas, no bloq)." -ForegroundColor DarkGray
    Write-Host "  This is almost always the desktop app's bundled sidecar written over your CLI." -ForegroundColor DarkGray
    Write-Host "  Report it against bug #183738 and do not use this binary." -ForegroundColor DarkGray
    return $false
}

# Ask the path what it is now, BEFORE telling the user it is installed.
if (-not (Test-InstalledCli -BinPath $Dest)) {
    Send-InstallBeacon -EventType "install_failed" -Step "verify_installed_cli" -Reason "post-install read-back rejected the binary at $Dest"
    exit 1
}

Write-Step "1/5" "IRIS Code" "installed"

# ─── Step 2: SDK (built-in) ──────────────────────────────────────────────────

# Preserve existing .env from previous installs
$SdkDir = "$IRIS_DIR\sdk"
if (-not (Test-Path $SdkDir)) {
    New-Item -ItemType Directory -Force -Path $SdkDir | Out-Null
}
Write-Step "2/5" "IRIS SDK" "built-in" "(no PHP required)"

# ─── Step 3: Desktop App ─────────────────────────────────────────────────────
Write-StepSkipped "3/5" "IRIS App" "skipped (coming soon for Windows)"

# ─── Step 4: MCP Configuration ───────────────────────────────────────────────

$McpConfig = "$IRIS_DIR\mcp.json"
if (Test-Path $McpConfig) {
    Write-Step "4/5" "MCP Config" "already configured"
} else {
    $McpJson = @'
{
  "mcpServers": {
    "iris-local": {
      "_comment": "Local IRIS tools - filesystem, SDK, project setup",
      "command": "iris",
      "args": ["mcp", "serve"],
      "enabled": false
    },
    "iris-platform": {
      "_comment": "Remote IRIS platform - agents, integrations, workflows",
      "type": "remote",
      "url": "https://heyiris.io/api/mcp",
      "enabled": false
    }
  }
}
'@
    Set-Content -Path $McpConfig -Value $McpJson -Encoding UTF8
    Write-Step "4/5" "MCP Config" "scaffolded"
    Write-Muted "Config at ~\.iris\mcp.json (enable when MCP servers are ready)"
}

# ─── Fetching the daemon WITHOUT git ─────────────────────────────────────────
#
# Git was a hard install prerequisite and it was only ever moving bytes:
# `git clone` on first install, `git pull` on update. Nothing read the history,
# nothing used a submodule, nothing needed a working tree. A client without Git
# got Step 5 skipped entirely — no Hive node — for a capability they never used.
#
# GitHub serves the same tree as a zip over plain HTTPS, so the dependency goes.
#
# NOTE Git is still required AT RUNTIME by two features — reference-repo indexing
# and exchange/bounty tasks. Removing it from the installer does not remove it from
# the product; it stops it blocking an install that would otherwise work fine. Those
# two paths name Git themselves when it is missing.
function Install-IrisDaemonSource {
    param(
        [Parameter(Mandatory)][string]$BridgeDir,
        [string]$Url = "https://github.com/FREELABEL/iris-daemon/archive/refs/heads/main.zip"
    )

    $result = [pscustomobject]@{ Ok = $false; Updated = $false; Reason = $null }

    # State that belongs to the MACHINE, not the repo. An update must not eat it.
    # Measured on a real install: .git (from the old clone-based installs),
    # daemon.log, node_modules, test-results.
    $preserve = @('node_modules', 'daemon.log', 'bridge.log', 'test-results', '.git', '.env')

    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("iris-daemon-" + [guid]::NewGuid().ToString("N"))
    $zip = "$tmp.zip"
    try {
        New-Item -ItemType Directory -Path $tmp -Force -ErrorAction Stop | Out-Null

        # DOWNLOAD AND EXTRACT TO A TEMP DIR FIRST, then move into place.
        # `git clone` failing halfway left a partial bridge directory behind that the
        # next run treated as installed — "already installed, updating..." over a tree
        # with no daemon.js. Staging means a failed download leaves the existing
        # install exactly as it was.
        $dl = Invoke-IrisDownload -Url $Url -OutFile $zip -Label "Downloading Hive daemon"
        if (-not $dl.Ok) { throw $dl.Reason }
        Write-Host "  Unpacking..." -ForegroundColor DarkGray
        Expand-Archive -Path $zip -DestinationPath $tmp -Force -ErrorAction Stop

        # GitHub wraps the tree in one directory named <repo>-<branch>.
        $root = Get-ChildItem -Path $tmp -Directory | Select-Object -First 1
        if (-not $root) { throw "the archive contained no directory" }

        # Refuse an archive that is not the daemon rather than overwriting a working
        # install with whatever was served. A 200 that returns an error page is still a 200.
        if (-not (Test-Path (Join-Path $root.FullName "daemon.js"))) {
            throw "the downloaded archive has no daemon.js  -  refusing to overwrite the install"
        }

        # The exact commit: GitHub stores it as the zip's archive comment, the last bytes of the
        # file. Recorded so `iris hive doctor` can say what this node runs (#191480).
        $commit = $null
        try {
            $bytes = [System.IO.File]::ReadAllBytes($zip)
            $n = [Math]::Min(256, $bytes.Length)
            $tail = [System.Text.Encoding]::ASCII.GetString($bytes, $bytes.Length - $n, $n)
            if ($tail -match '([0-9a-f]{40})\s*$') {
                $commit = $Matches[1]
                Set-Content -Path (Join-Path $root.FullName ".iris-commit") -Value $commit -Encoding ascii
            }
        } catch { }

        # The manifest the daemon reads to report its commit (#191614). Without it a Windows node
        # showed "commit unknown" forever, and `iris daemon update` could not tell the shipped
        # files from local edits (#192109). Hashed from the ARCHIVE, before this machine's runtime
        # files are copied in, by the daemon's own hashTree, so the paths and exclusions are
        # exactly what the daemon checks.
        if ($commit -and (Get-Command node -ErrorAction SilentlyContinue)) {
            $js = @'
const [dir, commit, source] = process.argv.slice(1)
const vm = require(dir + '/lib/version-manifest')
const manifest = { schema: 1, commit, installed_at: new Date().toISOString(), source, files: vm.hashTree(dir) }
require('fs').writeFileSync(dir + '/' + vm.MANIFEST_NAME, JSON.stringify(manifest, null, 2) + '\n')
'@
            try { & node -e $js $root.FullName $commit $Url 2>$null } catch { }
        }

        $result.Updated = Test-Path (Join-Path $BridgeDir "daemon.js")
        New-Item -ItemType Directory -Path $BridgeDir -Force -ErrorAction Stop | Out-Null

        # A .git left by an old clone-based install describes a commit these files no longer are,
        # and `iris daemon update` trusts .git over the manifest: it reported that old commit and
        # hundreds of "local changes" on a real node. Moved aside (kept), never deleted.
        $staleGit = Join-Path $BridgeDir ".git"
        if (Test-Path $staleGit) {
            $backup = "$BridgeDir.git-" + (Get-Date -Format "yyyyMMdd-HHmmss")
            Move-Item -Path $staleGit -Destination $backup -Force -ErrorAction SilentlyContinue
            if (-not (Test-Path $staleGit)) { Write-Host "  Moved the old git checkout aside: $backup" -ForegroundColor DarkGray }
        }

        # Remove only the files the repo owns; leave preserved entries untouched.
        Get-ChildItem -Path $BridgeDir -Force -ErrorAction SilentlyContinue | Where-Object {
            $preserve -notcontains $_.Name
        } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue

        Copy-Item -Path (Join-Path $root.FullName "*") -Destination $BridgeDir -Recurse -Force -ErrorAction Stop

        $result.Ok = $true
        return $result
    } catch {
        $result.Reason = $_.Exception.Message
        return $result
    } finally {
        Remove-Item -Path $tmp -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -Path $zip -Force -ErrorAction SilentlyContinue
    }
}

# ─── Autostart: keep the node alive across reboots (#184597, FIX 3) ──────────
#
# WHAT WAS WRONG. macOS registers a real LaunchAgent — RunAtLoad so the daemon
# starts at login, KeepAlive so it comes back if it dies. Windows registered
# NOTHING: install.ps1 contained zero references to schtasks, Register-ScheduledTask,
# the Startup folder or the Run key. A Windows node therefore worked until the first
# reboot and was then silently gone, which reads as "the product is flaky" rather
# than "nothing ever asked it to start".
#
# WHY A SCHEDULED TASK AND NOT THE RUN KEY. The Run key is simpler and needs no
# elevation, but it only launches once and never restarts a crashed process — it
# mirrors RunAtLoad and drops KeepAlive. A per-user scheduled task gives both. The
# Run key remains the FALLBACK for machines where the ScheduledTasks module is
# absent, and when it is used the summary says which one you got, because "it will
# restart if it crashes" is a promise the fallback cannot keep.
#
# NEVER ELEVATED. The plist this mirrors carries a comment — "user-level ONLY,
# never /Library/LaunchDaemons" — because a compromised agent should reach no
# further than the user's own home. So: no -RunLevel Highest, no HKLM, no
# system-wide task store. A task that needs admin to install is also a task most
# clients simply will not have, and an installer that demands elevation for an
# optional convenience is one people stop running.

function Register-IrisAutostart {
    param(
        [Parameter(Mandatory)][string]$DaemonCmd,   # full path to iris-daemon.cmd
        [string]$TaskName = "IRIS Hive Node"
    )

    # Returns a result object rather than writing output or throwing: the caller
    # decides how to report, and the FINAL summary needs the reason. Swallowing the
    # failure here is exactly the #184597 shape — a skip nobody hears about.
    $result = [pscustomobject]@{ Ok = $false; Method = $null; Reason = $null }

    if (-not (Test-Path $DaemonCmd)) {
        $result.Reason = "the daemon launcher was not installed, so there is nothing to start"
        return $result
    }

    # 1. Preferred: a per-user scheduled task (at logon + restart on failure).
    if (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue) {
        try {
            # Idempotent: re-running the installer must replace, never duplicate.
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue

            $action   = New-ScheduledTaskAction -Execute $DaemonCmd -Argument "start"
            $trigger  = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
            # RestartCount/RestartInterval are the KeepAlive equivalent. StartWhenAvailable
            # covers a machine that was asleep at the scheduled moment.
            $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries `
                                                    -DontStopIfGoingOnBatteries `
                                                    -StartWhenAvailable `
                                                    -RestartCount 3 `
                                                    -RestartInterval (New-TimeSpan -Minutes 1) `
                                                    -ExecutionTimeLimit (New-TimeSpan -Seconds 0)
            # -User without -RunLevel Highest => runs as this user, no elevation prompt.
            Register-ScheduledTask -TaskName $TaskName `
                                   -Action $action `
                                   -Trigger $trigger `
                                   -Settings $settings `
                                   -User $env:USERNAME `
                                   -Description "Starts the IRIS Hive compute node at logon and restarts it if it stops." `
                                   -Force -ErrorAction Stop | Out-Null

            $result.Ok = $true
            $result.Method = "scheduled-task"
            return $result
        } catch {
            # Fall through to the Run key. Keep the reason: if the fallback also fails,
            # the user should see why the better option was not used.
            $result.Reason = $_.Exception.Message
        }
    } else {
        $result.Reason = "the ScheduledTasks module is not available"
    }

    # 2. Fallback: HKCU Run key. Starts at logon, does NOT restart on crash.
    try {
        $runKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
        if (-not (Test-Path $runKey)) { New-Item -Path $runKey -Force -ErrorAction Stop | Out-Null }
        Set-ItemProperty -Path $runKey -Name "IRISHiveNode" -Value "`"$DaemonCmd`" start" -ErrorAction Stop
        $result.Ok = $true
        $result.Method = "run-key"
        return $result
    } catch {
        $result.Reason = "$($result.Reason); and the Run key could not be written: $($_.Exception.Message)".TrimStart('; ')
        return $result
    }
}

# ─── Step 5: Agent Bridge ────────────────────────────────────────────────────

$HasNode = Get-Command node -ErrorAction SilentlyContinue
# NOTE: no $HasGit gate any more. Git was only ever used to `clone`/`pull` the daemon;
# the installer now fetches an HTTPS archive, so a machine without Git installs fine.
# (The telemetry beacon still reports has_git — knowing who HAS it is useful, because
# reference-repo indexing and exchange tasks do still need it at runtime.)
$BridgeDir = "$IRIS_DIR\bridge"

# #184597 — remember whether the bridge was skipped, so the FINAL summary can tell the truth.
# Without this the skip was announced once in DarkGray, then the install printed
# "installed successfully!" in green and told the user to run `iris-daemon start` — a command
# that cannot work, because the thing it needs is exactly what was skipped. A client lost two
# hours to that sequence: the installer said it worked, so the missing daemon looked like a
# broken product rather than an unmet prerequisite.
$BridgeSkippedReason = $null
# Same reasoning as above, for autostart: a node that will not come back after a
# reboot must not be reported as a node that will.
$AutostartFailedReason = $null

if (-not $HasNode) {
    Write-StepSkipped "5/5" "Agent Bridge" "skipped (Node.js not found)"
    Send-InstallBeacon -EventType "install_step_skipped" -Step "agent_bridge" -Reason "node_missing"
    Write-Muted "Install Node.js to enable: https://nodejs.org"
    $BridgeSkippedReason = "Node.js is not installed (https://nodejs.org)"
} else {
    # NO GIT. One code path for install and update — the old one had two, and the
    # update branch ran `git pull` inside a directory the install branch had created
    # with `git clone`, so a client whose clone half-failed got "already installed,
    # updating..." forever over a tree with no daemon in it.
    $Fetch = Install-IrisDaemonSource -BridgeDir $BridgeDir
    $BridgeUpdated = $Fetch.Updated
    if (-not $Fetch.Ok) {
        Write-StepSkipped "5/5" "Agent Bridge" "could not download"
        Write-Muted $Fetch.Reason
        $BridgeSkippedReason = "the daemon could not be downloaded ($($Fetch.Reason))"
    } else {
        Push-Location $BridgeDir
        # Minutes on a cold cache, and --silent prints nothing at all. Say what is happening,
        # for the same reason the download now does.
        Write-Host "  Installing daemon dependencies (a minute on a first install)..." -ForegroundColor DarkGray
        # npm.cmd, never bare `npm` (2026-12-01, a client's Windows 11 machine). From PowerShell,
        # `npm` resolves to npm.ps1, which the default execution policy (Restricted / AllSigned)
        # refuses to run. The error went to 2>$null, so the daemon was installed with no
        # node_modules, never started, and nothing said why. The .cmd shim is not a script
        # PowerShell polices. And check the result instead of assuming it.
        $NpmCmd = (Get-Command npm.cmd -ErrorAction SilentlyContinue).Source
        if (-not $NpmCmd) { $NpmCmd = "npm.cmd" }
        $npmOut = & $NpmCmd install --omit=dev --no-audit --no-fund 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Host "  Daemon dependencies did not install (npm exit $LASTEXITCODE):" -ForegroundColor Yellow
            $npmOut | Select-Object -Last 8 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
            Write-Host "  Retry by hand: cd `"$BridgeDir`"; npm.cmd install --omit=dev" -ForegroundColor DarkGray
            Send-InstallBeacon -EventType "install_step_failed" -Step "daemon_deps" -Reason "npm exit $LASTEXITCODE"
        }
        Pop-Location
    }

    if (Test-Path "$BridgeDir\index.js") {
        # Create iris-bridge.cmd wrapper
        $BridgeCmdContent = @"
@echo off
setlocal
set BRIDGE_DIR=%USERPROFILE%\.iris\bridge

if "%1"=="start" (
    start /b node "%BRIDGE_DIR%\index.js" > "%BRIDGE_DIR%\bridge.log" 2>&1
    echo Bridge starting on http://localhost:3200
    goto :eof
)
if "%1"=="stop" (
    for /f "tokens=5" %%a in ('netstat -aon ^| findstr :3200 ^| findstr LISTENING') do taskkill /PID %%a /F >nul 2>&1
    echo Stopped.
    goto :eof
)
if "%1"=="status" (
    netstat -aon | findstr :3200 | findstr LISTENING >nul 2>&1
    if errorlevel 1 (echo Not running) else (echo Running)
    goto :eof
)
if "%1"=="logs" (
    type "%BRIDGE_DIR%\bridge.log"
    goto :eof
)
echo Usage: iris-bridge {start^|stop^|status^|logs}
"@
        Set-Content -Path "$INSTALL_DIR\iris-bridge.cmd" -Value $BridgeCmdContent -Encoding ASCII

        # Create iris-daemon.cmd wrapper
        $DaemonCmdContent = @"
@echo off
setlocal
set BRIDGE_DIR=%USERPROFILE%\.iris\bridge
set DAEMON_LOG=%BRIDGE_DIR%\daemon.log

if "%1"=="start" (
    start /b node "%BRIDGE_DIR%\daemon.js" > "%DAEMON_LOG%" 2>&1
    echo Hive daemon starting. Your machine is now a compute node.
    goto :eof
)
if "%1"=="stop" (
    for /f "tokens=2" %%a in ('tasklist /fi "windowtitle eq iris-daemon" /fo list ^| findstr PID') do taskkill /PID %%a /F >nul 2>&1
    echo Stopped.
    goto :eof
)
if "%1"=="status" (
    node "%BRIDGE_DIR%\daemon.js" --status 2>nul || echo Not running. Start with: iris-daemon start
    goto :eof
)
if "%1"=="share" (
    node "%BRIDGE_DIR%\daemon.js" --share %2 %3 %4
    goto :eof
)
if "%1"=="unshare" (
    node "%BRIDGE_DIR%\daemon.js" --unshare
    goto :eof
)
if "%1"=="logs" (
    type "%DAEMON_LOG%"
    goto :eof
)
if "%1"=="register" (
    echo Register via: iris-login
    echo Then run: iris-daemon start
    goto :eof
)
echo Usage: iris-daemon {start^|stop^|status^|share^|unshare^|register^|logs}
"@
        Set-Content -Path "$INSTALL_DIR\iris-daemon.cmd" -Value $DaemonCmdContent -Encoding ASCII

        if ($BridgeUpdated) {
            Write-Step "5/5" "Agent Bridge" "updated"
        } else {
            Write-Step "5/5" "Agent Bridge" "installed"
        }
        Write-Muted "Bridge: iris-bridge start|stop|status"
        Write-Muted "Daemon: iris-daemon start|stop|status|register (Hive compute node)"

        # Register autostart so the node survives a reboot (#184597 FIX 3).
        $Autostart = Register-IrisAutostart -DaemonCmd "$INSTALL_DIR\iris-daemon.cmd"
        if ($Autostart.Ok) {
            if ($Autostart.Method -eq 'scheduled-task') {
                Write-Muted "Autostart: registered (starts at logon, restarts if it stops)"
            } else {
                # Say which one you got. "It restarts if it crashes" is a promise the
                # Run key cannot keep, and a summary that implies it would be lying.
                Write-Muted "Autostart: registered via the Run key (starts at logon; will NOT restart if it stops)"
            }
            Send-InstallBeacon -EventType "install_step_ok" -Step "autostart" -Reason $Autostart.Method
        } else {
            $AutostartFailedReason = $Autostart.Reason
            Send-InstallBeacon -EventType "install_step_skipped" -Step "autostart" -Reason "register_failed"
        }
    }
}

# ─── iris-login.cmd ──────────────────────────────────────────────────────────

$LoginScript = @'
<# IRIS Login  -  Windows #>
param(
    [string]$Token = "",
    [string]$UserId = "",
    [switch]$Help,
    [Parameter(Position=0)][string]$Action = ""
)
$ErrorActionPreference = "Stop"
$IRIS_DIR = "$env:USERPROFILE\.iris"
$SDK_ENV = "$IRIS_DIR\sdk\.env"
$CONFIG_JSON = "$IRIS_DIR\config.json"
$API_BASE = "https://raichu.heyiris.io"

# BOM-free UTF-8 writer (PS 5.1 Set-Content -Encoding UTF8 adds BOM which breaks .env parsing)
function Write-Utf8NoBom {
    param([string]$Path, [string]$Content)
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding $false))
}

if ($Help) { Write-Host "Usage: iris-login [whoami|--Token TOKEN --UserId ID]"; exit 0 }

function Get-JsonField {
    param([string]$Json, [string]$Field)
    try {
        $obj = $Json | ConvertFrom-Json
        $val = $obj.$Field
        if (-not $val -and $obj.data) { $val = $obj.data.$Field }
        return "$val"
    } catch { return "" }
}

function Register-Hive {
    # The daemon is the ONE writer of the node key (#185896): it enrolls this machine from the
    # account this login just saved. Login only wakes it if it is not already online. (This used to
    # mint a key itself via a proxy endpoint with no machine fingerprint.)
    param([string]$AuthToken, [string]$HiveUserId)
    try {
        $h = Invoke-RestMethod -Uri "http://localhost:3200/health" -TimeoutSec 3 -ErrorAction Stop
        if ($h.node_id) { return }
    } catch {}
    $ctl = Join-Path $IRIS_DIR "bin\iris-daemon.cmd"
    if (Test-Path $ctl) {
        try { & $ctl stop *> $null; & $ctl start *> $null } catch {}  # the .cmd wrapper has no restart
        Write-Host "  Hive: this machine is connecting - it will show online in a minute." -ForegroundColor Green
    }
}

# ─── whoami subcommand ────────────────────────────────────────────────────
if ($Action -eq "whoami" -or $Action -eq "status") {
    if (-not (Test-Path $SDK_ENV)) {
        Write-Host "Not authenticated. Run iris-login to log in." -ForegroundColor Red; exit 1
    }
    $envToken = (Get-Content $SDK_ENV | Where-Object { $_ -match "^IRIS_API_KEY=" }) -replace "IRIS_API_KEY=", ""
    if (-not $envToken) {
        Write-Host "No token found. Run iris-login to authenticate." -ForegroundColor Red; exit 1
    }
    try {
        $meResp = Invoke-RestMethod -Uri "$API_BASE/api/v1/me" -Method Get `
            -Headers @{ Authorization = "Bearer $envToken"; Accept = "application/json" } `
            -TimeoutSec 10 -ErrorAction Stop
        Write-Host ""
        Write-Host "Authenticated" -ForegroundColor Green
        if ($meResp.data.full_name) { Write-Host "  Name:   $($meResp.data.full_name)" }
        if ($meResp.data.email) { Write-Host "  Email:  $($meResp.data.email)" }
        if ($meResp.data.id) { Write-Host "  ID:     $($meResp.data.id)" }
        Write-Host "  Token:  $($envToken.Substring(0, [Math]::Min(12, $envToken.Length)))..." -ForegroundColor DarkGray
    } catch {
        Write-Host "Token invalid or API unreachable." -ForegroundColor Red
        Write-Host "  Delete ~\.iris\sdk\.env and run iris-login again." -ForegroundColor DarkGray
    }
    exit 0
}

# Scripted auth (--Token flag)
if ($Token) {
    if ($Token.Length -lt 20) {
        Write-Host "Invalid token - must be at least 20 characters." -ForegroundColor Red
        Write-Host "Get your token from: https://web.heyiris.io/settings/api-keys" -ForegroundColor DarkGray
        exit 1
    }
    # Validate token against API
    Write-Host "  Validating token..." -ForegroundColor DarkGray
    try {
        $validateResp = Invoke-RestMethod -Uri "$API_BASE/api/v1/me" -Method Get `
            -Headers @{ Authorization = "Bearer $Token"; Accept = "application/json" } `
            -TimeoutSec 10 -ErrorAction Stop
        $validatedId = $validateResp.data.id
        if (-not $validatedId) { throw "No user ID returned" }
        if (-not $UserId) { $UserId = "$validatedId" }
    } catch {
        Write-Host "Token validation failed - API rejected the token." -ForegroundColor Red
        Write-Host "Check that the token is correct and not expired." -ForegroundColor DarkGray
        exit 1
    }
    New-Item -ItemType Directory -Force -Path "$IRIS_DIR\sdk" | Out-Null
    $envContent = "IRIS_ENV=production`nIRIS_API_KEY=$Token`nIRIS_USER_ID=$UserId`nIRIS_DEFAULT_MODEL=gpt-4o-mini`n"
    Write-Utf8NoBom -Path $SDK_ENV -Content $envContent
    Write-Host "Authenticated via token." -ForegroundColor Green
    Register-Hive $Token $UserId
    exit 0
}

# Already authenticated?
if (Test-Path $SDK_ENV) {
    $existing = (Get-Content $SDK_ENV | Where-Object { $_ -match "^IRIS_API_KEY=" }) -replace "IRIS_API_KEY=", ""
    if ($existing) {
        Write-Host "Already authenticated." -ForegroundColor Green
        Write-Host "Token: $($existing.Substring(0, [Math]::Min(12, $existing.Length)))..." -ForegroundColor DarkGray
        Write-Host "To re-authenticate, delete ~\.iris\sdk\.env and run iris-login again." -ForegroundColor DarkGray
        exit 0
    }
}

# Interactive login
Write-Host ""
Write-Host "IRIS Login" -ForegroundColor Cyan
Write-Host ""
$UserEmail = Read-Host "  Email"
if (-not $UserEmail) { Write-Host "Cancelled." -ForegroundColor DarkGray; exit 0 }
if ($UserEmail -notmatch '^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$') {
    Write-Host "  Invalid email format." -ForegroundColor Red; exit 1
}

Write-Host "  Sending verification code..." -ForegroundColor DarkGray
$SendBody = @{
    email = $UserEmail
    method = "with_login_code"
    expiration_minutes = 30
    auto_create = $true
} | ConvertTo-Json

try {
    $sendResp = Invoke-RestMethod -Uri "$API_BASE/api/v1/auth/send-login-code" -Method Post `
        -Headers @{ "Content-Type" = "application/json"; Accept = "application/json" } `
        -Body $SendBody -TimeoutSec 15 -ErrorAction Stop
} catch {
    Write-Host "  Failed to send code. Sign up at: https://web.heyiris.io/login/register" -ForegroundColor Red
    exit 1
}

if ($sendResp.data.new_account -eq $true) {
    Write-Host "  Account created! Check your inbox." -ForegroundColor Green
} else {
    Write-Host "  Code sent! Check your inbox." -ForegroundColor Green
}

$Code = Read-Host "  Enter the 6-digit code"
if (-not $Code) { Write-Host "Cancelled." -ForegroundColor DarkGray; exit 0 }

Write-Host "  Verifying..." -ForegroundColor DarkGray
$LoginBody = @{
    email = $UserEmail
    login_code = $Code
    generate_sdk_token = $true
    sdk_token_name = "IRIS Code CLI"
    sdk_token_expires_days = 365
    generate_dashboard_url = $true
} | ConvertTo-Json

try {
    $loginResp = Invoke-RestMethod -Uri "$API_BASE/api/v1/auth/login-with-code" -Method Post `
        -Headers @{ "Content-Type" = "application/json"; Accept = "application/json" } `
        -Body $LoginBody -TimeoutSec 15 -ErrorAction Stop
} catch {
    Write-Host "  Login failed. Code may have expired - run iris-login to try again." -ForegroundColor Red
    exit 1
}

$SdkToken = $loginResp.data.sdk_token.key
$LoginUserId = $loginResp.data.user.id
$Dashboard = $loginResp.data.dashboard_url

if (-not $SdkToken -or -not $LoginUserId) {
    Write-Host "  Auth succeeded but token wasn't generated. Try again." -ForegroundColor Red
    exit 1
}

New-Item -ItemType Directory -Force -Path "$IRIS_DIR\sdk" | Out-Null
$envContent = "IRIS_ENV=production`nIRIS_API_KEY=$SdkToken`nIRIS_USER_ID=$LoginUserId`nIRIS_DEFAULT_MODEL=gpt-4o-mini`n"
Write-Utf8NoBom -Path $SDK_ENV -Content $envContent

Write-Host "  Authenticated!" -ForegroundColor Green
if ($Dashboard) { Write-Host "  Dashboard: $Dashboard" -ForegroundColor Cyan }

Register-Hive $SdkToken "$LoginUserId"

Write-Host ""
Write-Host "Next: iris-daemon start to join the Hive compute network" -ForegroundColor DarkGray
Write-Host "  Or: iris to start the AI coding agent" -ForegroundColor DarkGray
'@

# The login implementation lives OUTSIDE the PATH directory, and only the .cmd
# shim is named `iris-login` on PATH. This is deliberate (#179080).
#
# We used to ship BOTH iris-login.ps1 and iris-login.cmd in $INSTALL_DIR. That
# looks redundant-but-harmless and is not: PowerShell resolves .ps1 BEFORE .cmd,
# so `iris-login` always hit the raw script and died under the default execution
# policy ("cannot be loaded because running scripts is disabled on this system")
# — while the .cmd shim that exists precisely to pass -ExecutionPolicy Bypass was
# never reached. The same command worked in cmd.exe, which made it look flaky.
# Keeping the .ps1 off PATH means nothing can shadow the shim.
$LibDir = "$IRIS_DIR\lib"
New-Item -ItemType Directory -Force -Path $LibDir | Out-Null
Set-Content -Path "$LibDir\iris-login.ps1" -Value $LoginScript -Encoding UTF8

# Remove the shadowing copy left by older installers, or the upgrade silently
# keeps the bug: the stale $INSTALL_DIR\iris-login.ps1 still wins name resolution.
if (Test-Path "$INSTALL_DIR\iris-login.ps1") {
    Remove-Item -Force "$INSTALL_DIR\iris-login.ps1" -ErrorAction SilentlyContinue
}

# The only `iris-login` on PATH. Works from both PowerShell and cmd.exe.
$LoginCmdShim = @"
@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%USERPROFILE%\.iris\lib\iris-login.ps1" %*
"@
Set-Content -Path "$INSTALL_DIR\iris-login.cmd" -Value $LoginCmdShim -Encoding ASCII

# ─── PATH setup ──────────────────────────────────────────────────────────────

# Add to current session
$CurrentPath = [Environment]::GetEnvironmentVariable("PATH", "Process")
if ($CurrentPath -notlike "*$INSTALL_DIR*") {
    [Environment]::SetEnvironmentVariable("PATH", "$INSTALL_DIR;$CurrentPath", "Process")
}

# Add to user PATH permanently
$UserPath = [Environment]::GetEnvironmentVariable("PATH", "User")
if (-not $UserPath) { $UserPath = "" }
if ($UserPath -notlike "*$INSTALL_DIR*") {
    [Environment]::SetEnvironmentVariable("PATH", "$INSTALL_DIR;$UserPath", "User")
    $PathUpdated = $true
} else {
    $PathUpdated = $false
}

# ─── Final output ────────────────────────────────────────────────────────────

Write-Host ""

# #184597 — a partial install must not report itself as a complete one.
if ($BridgeSkippedReason) {
    Send-InstallBeacon -EventType "install_success_partial" -Step "agent_bridge" -Reason "bridge_skipped"
    Write-Host "IRIS Code installed - but the Agent Bridge was SKIPPED." -ForegroundColor Yellow
} else {
    Send-InstallBeacon -EventType "install_success"
    Write-Host "IRIS Code installed successfully!" -ForegroundColor Green
}

Write-Host ""
Write-Host "  Binary:  $INSTALL_DIR\iris.exe" -ForegroundColor DarkGray
Write-Host "  Version: $SpecificVersion" -ForegroundColor DarkGray
Write-Host ""

if ($BridgeSkippedReason) {
    Write-Host "  The Hive daemon will NOT run on this machine yet." -ForegroundColor Yellow
    Write-Host "  Reason: $BridgeSkippedReason" -ForegroundColor DarkGray
    Write-Host "  Install it, then re-run this installer - or run: iris hive connect" -ForegroundColor DarkGray
    Write-Host ""
}

if ($AutostartFailedReason) {
    Write-Host "  This node will NOT restart automatically after a reboot." -ForegroundColor Yellow
    Write-Host "  Reason: $AutostartFailedReason" -ForegroundColor DarkGray
    Write-Host "  Start it by hand after each reboot with: iris-daemon start" -ForegroundColor DarkGray
    Write-Host ""
}

if ($PathUpdated) {
    Write-Host "  PATH updated. Restart your terminal, then run:" -ForegroundColor DarkGray
} else {
    Write-Host "  Run:" -ForegroundColor DarkGray
}

Write-Host ""
Write-Host "    iris-login" -ForegroundColor Cyan -NoNewline
Write-Host "        Authenticate with your IRIS account" -ForegroundColor DarkGray
Write-Host "    iris" -ForegroundColor Cyan -NoNewline
Write-Host "             Start the AI coding agent" -ForegroundColor DarkGray
Write-Host "    iris-daemon start" -ForegroundColor Cyan -NoNewline
Write-Host "  Join the Hive compute network" -ForegroundColor DarkGray
Write-Host ""
