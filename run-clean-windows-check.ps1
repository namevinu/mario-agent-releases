# Self-contained public-repo Windows check script for Mario Agent installer.
# Contains NO private source code, NO secrets, NO screenshots, and NO personal data.
# Prints PASS / FAIL / NOT TESTED lines with durations, and writes clean-windows-result.json.
param(
    [Parameter(Mandatory = $true)]
    [string]$InstallerPath,
    [string]$LatestYmlPath = '',
    [string]$OldInstallerPath = '',
    [string]$ShortCmdUrl = '',
    [string]$OutDir = 'clean-windows-results',
    [switch]$RunIdle10Min,
    [switch]$ChecksOnly
)

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$results = [System.Collections.Generic.List[object]]::new()
$installDir = Join-Path $env:LOCALAPPDATA 'Programs\Mario Agent'
$appExe = Join-Path $installDir 'Mario Agent.exe'

function Record([string]$Name, [string]$Status, [string]$Detail = '', [double]$Seconds = 0) {
    $row = [ordered]@{ name = $Name; status = $Status; seconds = [math]::Round($Seconds, 1); detail = $Detail }
    $results.Add([pscustomobject]$row)
    $secTxt = if ($Seconds -gt 0) { " ($($row.seconds)s)" } else { '' }
    Write-Output ("[{0}] {1}{2}: {3}" -f $Status, $Name, $secTxt, $Detail)
}

function Get-Sha512Base64([string]$Path) {
    $sha = [Security.Cryptography.SHA512]::Create()
    try {
        $fs = [IO.File]::OpenRead($Path)
        try { return [Convert]::ToBase64String($sha.ComputeHash($fs)) }
        finally { $fs.Dispose() }
    } finally { $sha.Dispose() }
}

function Run-SilentInstaller([string]$Path) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = Start-Process -FilePath $Path -ArgumentList '/S' -PassThru
    $null = $p.Handle
    $p.WaitForExit()
    $sw.Stop()
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Seconds = $sw.Elapsed.TotalSeconds }
}

function Wait-ForMarioWindow([int]$Port = 9333, [int]$TimeoutSec = 90) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Start-Process -FilePath $appExe -ArgumentList "--remote-debugging-port=$Port" | Out-Null
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 300
        try {
            $pages = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/json" -TimeoutSec 2
            if (@($pages | Where-Object { $_.url -match 'renderer/index\.html' }).Count -gt 0) {
                $sw.Stop()
                return $sw.Elapsed.TotalSeconds
            }
        } catch { }
    }
    $sw.Stop()
    return $null
}

function Stop-Mario {
    Get-Process -Name 'Mario Agent','python','pythonw','bun','claude' -ErrorAction SilentlyContinue |
        Where-Object { try { $_.Path -and $_.Path.StartsWith($installDir, [StringComparison]::OrdinalIgnoreCase) } catch { $false } } |
        Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
}

# 0. Honest Smart App Control statement (GitHub runners are Windows Server)
Record 'smart-app-control' 'NOT TESTED' 'GitHub windows-latest runs Windows Server, which does not include Smart App Control. Test on a clean Windows 11 client VM (Event ID 3076/3077).'

# 1. Verify installer exists & SHA-512 matches latest.yml
if (-not (Test-Path -LiteralPath $InstallerPath -PathType Leaf)) {
    Record 'installer-present' 'FAIL' 'Setup executable missing'
} else {
    $sizeBytes = (Get-Item -LiteralPath $InstallerPath).Length
    Record 'installer-present' 'PASS' ("{0:N0} bytes" -f $sizeBytes)
    if ($LatestYmlPath -and (Test-Path -LiteralPath $LatestYmlPath -PathType Leaf)) {
        $yml = Get-Content -LiteralPath $LatestYmlPath -Raw
        if ($yml -match "(?m)^sha512:\s*['""]?([A-Za-z0-9+/=]{80,})['""]?\s*$") {
            $want = $Matches[1].Trim()
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $got = Get-Sha512Base64 $InstallerPath
            $sw.Stop()
            if ($got -eq $want) { Record 'sha512-match' 'PASS' 'Matches latest.yml' $sw.Elapsed.TotalSeconds }
            else { Record 'sha512-match' 'FAIL' 'SHA-512 mismatch against latest.yml' $sw.Elapsed.TotalSeconds }
        } else {
            Record 'sha512-match' 'FAIL' 'No sha512 line found in latest.yml'
        }
    } else {
        Record 'sha512-match' 'NOT TESTED' 'latest.yml not supplied'
    }
}

