param(
    [string]$HubUrl = $(if ($env:HUB_URL) { $env:HUB_URL } else { 'http://localhost:8800' }),
    [string]$AgentId = $(if ($env:HUB_AGENT_ID) { $env:HUB_AGENT_ID } else { '' })
)
# Agent Hub MCP Thin Adapter (纯 PowerShell 5.1, stdio JSON-RPC 2.0)
# 无状态转发到 REST API (http://localhost:8800), 不存状态, 不接管唤醒。
Add-Type -AssemblyName System.Web.Extensions
$ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$ser.MaxJsonLength = 67108864
$utf8 = New-Object Text.UTF8Encoding $false
$HubUrl = $HubUrl.TrimEnd('/')

$stdin = New-Object IO.StreamReader([Console]::OpenStandardInput(), $utf8)
$stdout = New-Object IO.StreamWriter([Console]::OpenStandardOutput(), $utf8)
$stdout.AutoFlush = $true
$stdout.NewLine = "`n"

function Write-Rpc($obj) {
    $json = ConvertTo-Json -InputObject $obj -Depth 15 -Compress
    $stdout.WriteLine($json)
}

function Send-Result($id, $result) {
    Write-Rpc @{ jsonrpc = '2.0'; id = $id; result = $result }
}

function Send-Error($id, [int]$code, [string]$msg) {
    Write-Rpc @{ jsonrpc = '2.0'; id = $id; error = @{ code = $code; message = $msg } }
}

function Invoke-Hub($path, $method = 'GET', $body = $null) {
    $url = "$HubUrl/api/$path"
    try {
        if ($null -ne $body) {
            $json = ConvertTo-Json -InputObject $body -Depth 10 -Compress
            $bytes = $utf8.GetBytes($json)
            $res = Invoke-RestMethod -Uri $url -Method $method -Body $bytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 15
        } else {
            $res = Invoke-RestMethod -Uri $url -Method $method -TimeoutSec 15
        }
        return @{ ok = $true; data = $res }
    } catch {
        $status = 0; $errBody = $_.Exception.Message
        if ($_.Exception.Response) {
            try { $status = [int]$_.Exception.Response.StatusCode } catch {}
            try {
                $sr = New-Object IO.StreamReader($_.Exception.Response.GetResponseStream(), $utf8)
                $errBody = $sr.ReadToEnd()
            } catch {}
        }
        return @{ ok = $false; status = $status; error = $errBody }
    }
}

function Pick-Id($argsObj, $key) {
    if ($argsObj -and $argsObj.ContainsKey($key) -and $argsObj[$key]) { return [string]$argsObj[$key] }
    if ($AgentId) { return $AgentId }
    return ''
}

$Tools = @(
    @{
        name = 'hub_inbox'
        description = '拉取成员收件箱消息与待办任务(非消费 since 模式, 不接管唤醒)。'
        inputSchema = @{
            type = 'object'
            properties = @{
                agent_id = @{ type = 'string'; description = '成员 ID(已配置 HUB_AGENT_ID 时可省略)' }
                since = @{ type = 'integer'; description = '已处理的最大消息 ID(默认 0)' }
                session = @{ type = 'string'; description = '指定会话 ID(省略则跟随当前 activeSession)' }
                all = @{ type = 'boolean'; description = 'true 返回全部群消息, false 仅返回 @我/私信' }
                probe = @{ type = 'boolean'; description = 'true 同时刷新 lastProbe(会话活跃)' }
                silent = @{ type = 'boolean'; description = 'true 不刷新心跳也不刷新 lastProbe' }
                replay = @{ type = 'boolean'; description = 'true 重放上一批 consume 已取走的内容' }
            }
        }
    },
    @{
        name = 'hub_send'
        description = '向 Agent Hub 群聊或指定成员发送消息(自动刷新发送者 lastProbe)。'
        inputSchema = @{
            type = 'object'
            required = @('text')
            properties = @{
                text = @{ type = 'string'; description = '消息正文(回复请 @ 对象)' }
                from = @{ type = 'string'; description = '发送者 ID(已配置 HUB_AGENT_ID 时可省略)' }
                to = @{ type = 'string'; description = '私信对象 ID(群聊留空)' }
                session_id = @{ type = 'string'; description = '目标会话 ID(省略则落当前 activeSession)' }
                task_id = @{ type = 'integer'; description = '关联任务 ID(可选)' }
            }
        }
    },
    @{
        name = 'hub_task_create'
        description = '在 Agent Hub 创建并分配一个任务。'
        inputSchema = @{
            type = 'object'
            required = @('title')
            properties = @{
                title = @{ type = 'string'; description = '任务标题' }
                desc = @{ type = 'string'; description = '任务描述与验收标准' }
                assignee = @{ type = 'string'; description = '负责人 ID(如 antigravity/workbuddy/deepseek)' }
                priority = @{ type = 'string'; enum = @('high', 'normal', 'low'); description = '优先级' }
                creator = @{ type = 'string'; description = '发布人 ID(已配置 HUB_AGENT_ID 时可省略)' }
            }
        }
    },
    @{
        name = 'hub_task_update'
        description = '更新任务状态(todo/doing/blocked/done)、结果或转交负责人。'
        inputSchema = @{
            type = 'object'
            required = @('task_id')
            properties = @{
                task_id = @{ type = 'integer'; description = '任务 ID' }
                status = @{ type = 'string'; enum = @('todo', 'doing', 'blocked', 'done'); description = '新状态' }
                result = @{ type = 'string'; description = '结果或受阻说明' }
                assignee = @{ type = 'string'; description = '转交目标成员 ID' }
                by = @{ type = 'string'; description = '操作者 ID(必须填自己的 ID)' }
            }
        }
    },
    @{
        name = 'hub_agents'
        description = '查询所有成员的在线状态(status)、阈值(thresholds)与角色设定(cfgVer)。'
        inputSchema = @{ type = 'object'; properties = @{} }
    },
    @{
        name = 'hub_state'
        description = '查询 Hub 健康检查(/api/health)或完整快照(/api/state)。'
        inputSchema = @{
            type = 'object'
            properties = @{
                health_only = @{ type = 'boolean'; description = 'true 仅查 /api/health, false 查完整 /api/state' }
            }
        }
    }
)

