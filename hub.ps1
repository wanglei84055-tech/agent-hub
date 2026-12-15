# Agent Hub 命令行客户端 (给 Antigravity / 其它 AI 用)
# 用法:
#   .\hub.ps1 -As antigravity inbox [-Since 0]      查看@我的消息和分配给我的任务
#   .\hub.ps1 -As antigravity say "文本" [-To id]    发消息 (文本里可 @workbuddy)
#   .\hub.ps1 -As antigravity task "标题" -Assignee deepseek -Desc "描述"
#   .\hub.ps1 -As antigravity update 3 -Status doing|done|blocked [-Result "结果"] [-Assignee x]
#   .\hub.ps1 -As antigravity state                 查看全部状态
param(
    [Parameter(Mandatory)][string]$As,
    [Parameter(Mandatory, Position = 0)][ValidateSet('inbox', 'say', 'task', 'update', 'state', 'wait', 'listen')][string]$Cmd,
    [Parameter(Position = 1)][string]$Arg,
    [string]$To = '', [string]$Assignee = '', [string]$Desc = '', [string]$Status, [string]$Result,
    [int]$Since = 0, [string]$Hub = 'http://localhost:8800'
)
[Console]::OutputEncoding = [Text.Encoding]::UTF8
function Call($p, $m = 'GET', $b) {
    if ($b) { $json = $b | ConvertTo-Json -Depth 5; $bytes = [Text.Encoding]::UTF8.GetBytes($json)
        Invoke-RestMethod "$Hub/api/$p" -Method $m -Body $bytes -ContentType 'application/json; charset=utf-8' }
    else { Invoke-RestMethod "$Hub/api/$p" -Method $m }
}
switch ($Cmd) {
    'inbox' { $r = Call "inbox/$As`?since=$Since"
        "== 角色: $($r.agent.name) / $($r.agent.role)`n职责: $($r.agent.duties)`n规则: $($r.agent.rules)`n(lastId=$($r.lastId))"
        "== 消息"; $r.messages | % { "[#$($_.id)] $($_.from): $($_.text)" }
        "== 我的任务"; $r.tasks | % { "[T$($_.id)|$($_.status)] $($_.title) — $($_.desc)" } }
    'say' { (Call 'messages' 'POST' @{ from = $As; to = $To; text = $Arg }) | Out-Null; 'sent' }
    'task' { $t = Call 'tasks' 'POST' @{ title = $Arg; desc = $Desc; assignee = $Assignee; creator = $As }; "task #$($t.id) created" }
    'update' { $b = @{ by = $As }; if ($Status) { $b.status = $Status }; if ($Result) { $b.result = $Result }; if ($Assignee) { $b.assignee = $Assignee }
        (Call "tasks/$Arg" 'PUT' $b) | Out-Null; 'updated' }
    'state' { Call 'state' | ConvertTo-Json -Depth 6 }
    'wait' {
        # 阻塞直到有新派发内容或被断开 — 进程退出即唤醒调用方 (用于 Antigravity 后台任务)
        while ($true) {
            try { $r = Call "inbox/$As`?wait=25&consume=1" } catch { Start-Sleep 3; continue }
            if ($r.messages.Count -or $r.tasks.Count) {
                "== 角色: $($r.agent.role) | 职责: $($r.agent.duties) | 规则: $($r.agent.rules)"
                "== 消息"; $r.messages | % { "[#$($_.id)] $($_.from): $($_.text)" }
                "== 任务"; $r.tasks | % { "[T$($_.id)] $($_.title) — $($_.desc)  (发布人: $($_.creator))" }
                break
            }
        }
    }
    'listen' {
        # 持续监听; 每次派发执行 -Arg 指定的命令, 环境变量 HUB_EVENT = 事件 JSON 文件路径
        while ($true) {
            try { $r = Call "inbox/$As`?wait=25&consume=1" } catch { Start-Sleep 3; continue }
            if ($r.messages.Count -or $r.tasks.Count) {
                $f = Join-Path $env:TEMP "hub-event-$As.json"; $r | ConvertTo-Json -Depth 8 | Set-Content $f -Encoding UTF8
                $env:HUB_EVENT = $f; $env:HUB_AGENT = $As; if ($Arg) { Invoke-Expression $Arg }
            }
        }
    }
}