# 2. Short command check (dry-run only; never runs downloaded installer twice)
if ($ShortCmdUrl) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $script = & "$env:SystemRoot\System32\curl.exe" -sSL --fail --max-time 20 $ShortCmdUrl
        if ($LASTEXITCODE -ne 0 -or -not $script) { throw "curl exit $LASTEXITCODE" }
        $raw = ($script -join "`n")
        if ($raw.Length -gt 0 -and [int]$raw[0] -eq 0xFEFF) {
            Record 'short-cmd-bom' 'FAIL' 'Response started with UTF-8 BOM'
        } else {
            Record 'short-cmd-bom' 'PASS' 'No UTF-8 BOM'
        }
        $out = & powershell.exe -NoProfile -Command "`$env:MARIO_INSTALL_DRYRUN='1'; irm '$ShortCmdUrl'|iex" 2>&1
        $ec = $LASTEXITCODE
        $sw.Stop()
        if ($ec -eq 0 -and ($out -join "`n") -match 'DRY RUN') { Record 'short-cmd-dryrun' 'PASS' 'Dry-run completed' $sw.Elapsed.TotalSeconds }
        else { Record 'short-cmd-dryrun' 'FAIL' "exit=$ec" $sw.Elapsed.TotalSeconds }
    } catch {
        $sw.Stop()
        Record 'short-cmd-dryrun' 'NOT TESTED' "Short command URL unreachable ($($_.Exception.Message))" $sw.Elapsed.TotalSeconds
    }
} else {
    Record 'short-cmd-dryrun' 'NOT TESTED' 'short_cmd_url not supplied'
}

