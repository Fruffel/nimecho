$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$dist = Join-Path $root 'dist'
New-Item -ItemType Directory -Force -Path $dist | Out-Null
Remove-Item -Force -Path (Join-Path $dist '*') -ErrorAction SilentlyContinue

$targets = @(
  @{
    Name = 'Windows x64'
    Out  = 'dist/nimecho-windows-x64.exe'
    Args = @('c', '-d:release', '--os:windows', '--cpu:amd64', '--app:gui', '--passL:-Wl,--subsystem,windows', '--nimcache:nimcache/win64', '-o:dist/nimecho-windows-x64.exe', 'src/nimecho.nim')
  },
  @{
    Name = 'macOS ARM64'
    Out  = 'dist/nimecho-macos-arm64'
    Args = @('c', '-d:release', '--os:macosx', '--cpu:arm64', '--nimcache:nimcache/macos-arm64', '-o:dist/nimecho-macos-arm64', 'src/nimecho.nim')
  },
  @{
    Name = 'Linux x86_64'
    Out  = 'dist/nimecho-linux-x64'
    Args = @('c', '-d:release', '--os:linux', '--cpu:amd64', '--passL:-s', '--nimcache:nimcache/linux-x64', '-o:dist/nimecho-linux-x64', 'src/nimecho.nim')
  },
  @{
    Name = 'Linux ARM64'
    Out  = 'dist/nimecho-linux-arm64'
    Args = @('c', '-d:release', '--os:linux', '--cpu:arm64', '--passL:-s', '--nimcache:nimcache/linux-arm64', '-o:dist/nimecho-linux-arm64', 'src/nimecho.nim')
  }
)

foreach ($t in $targets) {
  Write-Host "`n==> Building $($t.Name) -> $($t.Out)" -ForegroundColor Cyan
  & nim @($t.Args)
  if ($LASTEXITCODE -ne 0) {
    throw "Build failed for $($t.Name) (exit code $LASTEXITCODE)"
  }
}

Write-Host "`n==> Generating SHA256SUMS.txt" -ForegroundColor Cyan
$sha = [System.Security.Cryptography.SHA256]::Create()
$checksumLines = @()
foreach ($t in $targets) {
  $fullPath = Join-Path $root $t.Out
  $fileName = Split-Path -Leaf $fullPath
  $stream = [System.IO.File]::OpenRead($fullPath)
  try {
    $hashBytes = $sha.ComputeHash($stream)
  } finally {
    $stream.Close()
  }
  $hash = ([BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant()
  $checksumLines += "$hash  $fileName"
}
$sha.Dispose()
$checksumLines | Set-Content -Path (Join-Path $dist 'SHA256SUMS.txt') -Encoding Ascii
Remove-Item -Force -Path (Join-Path $dist '*.pdb') -ErrorAction SilentlyContinue

Write-Host "`nAll 4 binaries built successfully in dist/:" -ForegroundColor Green
Get-ChildItem $dist | Select-Object Name, Length | Format-Table -AutoSize
