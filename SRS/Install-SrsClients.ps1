<#
.SYNOPSIS
    Downloads and installs the database client components that the Idira
    Secrets Rotation Service (SRS) needs to rotate database credentials from a
    Windows SRS (Connector) server.

.DESCRIPTION
    Run on the SRS server itself from an elevated PowerShell session. Can be
    run from a local copy or straight from the web:

      # Interactive menu
      irm https://raw.githubusercontent.com/mscott83/CloudNative-Idira/main/SRS/Install-SrsClients.ps1 | iex

      # Non-interactive, passing parameters
      & ([scriptblock]::Create((irm https://raw.githubusercontent.com/mscott83/CloudNative-Idira/main/SRS/Install-SrsClients.ps1))) -Clients oracle -Yes

      # Non-interactive via environment variable
      $env:SRS_CLIENTS = 'oracle'; irm https://raw.githubusercontent.com/mscott83/CloudNative-Idira/main/SRS/Install-SrsClients.ps1 | iex

    Compatible with Windows PowerShell 5.1 and PowerShell 7+.

.PARAMETER Clients
    One or more client ids to install (e.g. oracle). Omit for an interactive menu.

.PARAMETER All
    Install every available client.

.PARAMETER List
    List clients and their status, then return.

.PARAMETER Yes
    Do not ask for confirmation.

.PARAMETER Force
    Re-download and reinstall even if already present.

.PARAMETER OracleRoot
    Folder to install Oracle Instant Client into (default C:\oracle).
#>
[CmdletBinding()]
param(
    [string[]]$Clients,
    [switch]$All,
    [switch]$List,
    [switch]$Yes,
    [switch]$Force,
    [string]$OracleRoot
)

# Everything lives in functions and is only invoked at the very end, so a
# truncated download can never execute a partial script. The script never calls
# 'exit', because under 'irm | iex' that would close the user's session.

$ScriptVersion = '1.1.0'

# ---------------------------------------------------------------------------
# Client catalogue
#
# To add a client: add an entry here and write its Installer function, which
# takes a -WorkDir parameter. Only clients with Status 'available' can be selected.
# ---------------------------------------------------------------------------
$ClientCatalogue = [ordered]@{
    oracle     = @{ Name = 'Oracle Database (Instant Client + ODBC driver, 32-bit)'; Status = 'available'; Installer = 'Install-OracleClient' }
    mssql      = @{ Name = 'Microsoft SQL Server';                                    Status = 'planned' }
    mysql      = @{ Name = 'MySQL';                                                   Status = 'planned' }
    mariadb    = @{ Name = 'MariaDB';                                                 Status = 'planned' }
    postgresql = @{ Name = 'PostgreSQL';                                              Status = 'planned' }
    db2        = @{ Name = 'IBM Db2';                                                 Status = 'planned' }
    mongodb    = @{ Name = 'MongoDB';                                                 Status = 'planned' }
}

# ---------------------------------------------------------------------------
# Oracle Instant Client (Windows 32-bit)
#
# The Idira SRS Oracle plugin requires a 32-bit 'Oracle in instantclient_21.x'
# (or 19.x) ODBC driver. Pinned to a specific 21c release with SHA256 checksums
# taken from
# https://www.oracle.com/database/technologies/instant-client/microsoft-windows-32-downloads.html
# To move to a newer 21.x release, update the version, URLs and checksums.
# ---------------------------------------------------------------------------
$Oracle = @{
    Version     = '21.23.0.0.0'
    DirName     = 'instantclient_21_23'
    BaseUrl     = 'https://download.oracle.com/otn_software/nt/instantclient/2123000'
    BasicZip    = 'instantclient-basic-nt-21.23.0.0.0dbru.zip'
    BasicSha256 = 'bb0fdb3fcf32975232e668f466e6b2a7ab61b81b1a394414e06e09d45e008f8c'
    OdbcZip     = 'instantclient-odbc-nt-21.23.0.0.0dbru.zip'
    OdbcSha256  = '7c76700e494547bd1ca70a6866759954d1533f208b370b6ccdfc2081d6a6aeb7'
}
# odbc_install.exe names the driver after the folder it is run from.
$Oracle.DriverName = "Oracle in $($Oracle.DirName)"

# Instant Client 21c needs the Visual Studio 2017+ (14.x) redistributable,
# matching the client's bitness.
$VcRedistX86Url = 'https://aka.ms/vs/17/release/vc_redist.x86.exe'

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
function Write-Step([string]$Message) { Write-Host '==> ' -ForegroundColor Cyan -NoNewline; Write-Host $Message }
function Write-Ok([string]$Message)   { Write-Host '  + ' -ForegroundColor Green -NoNewline; Write-Host $Message }
function Write-Warn([string]$Message) { Write-Host '  ! ' -ForegroundColor Yellow -NoNewline; Write-Host $Message }

function Show-ClientList {
    '{0,-12} {1,-10} {2}' -f 'ID', 'STATUS', 'DESCRIPTION' | Write-Host
    foreach ($id in $ClientCatalogue.Keys) {
        '{0,-12} {1,-10} {2}' -f $id, $ClientCatalogue[$id].Status, $ClientCatalogue[$id].Name | Write-Host
    }
}

# ---------------------------------------------------------------------------
# Client selection
# ---------------------------------------------------------------------------
function Get-AvailableClientIds {
    @($ClientCatalogue.Keys | Where-Object { $ClientCatalogue[$_].Status -eq 'available' })
}

function Select-ClientsInteractively {
    $available = @(Get-AvailableClientIds)
    if ($available.Count -eq 0) { throw 'No clients are currently available.' }

    Write-Host ''
    Write-Host 'Which database clients would you like to install?' -ForegroundColor White
    Write-Host ''
    for ($i = 0; $i -lt $available.Count; $i++) {
        Write-Host ('  {0}) {1}' -f ($i + 1), $ClientCatalogue[$available[$i]].Name)
    }
    Write-Host '  a) All of the above'
    Write-Host ''
    Write-Host '  Not yet available:'
    foreach ($id in $ClientCatalogue.Keys) {
        if ($ClientCatalogue[$id].Status -ne 'available') { Write-Host "     - $($ClientCatalogue[$id].Name)" }
    }
    Write-Host ''

    try {
        $reply = Read-Host 'Enter numbers separated by spaces or commas (or "a" for all, "q" to quit)'
    } catch {
        throw 'No console available for the interactive menu. Pass -Clients (or set $env:SRS_CLIENTS) instead.'
    }

    $selected = New-Object System.Collections.Generic.List[string]
    foreach ($choice in ($reply -split '[\s,]+' | Where-Object { $_ })) {
        if ($choice -in 'a', 'A') { return $available }
        if ($choice -in 'q', 'Q') { return @() }
        $n = 0
        if (-not [int]::TryParse($choice, [ref]$n) -or $n -lt 1 -or $n -gt $available.Count) {
            throw "Invalid choice: $choice"
        }
        $selected.Add($available[$n - 1])
    }
    return $selected.ToArray()
}

function Resolve-Clients([string[]]$Requested) {
    $resolved = New-Object System.Collections.Generic.List[string]
    foreach ($id in ($Requested -split '[\s,]+' | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() })) {
        if ($id -eq 'all') { return Get-AvailableClientIds }
        if (-not $ClientCatalogue.Contains($id)) {
            throw "Unknown client '$id'. Run with -List to see valid ids."
        }
        if ($ClientCatalogue[$id].Status -ne 'available') {
            throw "Client '$id' ($($ClientCatalogue[$id].Name)) is not yet supported by this script."
        }
        if (-not $resolved.Contains($id)) { $resolved.Add($id) }
    }
    return $resolved.ToArray()
}

# ---------------------------------------------------------------------------
# System helpers
# ---------------------------------------------------------------------------
function Assert-Administrator {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'This script must be run from an elevated (Run as Administrator) PowerShell session.'
    }
}

function Assert-Windows {
    # $IsWindows only exists on PowerShell 6+; 5.1 only runs on Windows.
    if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) {
        throw 'This script is for Windows SRS servers. Use install-srs-clients.sh on Linux.'
    }
}

