# NimEcho installer for Windows (x64)
# Usage:
#   irm https://raw.githubusercontent.com/Fruffel/nimecho/main/install.ps1 | iex

param(
  [string]$Version = "",
  [string]$InstallDir = (Join-Path $env:LOCALAPPDATA "NimEcho"),
  [switch]$NoAutostart,
  [switch]$NoLaunch
)

$ErrorActionPreference = "Stop"

$Repo = "Fruffel/nimecho"
$Asset = "nimecho-windows-x64.exe"
if ($Version) {
  $BaseUrl = "https://github.com/$Repo/releases/download/$Version"
} else {
  $BaseUrl = "https://github.com/$Repo/releases/latest/download"
}

$TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("nimecho-install-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $TempDir | Out-Null

try {
  $BinTemp = Join-Path $TempDir $Asset
  $SumTemp = Join-Path $TempDir "SHA256SUMS.txt"

  Write-Host "==> Downloading $Asset..." -ForegroundColor Cyan
  Invoke-WebRequest -UseBasicParsing -Uri "$BaseUrl/$Asset" -OutFile $BinTemp
  Invoke-WebRequest -UseBasicParsing -Uri "$BaseUrl/SHA256SUMS.txt" -OutFile $SumTemp

  $ExpectedLine = Get-Content $SumTemp | Where-Object { $_ -match "\s+$Asset$" } | Select-Object -First 1
  if ($ExpectedLine) {
    $Expected = ($ExpectedLine -split "\s+")[0].ToLowerInvariant()
    $Actual = (Get-FileHash -Algorithm SHA256 -Path $BinTemp).Hash.ToLowerInvariant()
    if ($Actual -ne $Expected) {
      throw "SHA-256 checksum mismatch! Expected $Expected, got $Actual"
    }
    Write-Host "==> SHA-256 verified." -ForegroundColor Green
  }

  # Stop running instance so executable can be replaced cleanly
  Get-Process -Name "NimEcho", "nimecho" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep -Milliseconds 300

  New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
  $Target = Join-Path $InstallDir "NimEcho.exe"
  Copy-Item -Force -Path $BinTemp -Destination $Target

  # Add to user PATH if missing
  $UserPath = [Environment]::GetEnvironmentVariable("Path", "User")
  $PathEntries = @()
  if ($UserPath) { $PathEntries = $UserPath -split ";" | Where-Object { $_ -ne "" } }
  if ($PathEntries -notcontains $InstallDir) {
    $NewPath = if ($UserPath) { "$UserPath;$InstallDir" } else { $InstallDir }
    [Environment]::SetEnvironmentVariable("Path", $NewPath, "User")
    Write-Host "==> Added $InstallDir to user PATH." -ForegroundColor Cyan
  }

  # Create Start Menu shortcut
  $StartMenuDir = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs"
  if (Test-Path $StartMenuDir) {
    $WshShell = New-Object -ComObject WScript.Shell
    $Shortcut = $WshShell.CreateShortcut((Join-Path $StartMenuDir "NimEcho.lnk"))
    $Shortcut.TargetPath = $Target
    $Shortcut.WorkingDirectory = $InstallDir
    $Shortcut.Description = "NimEcho Audio Mirror"
    $Shortcut.Save()
  }

  if (-not $NoAutostart) {
    & $Target --enable-autostart | Out-Null
    Write-Host "==> Enabled Start with Windows." -ForegroundColor Cyan
  }

  Write-Host "==> Installed NimEcho to $Target" -ForegroundColor Green

  if (-not $NoLaunch) {
    Start-Process -FilePath $Target
    Write-Host "==> NimEcho is now running in your system tray! Right-click the headphone icon to choose devices." -ForegroundColor Green
  }
} finally {
  Remove-Item -Recurse -Force -Path $TempDir -ErrorAction SilentlyContinue
}
