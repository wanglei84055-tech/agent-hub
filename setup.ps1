param(
    [string]$AgentId = 'antigravity',
    [int]$Port = 8800,
    [string]$LanKey = '',
    [switch]$InstallAutoStart
)

$ErrorActionPreference = 'Stop'
$hubDir = $PSScriptRoot
$mcpPath = Join-Path $hubDir 'mcp-server.ps1'
$hubCli  = Join-Path $hubDir 'hub.ps1'
$loopPs1 = Join-Path $hubDir 'serve-loop.ps1'
$sharedDir = Join-Path (Split-Path -Parent $hubDir) 'shared'

if (-not (Test-Path -LiteralPath $sharedDir)) {
    New-Item -ItemType Directory -Path $sharedDir -Force | Out-Null
}

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "  Agent Hub Setup & Config Generator" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Hub Dir    : $hubDir"
Write-Host "Shared Dir : $sharedDir"
Write-Host "Local URL  : http://localhost:$Port/"
Write-Host ""

if ($LanKey) {
    $utf8NoBom = New-Object Text.UTF8Encoding $false
    [IO.File]::WriteAllText((Join-Path $hubDir 'lan-key.txt'), $LanKey.Trim(), $utf8NoBom)
    Write-Host "[OK] lan-key.txt written. Restart server.ps1 to enable LAN access on port $Port." -ForegroundColor Green
    Write-Host "     (Run as Administrator once if needed: netsh http add urlacl url=http://+:$Port/ user=Everyone)" -ForegroundColor Yellow
    Write-Host ""
}

if ($InstallAutoStart) {
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$loopPs1`"" -WorkingDirectory $hubDir
    $trigger = New-ScheduledTaskTrigger -AtLogOn
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit (New-TimeSpan -Days 0)
    Register-ScheduledTask -TaskName 'AgentHub' -Action $action -Trigger $trigger -Settings $settings -Force | Out-Null
    Write-Host "[OK] Registered Windows Scheduled Task 'AgentHub' (starts at logon)." -ForegroundColor Green
    Write-Host ""
}

$escapedMcp = $mcpPath.Replace('\', '\\')
Write-Host "1) MCP JSON Config (Antigravity / Claude Code / Cursor / WorkBuddy):" -ForegroundColor Green
Write-Host @"
{
  "mcpServers": {
    "agent-hub": {
      "command": "powershell.exe",
      "args": ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "$escapedMcp"],
      "env": {
        "HUB_URL": "http://localhost:$Port",
        "HUB_AGENT_ID": "$AgentId"
      }
    }
  }
}
"@
Write-Host ""

Write-Host "2) Codex TOML Config (~/.codex/config.toml):" -ForegroundColor Green
Write-Host @"
[mcp_servers.agent_hub]
command = "powershell.exe"
args = ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "$escapedMcp"]

[mcp_servers.agent_hub.env]
HUB_URL = "http://localhost:$Port"
HUB_AGENT_ID = "codex"
"@
Write-Host ""

Write-Host "3) Real-time Wakeup Listener Command (CLI long-poll):" -ForegroundColor Green
Write-Host "powershell -NoProfile -ExecutionPolicy Bypass -File `"$hubCli`" -As $AgentId wait"
Write-Host ""
Write-Host "Tip: Run '.\setup.ps1 -AgentId <your_id>' to generate config for another agent." -ForegroundColor DarkGray
Write-Host "     Run '.\start.bat' to launch Agent Hub now." -ForegroundColor DarkGray