# Registry root for 32-bit ODBC / software entries on this OS.
function Get-Wow32RegistryRoot {
    if ([Environment]::Is64BitOperatingSystem) { 'HKLM:\SOFTWARE\WOW6432Node' } else { 'HKLM:\SOFTWARE' }
}

function New-WorkDir {
    $dir = Join-Path ([IO.Path]::GetTempPath()) ('srs-clients-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    return $dir
}

# Streams a download to disk, printing a single updating progress line.
# Invoke-WebRequest's own progress bar makes downloads crawl on Windows
# PowerShell 5.1, and hiding it leaves no feedback for large files.
function Save-UrlWithProgress([string]$Url, [string]$Destination) {
    $request = [Net.HttpWebRequest]::Create($Url)
    $request.UserAgent = "Idira-SRS-Client-Installer/$ScriptVersion"
    $request.Timeout = 60000
    $request.ReadWriteTimeout = 60000
    $response = $request.GetResponse()
    try {
        $total = $response.ContentLength
        $in = $response.GetResponseStream()
        $out = [IO.File]::Create($Destination)
        try {
            $buffer = New-Object byte[] 262144
            $done = 0L
            $timer = [Diagnostics.Stopwatch]::StartNew()
            $lastShown = -1000
            while (($read = $in.Read($buffer, 0, $buffer.Length)) -gt 0) {
                $out.Write($buffer, 0, $read)
                $done += $read
                if ($timer.ElapsedMilliseconds - $lastShown -ge 500) {
                    $lastShown = $timer.ElapsedMilliseconds
                    $mb = $done / 1MB
                    $rate = if ($timer.Elapsed.TotalSeconds -gt 0) { $mb / $timer.Elapsed.TotalSeconds } else { 0 }
                    $line = if ($total -gt 0) {
                        '    {0,3:N0}%  {1:N1} / {2:N1} MB  ({3:N1} MB/s)' -f ($done * 100 / $total), $mb, ($total / 1MB), $rate
                    } else {
                        '    {0:N1} MB  ({1:N1} MB/s)' -f $mb, $rate
                    }
                    Write-Host ("`r" + $line.PadRight(60)) -NoNewline
                }
            }
            $summary = '    {0:N1} MB in {1:N0}s' -f ($done / 1MB), $timer.Elapsed.TotalSeconds
            Write-Host ("`r" + $summary.PadRight(60))
        } finally {
            $out.Dispose()
            $in.Dispose()
        }
    } finally {
        $response.Dispose()
    }
}

function Invoke-Download([string]$Url, [string]$Destination, [string]$Sha256) {
    Write-Step "Downloading $(Split-Path $Destination -Leaf)"
    try {
        Save-UrlWithProgress -Url $Url -Destination $Destination
    } catch {
        throw "Download failed: $Url ($($_.Exception.Message))"
    }
    if ($Sha256) {
        $actual = (Get-FileHash -Path $Destination -Algorithm SHA256).Hash
        if ($actual -ne $Sha256) {
            throw "Checksum mismatch for $(Split-Path $Destination -Leaf). Refusing to install."
        }
        Write-Ok 'Checksum verified'
    }
}

function Expand-Zip([string]$ZipPath, [string]$Destination) {
    # ZipFile is much faster than Expand-Archive on Windows PowerShell 5.1.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($ZipPath, $Destination)
}

function Add-ToMachinePath([string]$Directory) {
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
    # Read the raw value so %SystemRoot%-style entries are preserved.
    $raw = (Get-Item $key).GetValue('Path', '', 'DoNotExpandEnvironmentNames')
    $entries = @($raw -split ';' | Where-Object { $_ })
    if ($entries | Where-Object { $_.TrimEnd('\') -ieq $Directory.TrimEnd('\') }) {
        Write-Ok "$Directory is already on the machine PATH"
    } else {
        Set-ItemProperty -Path $key -Name 'Path' -Value (($entries + $Directory) -join ';') -Type ExpandString
        Write-Ok "Added $Directory to the machine PATH"
    }
    if (-not (($env:Path -split ';') -contains $Directory)) { $env:Path = "$env:Path;$Directory" }

    # Warn if another Oracle client earlier on the PATH would be picked up first.
    foreach ($entry in $entries) {
        $expanded = [Environment]::ExpandEnvironmentVariables($entry).TrimEnd('\')
        if ($expanded -ieq $Directory.TrimEnd('\')) { break }
        if (Test-Path (Join-Path $expanded 'oci.dll')) {
            Write-Warn "Another Oracle client ($expanded) appears earlier on the PATH and may be loaded instead."
        }
    }
}

# ---------------------------------------------------------------------------
# Oracle
# ---------------------------------------------------------------------------
function Install-VcRedistX86([string]$WorkDir) {
    $key = Join-Path (Get-Wow32RegistryRoot) 'Microsoft\VisualStudio\14.0\VC\Runtimes\x86'
    $props = Get-ItemProperty -Path $key -ErrorAction SilentlyContinue
    if ($props -and $props.Installed -eq 1) {
        Write-Ok "Visual C++ 2015-2022 redistributable (x86) already installed ($($props.Version))"
        return
    }

    $exe = Join-Path $WorkDir 'vc_redist.x86.exe'
    Invoke-Download -Url $VcRedistX86Url -Destination $exe -Sha256 $null
    # No pinned hash (Microsoft updates this in place), so verify the signature instead.
    $sig = Get-AuthenticodeSignature -FilePath $exe
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        throw "vc_redist.x86.exe failed signature validation ($($sig.Status))."
    }
    Write-Ok 'Signature verified (Microsoft Corporation)'

    Write-Step 'Installing Visual C++ redistributable (x86) - this can take a minute'
    $p = Start-Process -FilePath $exe -ArgumentList '/install', '/quiet', '/norestart' -Wait -PassThru
    switch ($p.ExitCode) {
        0       { Write-Ok 'Installed' }
        3010    { Write-Ok 'Installed (a reboot is required)'; $script:RebootRequired = $true }
        1638    { Write-Ok 'A newer version is already installed' }
        default { throw "Visual C++ redistributable installer failed with exit code $($p.ExitCode)." }
    }
}

# Returns the registered 32-bit driver DLL path, or $null if not registered.
function Get-OracleOdbcDriverPath {
    $key = Join-Path (Get-Wow32RegistryRoot) "ODBC\ODBCINST.INI\$($Oracle.DriverName)"
    $driver = (Get-ItemProperty -Path $key -ErrorAction SilentlyContinue).Driver
    if ($driver -and (Test-Path $driver)) { return $driver }
    return $null
}

function Install-OracleClient([string]$WorkDir) {
    $root  = if ($OracleRoot) { $OracleRoot } else { 'C:\oracle' }
    $icDir = Join-Path $root $Oracle.DirName
    Write-Step "Oracle Instant Client $($Oracle.Version) 32-bit (Basic + ODBC) -> $icDir"

    Install-VcRedistX86 -WorkDir $WorkDir

    $present = (Test-Path (Join-Path $icDir 'sqora32.dll')) -and (Test-Path (Join-Path $icDir 'oci.dll'))
    if ($present -and -not $Force) {
        Write-Ok "Instant Client already present at $icDir (use -Force to reinstall)"
    } else {
        $basic = Join-Path $WorkDir $Oracle.BasicZip
        $odbc  = Join-Path $WorkDir $Oracle.OdbcZip
        Invoke-Download -Url "$($Oracle.BaseUrl)/$($Oracle.BasicZip)" -Destination $basic -Sha256 $Oracle.BasicSha256
        Invoke-Download -Url "$($Oracle.BaseUrl)/$($Oracle.OdbcZip)"  -Destination $odbc  -Sha256 $Oracle.OdbcSha256

        Write-Step "Extracting to $root - this can take a minute"
        $staging = Join-Path $WorkDir 'oracle'
        Expand-Zip -ZipPath $basic -Destination $staging
        # The ODBC zip overlaps the basic zip's folder, so extract it separately and merge.
        $stagingOdbc = Join-Path $WorkDir 'oracle-odbc'
        Expand-Zip -ZipPath $odbc -Destination $stagingOdbc

        New-Item -ItemType Directory -Path $icDir -Force | Out-Null
        # Copy over the top rather than replacing, so files such as
        # network\admin\tnsnames.ora are kept on a reinstall.
        Copy-Item -Path (Join-Path $staging "$($Oracle.DirName)\*")     -Destination $icDir -Recurse -Force
        Copy-Item -Path (Join-Path $stagingOdbc "$($Oracle.DirName)\*") -Destination $icDir -Recurse -Force
        if (-not (Test-Path (Join-Path $icDir 'sqora32.dll'))) { throw "Extraction did not produce $icDir\sqora32.dll" }
        Write-Ok 'Extracted'
    }

    Add-ToMachinePath -Directory $icDir

    $registered = Get-OracleOdbcDriverPath
    if ($registered -and ((Split-Path $registered -Parent).TrimEnd('\') -ieq $icDir.TrimEnd('\')) -and -not $Force) {
        Write-Ok "ODBC driver '$($Oracle.DriverName)' already registered"
    } else {
        Write-Step "Registering ODBC driver '$($Oracle.DriverName)' (odbc_install.exe)"
        $p = Start-Process -FilePath (Join-Path $icDir 'odbc_install.exe') -WorkingDirectory $icDir -Wait -PassThru -NoNewWindow
        # The registry is the source of truth; odbc_install.exe's exit code is not documented.
        $registered = Get-OracleOdbcDriverPath
        if (-not $registered) {
            throw "odbc_install.exe (exit code $($p.ExitCode)) did not register driver '$($Oracle.DriverName)'."
        }
        if ($p.ExitCode -ne 0) { Write-Warn "odbc_install.exe returned exit code $($p.ExitCode), but the driver is registered." }
        Write-Ok "Registered 32-bit ODBC driver '$($Oracle.DriverName)' ($registered)"
    }

    Write-Host ''
    Write-Host '  Oracle client ready. In the Idira Oracle platform, set ConnectionCommand, e.g.:'
    Write-Host "    Driver={$($Oracle.DriverName)};Dbq=//%ADDRESS%:%PORT%/%DATABASE%;Uid=%USER%;Pwd=%LOGONPASSWORD%;"
    Write-Host "  If you use tnsnames.ora, place it in $icDir\network\admin."
    Write-Host '  Use the 32-bit ODBC Data Source Administrator (C:\Windows\SysWOW64\odbcad32.exe) to test.'
    Write-Host ''
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
function Invoke-SrsClientInstaller {
    if ($List) { Show-ClientList; return }

    Write-Host "Idira SRS database client installer (Windows) v$ScriptVersion" -ForegroundColor White

    Assert-Windows
    Assert-Administrator

    $requested = if ($All) { @('all') }
                 elseif ($Clients) { $Clients }
                 elseif ($env:SRS_CLIENTS) { @($env:SRS_CLIENTS) }
                 else { Select-ClientsInteractively }
    if (-not $requested -or $requested.Count -eq 0) { Write-Host 'Nothing selected, exiting.'; return }

    $selected = @(Resolve-Clients -Requested $requested)
    if ($selected.Count -eq 0) { throw 'No clients selected.' }

    Write-Host ''
    Write-Step 'The following clients will be installed:'
    foreach ($id in $selected) { Write-Host "     - $($ClientCatalogue[$id].Name)" }
    Write-Host "  By continuing you accept the licence terms of each vendor's client software."

    $assumeYes = $Yes -or ($env:SRS_ASSUME_YES -eq 'true')
    if (-not $assumeYes) {
        $reply = Read-Host 'Proceed? [Y/n]'
        if ($reply -and $reply -notmatch '^[Yy]') { Write-Host 'Aborted.'; return }
    }

    # Older Windows PowerShell defaults can exclude TLS 1.2.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $script:RebootRequired = $false
    $workDir = New-WorkDir
    # Invoke-WebRequest's progress bar slows downloads dramatically on 5.1.
    $savedProgress = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    try {
        foreach ($id in $selected) {
            Write-Host ''
            & $ClientCatalogue[$id].Installer -WorkDir $workDir
        }
    } finally {
        $ProgressPreference = $savedProgress
        Remove-Item -Path $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    Write-Host ''
    Write-Ok 'Done.'
    # Windows services inherit their environment from the Service Control
    # Manager, which only re-reads the machine PATH at boot.
    Write-Warn 'Reboot the SRS server so the SRS service picks up the updated PATH and drivers.'
    if ($script:RebootRequired) { Write-Warn 'A component installer also reported that a reboot is required.' }
}

try {
    Invoke-SrsClientInstaller
} catch {
    Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    # Signal failure to callers without closing an interactive 'irm | iex' session.
    $global:LASTEXITCODE = 1
}