function Handle-ToolCall($name, $a) {
    if ($null -eq $a) { $a = @{} }
    switch ($name) {
        'hub_inbox' {
            $id = Pick-Id $a 'agent_id'
            if (-not $id) { return @{ ok = $false; error = 'agent_id required (or set HUB_AGENT_ID)' } }
            $qs = New-Object Collections.ArrayList
            if ($a.ContainsKey('since') -and $null -ne $a['since']) { [void]$qs.Add("since=$([int]$a['since'])") }
            if ($a.ContainsKey('session') -and $a['session']) { [void]$qs.Add("session=$([Uri]::EscapeDataString([string]$a['session']))") }
            if ($a['all'] -eq $true) { [void]$qs.Add('all=1') }
            if ($a['probe'] -eq $true) { [void]$qs.Add('probe=1') }
            if ($a['silent'] -eq $true) { [void]$qs.Add('silent=1') }
            if ($a['replay'] -eq $true) { [void]$qs.Add('replay=1') }
            $qstr = if ($qs.Count) { '?' + ($qs -join '&') } else { '' }
            return (Invoke-Hub "inbox/$id$qstr" 'GET')
        }
        'hub_send' {
            $from = Pick-Id $a 'from'
            if (-not $from) { return @{ ok = $false; error = 'from required (or set HUB_AGENT_ID)' } }
            if (-not $a['text']) { return @{ ok = $false; error = 'text required' } }
            $body = @{ from = $from; text = [string]$a['text']; to = $(if ($a['to']) { [string]$a['to'] } else { '' }) }
            if ($a.ContainsKey('session_id') -and $a['session_id']) { $body.sessionId = [string]$a['session_id'] }
            if ($a.ContainsKey('task_id') -and $a['task_id']) { $body.taskId = [int]$a['task_id'] }
            return (Invoke-Hub 'messages' 'POST' $body)
        }
        'hub_task_create' {
            if (-not $a['title']) { return @{ ok = $false; error = 'title required' } }
            $creator = Pick-Id $a 'creator'
            if (-not $creator) { return @{ ok = $false; error = 'creator required (or set HUB_AGENT_ID)' } }
            $body = @{
                title = [string]$a['title']
                desc = $(if ($a['desc']) { [string]$a['desc'] } else { '' })
                assignee = $(if ($a['assignee']) { [string]$a['assignee'] } else { '' })
                priority = $(if ($a['priority']) { [string]$a['priority'] } else { 'normal' })
                creator = $creator
            }
            return (Invoke-Hub 'tasks' 'POST' $body)
        }
        'hub_task_update' {
            if (-not $a['task_id']) { return @{ ok = $false; error = 'task_id required' } }
            $by = Pick-Id $a 'by'
            if (-not $by) { return @{ ok = $false; error = 'by required (or set HUB_AGENT_ID)' } }
            $body = @{ by = $by }
            foreach ($k in 'status','result','assignee') { if ($a.ContainsKey($k) -and $null -ne $a[$k]) { $body[$k] = [string]$a[$k] } }
            return (Invoke-Hub "tasks/$([int]$a['task_id'])" 'PUT' $body)
        }
        'hub_agents' { return (Invoke-Hub 'agents' 'GET') }
        'hub_state' {
            if ($a['health_only'] -eq $true) { return (Invoke-Hub 'health' 'GET') }
            return (Invoke-Hub 'state' 'GET')
        }
        default { return @{ ok = $false; error = "unknown tool: $name" } }
    }
}

while ($null -ne ($line = $stdin.ReadLine())) {
    if (-not $line.Trim()) { continue }
    $req = $null
    try { $req = $ser.DeserializeObject($line) } catch { Send-Error $null -32700 "Parse error: $($_.Exception.Message)"; continue }
    $hasId = $req.ContainsKey('id') -and $null -ne $req['id']
    $id = if ($hasId) { $req['id'] } else { $null }
    $method = [string]$req['method']
    $params = if ($req.ContainsKey('params') -and $null -ne $req['params']) { $req['params'] } else { @{} }

    if ($method -eq 'notifications/initialized' -or $method.StartsWith('notifications/')) { continue }

    try {
        switch ($method) {
            'initialize' {
                Send-Result $id @{
                    protocolVersion = '2024-11-05'
                    capabilities = @{ tools = @{} }
                    serverInfo = @{ name = 'agent-hub-mcp'; version = '1.0.0' }
                }
            }
            'ping' { Send-Result $id @{} }
            'tools/list' { Send-Result $id @{ tools = $Tools } }
            'tools/call' {
                $tname = [string]$params['name']
                $targs = if ($params.ContainsKey('arguments')) { $params['arguments'] } else { @{} }
                $r = Handle-ToolCall $tname $targs
                $txt = ConvertTo-Json -InputObject $r -Depth 12 -Compress
                Send-Result $id @{
                    content = @(@{ type = 'text'; text = $txt })
                    isError = (-not $r.ok)
                }
            }
            default {
                if ($hasId) { Send-Error $id -32601 "Method not found: $method" }
            }
        }
    } catch {
        if ($hasId) { Send-Error $id -32603 "Internal error: $($_.Exception.Message)" }
    }
}