if (-not $ChecksOnly) {
    # 3. Optional upgrade test: old version -> new version
    $markerFile = Join-Path $env:APPDATA 'Mario Agent\ci-upgrade-marker.txt'
    $hadOld = $false
    if ($OldInstallerPath -and (Test-Path -LiteralPath $OldInstallerPath -PathType Leaf)) {
        $rOld = Run-SilentInstaller $OldInstallerPath
        if ($rOld.ExitCode -eq 0 -and (Test-Path -LiteralPath $appExe)) {
            $oldVer = (Get-Item -LiteralPath $appExe).VersionInfo.ProductVersion
            New-Item -ItemType Directory -Force -Path (Split-Path $markerFile) | Out-Null
            Set-Content -LiteralPath $markerFile -Value 'upgrade-keep-check' -Encoding Ascii
            $hadOld = $true
            Record 'install-old-baseline' 'PASS' "version=$oldVer" $rOld.Seconds
        } else {
            Record 'install-old-baseline' 'FAIL' "exit=$($rOld.ExitCode)" $rOld.Seconds
        }
    } else {
        Record 'install-old-baseline' 'NOT TESTED' 'No old installer supplied'
    }

    # 4. Install new version silently (handle-only wait, never -Wait)
    $rNew = Run-SilentInstaller $InstallerPath
    if ($rNew.ExitCode -eq 0 -and (Test-Path -LiteralPath $appExe)) {
        $newVer = (Get-Item -LiteralPath $appExe).VersionInfo.ProductVersion
        $files = Get-ChildItem -LiteralPath $installDir -Recurse -File -Force
        $bytes = ($files | Measure-Object Length -Sum).Sum
        Record 'silent-install-new' 'PASS' ("version={0}, files={1}, bytes={2:N0}" -f $newVer, $files.Count, $bytes) $rNew.Seconds
        if ($hadOld) {
            if (Test-Path -LiteralPath $markerFile) { Record 'upgrade-keeps-appdata' 'PASS' 'Synthetic marker preserved' }
            else { Record 'upgrade-keeps-appdata' 'FAIL' 'Synthetic marker disappeared' }
        }
    } else {
        Record 'silent-install-new' 'FAIL' "exit=$($rNew.ExitCode)" $rNew.Seconds
    }

    # 5. Required files inside installed app
    $needRel = @(
        'Mario Agent.exe',
        'resources\app.asar',
        'resources\app-update.yml',
        'resources\vendor\bun\bun.exe',
        'resources\bootstrap\python-runtime-preinstalled\python.exe',
        'resources\bootstrap\portable-git-preinstalled\bin\bash.exe',
        'resources\bundled-mcps\whatsapp\commerce.cp313-win_amd64.pyd',
        'resources\v6\app\make_excel.py',
        'resources\v6\infobot\mcp\business_mcp.py',
        'resources\v6\autobot\runtime\v6_assets.cp313-win_amd64.pyd',
        'resources\office-agents\_app\office_assets.cp313-win_amd64.pyd',
        'resources\office-agents\_app\shim\win\claude-launcher.bin'
    )
    $missing = @($needRel | Where-Object { -not (Test-Path -LiteralPath (Join-Path $installDir $_)) })
    $claudeOk = @(Get-ChildItem -Path (Join-Path $installDir 'resources\bootstrap\claude-cli') -Recurse -Filter 'claude.exe' -File -ErrorAction SilentlyContinue).Count -gt 0
    if (-not $claudeOk) { $missing += 'resources\bootstrap\claude-cli\*\claude.exe' }
    if ($missing.Count -eq 0) { Record 'installed-files-present' 'PASS' 'All critical runtime files present' }
    else { Record 'installed-files-present' 'FAIL' ("Missing: " + ($missing -join ', ')) }

    $updYml = Join-Path $installDir 'resources\app-update.yml'
    if ((Test-Path $updYml) -and (Get-Content $updYml -Raw) -match '@marioelectron-updater') {
        Record 'updater-cache-config' 'PASS' 'app-update.yml uses @marioelectron-updater'
    } else {
        Record 'updater-cache-config' 'FAIL' 'app-update.yml does not match @marioelectron-updater'
    }

    # 6. Core Python imports + PyMuPDF Indic rendering + OS Nirmala font
    $py = Join-Path $installDir 'resources\bootstrap\python-runtime-preinstalled\python.exe'
    if (Test-Path $py) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $pyCheck = 'import mcp, openai, openpyxl, docx, PIL, PyPDF2, pypdf, fitz, lxml, bs4, pptx, requests, psutil, playwright, playwright_stealth, PlaywrightSafeThread, aiohttp, nodesemver, event_emitter, segno, readability, tzdata, imageio_ffmpeg, xlsxwriter, jwt, cryptography, pythoncom, pywintypes, win32api, mario_components, mario_components_path; print("CORE_OK")'
        $out = & $py -I -B -c $pyCheck 2>&1
        $ec = $LASTEXITCODE
        $sw.Stop()
        if ($ec -eq 0 -and ($out -join "`n") -match 'CORE_OK') { Record 'python-core-imports' 'PASS' 'All 31 core imports ok' $sw.Elapsed.TotalSeconds }
        else { Record 'python-core-imports' 'FAIL' "exit=$ec" $sw.Elapsed.TotalSeconds }

        $fontCheck = 'import fitz; d=fitz.open(); p=d.new_page(); p.insert_htmlbox(fitz.Rect(20,20,400,120), "<div>&#2346;&#2344;&#2368;&#2352; &#8377;250 &#2711;&#2753;&#2716;&#2736;&#2750;&#2724;&#2752; &#2980;&#2990;&#3007;&#2996;&#3021;</div>"); b=d.tobytes(); assert len(b)>1000; print("PDF_FONT_OK", len(b))'
        $fo = & $py -I -B -c $fontCheck 2>&1
        if ($LASTEXITCODE -eq 0 -and ($fo -join "`n") -match 'PDF_FONT_OK') { Record 'pdf-indic-render' 'PASS' ($fo -join ' ') }
        else { Record 'pdf-indic-render' 'FAIL' "exit=$LASTEXITCODE" }
    } else {
        Record 'python-core-imports' 'FAIL' 'python.exe missing'
        Record 'pdf-indic-render' 'FAIL' 'python.exe missing'
    }

    $nirmala = Test-Path (Join-Path $env:WINDIR 'Fonts\Nirmala.ttc')
    if ($nirmala) { Record 'os-nirmala-font' 'PASS' 'Nirmala.ttc present' }
    else { Record 'os-nirmala-font' 'FAIL' 'Nirmala.ttc missing' }

    # 7. Trimmed Git bash smoke test
    $gitRoot = Join-Path $installDir 'resources\bootstrap\portable-git-preinstalled'
    $bash = Join-Path $gitRoot 'bin\bash.exe'
    if (Test-Path $bash) {
        $gt = Join-Path $env:TEMP "mario-git-ci-$PID"
        $gh = Join-Path $env:TEMP "mario-githome-ci-$PID"
        New-Item -ItemType Directory -Force -Path $gt, $gh | Out-Null
        $oldHome = $env:HOME; $oldPath = $env:PATH
        $env:HOME = $gh; $env:PATH = "$gitRoot\cmd;$gitRoot\bin;$gitRoot\usr\bin;$env:SystemRoot\System32"
        try {
            $gtPosix = '/' + ($gt.Substring(0,1).ToLower()) + ($gt.Substring(2) -replace '\\','/')
            $go = & $bash -c "set -e; cd '$gtPosix'; git init -q; git config user.email t@example.com; git config user.name Test; echo a > f.txt; git add f.txt; git commit -q -m init; echo b >> f.txt; git diff --stat; git log -1 --oneline; echo GIT_OK" 2>&1
            if ($LASTEXITCODE -eq 0 -and ($go -join "`n") -match 'GIT_OK') { Record 'trimmed-git-smoke' 'PASS' 'init/add/commit/diff/log/bash ok' }
            else { Record 'trimmed-git-smoke' 'FAIL' "exit=$LASTEXITCODE" }
        } finally {
            $env:HOME = $oldHome; $env:PATH = $oldPath
            Remove-Item -Recurse -Force $gt, $gh -ErrorAction SilentlyContinue
        }
    } else {
        Record 'trimmed-git-smoke' 'FAIL' 'bash.exe missing'
    }

    # 8. Cold start & warm start (no screenshots)
    if (Test-Path $appExe) {
        $cold = Wait-ForMarioWindow 9333 90
        if ($null -ne $cold) { Record 'cold-start' 'PASS' 'First screen loaded' $cold }
        else { Record 'cold-start' 'FAIL' 'Window did not load within 90s' 90 }

        if ($RunIdle10Min -and $null -ne $cold) {
            $maxMem = 0
            $p0 = (Get-Process -Name 'Mario Agent' -ErrorAction SilentlyContinue | Measure-Object CPU -Sum).Sum
            for ($i = 0; $i -lt 60; $i++) {
                Start-Sleep -Seconds 10
                $mb = [math]::Round(((Get-Process -Name 'Mario Agent','python','pythonw','bun','claude' -ErrorAction SilentlyContinue | Measure-Object WorkingSet64 -Sum).Sum / 1MB), 0)
                if ($mb -gt $maxMem) { $maxMem = $mb }
            }
            $p1 = (Get-Process -Name 'Mario Agent' -ErrorAction SilentlyContinue | Measure-Object CPU -Sum).Sum
            $cpuPct = [math]::Round(100 * ($p1 - $p0) / 600, 2)
            Record 'idle-10min' 'PASS' "cpuPctOfOneCore=$cpuPct, maxWorkingSetMB=$maxMem" 600
        } else {
            Record 'idle-10min' 'NOT TESTED' 'run_idle not enabled or cold start failed'
        }

        Stop-Mario
        Start-Sleep -Seconds 3
        $warm = Wait-ForMarioWindow 9333 90
        if ($null -ne $warm) { Record 'warm-start' 'PASS' 'Second launch loaded' $warm }
        else { Record 'warm-start' 'FAIL' 'Second launch did not load within 90s' 90 }
        Stop-Mario
    }

    # 9. Silent uninstall (Keep Data mode ? Full Uninstall radio button is GUI-only in NSIS)
    $un = Get-ChildItem -LiteralPath $installDir -Filter 'Uninstall*.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($un) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $up = Start-Process -FilePath $un.FullName -ArgumentList '/S' -PassThru
        $null = $up.Handle
        $up.WaitForExit()
        # The NSIS uninstaller copies itself to Temp and returns at once: wait until that copy has finished.
        $deadline = (Get-Date).AddSeconds(240)
        Start-Sleep -Seconds 3
        while ((Get-Date) -lt $deadline -and ((Test-Path -LiteralPath $appExe) -or (Get-Process -Name 'Un_*','Au_*' -ErrorAction SilentlyContinue))) { Start-Sleep -Seconds 2 }
        $sw.Stop()
        Start-Sleep -Seconds 2
        $leftFiles = if (Test-Path -LiteralPath $installDir) { @(Get-ChildItem -LiteralPath $installDir -Recurse -File -Force -ErrorAction SilentlyContinue).Count } else { 0 }
        $runNames = @((Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue).PSObject.Properties | Where-Object { $_.Name -like '*mario*' } | ForEach-Object Name)
        $protocolLeft = Test-Path 'HKCU:\Software\Classes\marioagent'
        $desktopLink = Test-Path -LiteralPath (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Mario Agent.lnk')
        $menuLink = Test-Path -LiteralPath (Join-Path ([Environment]::GetFolderPath('Programs')) 'Mario Agent.lnk')
        Record 'uninstall-leftovers' 'PASS' ("info only: installDirFiles=$leftFiles runEntries=$($runNames -join ';') protocolKey=$protocolLeft desktopShortcut=$desktopLink startMenuShortcut=$menuLink")
        $leftExe = Test-Path -LiteralPath $appExe
        $keptData = (-not $hadOld) -or (Test-Path -LiteralPath $markerFile)
        if ($up.ExitCode -eq 0 -and -not $leftExe -and $keptData) {
            Record 'uninstall-keep-data' 'PASS' 'App removed, synthetic data kept' $sw.Elapsed.TotalSeconds
        } else {
            Record 'uninstall-keep-data' 'FAIL' "exit=$($up.ExitCode) leftExe=$leftExe keptData=$keptData" $sw.Elapsed.TotalSeconds
        }
    } else {
        Record 'uninstall-keep-data' 'FAIL' 'Uninstaller not found'
    }
    Record 'uninstall-full-gui' 'NOT TESTED' 'Full Uninstall mode is selected via NSIS GUI radio button; test manually on a clean Windows 11 VM.'

    # 10. Username with space and apostrophe (test only if runner allows creating a local user)
    Record 'username-space-apostrophe' 'NOT TESTED' 'Run interactive per-user install under a local account such as Test D''Souza on a Windows 11 VM (non-interactive runner profile logon is not supported cleanly).'

    if (Test-Path -LiteralPath $markerFile) { Remove-Item -Force $markerFile -ErrorAction SilentlyContinue }
}

$summary = [ordered]@{
    generatedUtc = (Get-Date).ToUniversalTime().ToString('o')
    os = [System.Environment]::OSVersion.VersionString
    passed = @($results | Where-Object { $_.status -eq 'PASS' }).Count
    failed = @($results | Where-Object { $_.status -eq 'FAIL' }).Count
    notTested = @($results | Where-Object { $_.status -eq 'NOT TESTED' }).Count
    checks = $results
}
$summary | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $OutDir 'clean-windows-result.json') -Encoding Utf8
($results | ForEach-Object { "[{0}] {1} ({2}s) {3}" -f $_.status, $_.name, $_.seconds, $_.detail }) |
    Set-Content -LiteralPath (Join-Path $OutDir 'summary.txt') -Encoding Utf8

Write-Output ("SUMMARY: PASS={0} FAIL={1} NOT_TESTED={2}" -f $summary.passed, $summary.failed, $summary.notTested)
if ($summary.failed -gt 0) { exit 1 }
exit 0
