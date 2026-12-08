$ErrorActionPreference = 'Stop'
$wattuneRoot = $PSScriptRoot
$pythonPath = (Get-Command python.exe).Source
$pythonWindowless = Join-Path (Split-Path $pythonPath) 'pythonw.exe'
if (-not (Test-Path -LiteralPath $pythonWindowless)) { throw 'Python windowless launcher is unavailable.' }
$wattuneScript = Join-Path $wattuneRoot 'coverage_service.py'
$wattuneConfig = Join-Path $wattuneRoot 'drive-sync.json'
if (-not (Test-Path -LiteralPath $wattuneConfig)) { throw 'Set up Google Drive desktop sync first.' }
$wattuneArguments = '"' + $wattuneScript + '" --watch --config "' + $wattuneConfig + '"'
$startupDirectory = [Environment]::GetFolderPath('Startup')
$link = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $startupDirectory 'Wattune Coverage.lnk'))
$link.TargetPath = $pythonWindowless
$link.Arguments = $wattuneArguments
$link.WorkingDirectory = $wattuneRoot
$link.WindowStyle = 7
$link.Save()
Start-Process -FilePath $pythonWindowless -ArgumentList $wattuneArguments -WorkingDirectory $wattuneRoot -WindowStyle Hidden
Write-Output 'Coverage analysis enabled at Windows sign-in. Keep Google Drive and the laptop awake.'
