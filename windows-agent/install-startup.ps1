param(
  [switch]$Uninstall
)

$ErrorActionPreference = "Stop"
$TaskName = "QuotletWindowsSyncAgent"

if ($Uninstall) {
  if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "已卸载开机自启任务：$TaskName"
  } else {
    Write-Host "未找到开机自启任务：$TaskName"
  }
  exit 0
}

$Node = (Get-Command node -ErrorAction Stop).Source
$AgentScript = Join-Path $PSScriptRoot "quotlet-sync.mjs"
if (-not (Test-Path $AgentScript)) {
  throw "找不到 $AgentScript"
}

$CredFile = Join-Path $env:LOCALAPPDATA "Quotlet\credentials.json"
if (-not (Test-Path $CredFile)) {
  Write-Host "尚未登录 Quotlet Cloud，先打开浏览器完成一次登录..."
  & $Node $AgentScript login
}

$Action = New-ScheduledTaskAction -Execute $Node -Argument "`"$AgentScript`" run" -WorkingDirectory $PSScriptRoot
$Trigger = New-ScheduledTaskTrigger -AtLogOn
$Settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Days 0) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)

Register-ScheduledTask -TaskName $TaskName -Action $Action -Trigger $Trigger -Settings $Settings -Description "Quotlet Windows background quota & live throughput sync agent" -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName
Write-Host "已安装并启动后台静默自启任务：$TaskName"
Write-Host "卸载命令：powershell -ExecutionPolicy Bypass -File install-startup.ps1 -Uninstall"
