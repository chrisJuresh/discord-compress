# Creates the "Discord Compress" drop target on your desktop.
# Run again if you move this folder: the shortcut points at the script inside it.
[CmdletBinding()]
param(
    # Folder to put the shortcut in.
    [string]$Destination = [Environment]::GetFolderPath('Desktop')
)

$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot 'discord-compress.ps1'
$icon = Join-Path $PSScriptRoot 'discord-compress.ico'
if (-not (Test-Path -LiteralPath $script)) { throw "discord-compress.ps1 was not found next to this installer." }

# Windows marks downloaded scripts as blocked; clear that for this one file so the
# shortcut can run it without loosening the execution policy.
Unblock-File -LiteralPath $script

$path = Join-Path $Destination 'Discord Compress.lnk'
$link = (New-Object -ComObject WScript.Shell).CreateShortcut($path)
$link.TargetPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$link.Arguments = "-NoProfile -ExecutionPolicy RemoteSigned -File `"$script`""
$link.WorkingDirectory = $PSScriptRoot
$link.IconLocation = "$icon,0"
$link.Description = 'Drop videos here to compress them for Discord'
$link.Save()
Write-Host "Created $path" -ForegroundColor Green

if (-not (Get-Command ffmpeg.exe -ErrorAction SilentlyContinue)) {
    Write-Host 'ffmpeg is not installed yet. Install it with: winget install Gyan.FFmpeg' -ForegroundColor Yellow
}
