# 守护: server.ps1 异常退出后 2 秒自动拉起; 若因单实例冲突退出(exit 3)则不循环
$dir = $PSScriptRoot
while ($true) {
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'server.ps1')
    $code = $LASTEXITCODE
    Add-Content (Join-Path $dir 'server-restarts.log') ("{0} server exited (code {1})" -f (Get-Date -Format s), $code)
    if ($code -eq 3) { break }
    Start-Sleep 2
}
