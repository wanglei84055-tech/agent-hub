param([int]$Port = 8800)
# Agent Hub 中枢控制台服务 (纯 PowerShell, 无需 Python/Node)
Add-Type -AssemblyName System.Web.Extensions
$ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$ser.MaxJsonLength = 67108864
$utf8 = New-Object Text.UTF8Encoding $false
$root = $PSScriptRoot
$dataFile = Join-Path $root 'data.json'
$script:workspaceRoot = if ($env:HUB_WORKSPACE_ROOT) { $env:HUB_WORKSPACE_ROOT } else { Split-Path -Parent $root }
$script:sharedDir = if ($env:HUB_SHARED_DIR) { $env:HUB_SHARED_DIR } else { Join-Path $script:workspaceRoot 'shared' }
if (-not (Test-Path -LiteralPath $script:sharedDir)) { New-Item -ItemType Directory -Path $script:sharedDir -Force | Out-Null }
$script:maxUploadBytes = 52428800  # 50 MB
$lanKeyFile = Join-Path $root 'lan-key.txt'
$script:lanKey = if (Test-Path -LiteralPath $lanKeyFile) { ([IO.File]::ReadAllText($lanKeyFile, $utf8)).Trim() } else { '' }
$script:lanIps = @([Net.Dns]::GetHostAddresses([Net.Dns]::GetHostName()) | Where-Object { $_.AddressFamily -eq 'InterNetwork' -and -not [Net.IPAddress]::IsLoopback($_) -and $_.IPAddressToString -notlike '169.254.*' -and $_.IPAddressToString -notlike '172.25.*' } | ForEach-Object { $_.IPAddressToString })
$script:startedAt = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
$script:thresholds = @{ online = 35000; working = 60000; stale = 300000 }

# 单实例互斥锁 (必须在 Load-Db 之前拿到, 防止双实例交替覆盖 data.json)
$script:mutex = New-Object System.Threading.Mutex($false, "Global\AgentHub$Port")
$script:hasMutex = $false
try { $script:hasMutex = $script:mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $script:hasMutex = $true }
if (-not $script:hasMutex) {
    Write-Host "already running on port $Port (mutex held by another instance)"
    exit 3
}

function Now { [DateTimeOffset]::Now.ToUnixTimeMilliseconds() }

function Default-Workspace {
    return @{
        root = $script:workspaceRoot
        hubDir = $root
        extraPaths = @()
        notes = '多 Agent 共同工作目录; 大文件落盘此目录, 群消息里只发路径与摘要。'
        version = 1
        updatedAt = (Now)
        updatedBy = 'user'
    }
}

function Default-ModelConfig($id) {
    switch ($id) {
        'antigravity' { return @{
            sessionModel = 'Gemini 4 Neon (Medium)'
            sessionEffort = 'medium'
            sessionSwitch = 'none'
            subagentSwitch = 'tier'
            availableModels = @('inherit', 'pro', 'flash', 'flash_lite')
            availableEfforts = @()
            desiredModel = 'inherit'
            desiredEffort = ''
            appliedModel = 'inherit'
            appliedEffort = ''
            applyStatus = 'applied'
            note = '主会话模型/强度由 IDE UI 控制(只读); 此处切换真实作用于子代理派发档位。'
        } }
        'deepseek' { return @{
            sessionModel = 'deepseek-account/deepseek-flash'
            sessionEffort = 'default(high)'
            sessionSwitch = 'none'
            subagentSwitch = 'tier'
            availableModels = @('deepseek-account/deepseek-flash')
            availableEfforts = @('off', 'low', 'high', 'max')
            desiredModel = 'deepseek-account/deepseek-flash'
            desiredEffort = 'high'
            appliedModel = 'deepseek-account/deepseek-flash'
            appliedEffort = 'high'
            applyStatus = 'applied'
            note = '主会话单路由且不可热切(只读); 此处切换真实作用于子代理 reasoning_effort。'
        } }
        'workbuddy' { return @{
            sessionModel = 'minimax-M4'
            sessionEffort = ''
            sessionSwitch = 'none'
            subagentSwitch = 'none'
            availableModels = @('minimax-M4')
            availableEfforts = @()
            desiredModel = 'minimax-M4'
            desiredEffort = ''
            appliedModel = 'minimax-M4'
            appliedEffort = ''
            applyStatus = 'unsupported'
            note = '会话模型为 minimax-M4, 思考强度不可观测, 无运行时切换接口(只读展示)。'
        } }
        default { return @{
            sessionModel = 'unknown'; sessionEffort = ''; sessionSwitch = 'none'; subagentSwitch = 'none'
            availableModels = @(); availableEfforts = @(); desiredModel = ''; desiredEffort = ''
            appliedModel = ''; appliedEffort = ''; applyStatus = 'unsupported'; note = ''
        } }
    }
}

function New-Default {
    $now = (Now)
    $s1 = @{ id = 's1'; title = '默认会话'; created = $now; updated = $now }
    $db = @{ nextMsg = 1; nextTask = 1; nextSession = 2; activeSession = 's1'; sessions = (New-Object Collections.ArrayList (,@($s1))); workspace = (Default-Workspace); agents = (New-Object Collections.ArrayList); messages = (New-Object Collections.ArrayList); tasks = (New-Object Collections.ArrayList) }
    $defs = @(
        @{ id='user'; name='我(用户)'; emoji='👤'; color='#f59e0b'; kind='human'; role='总指挥'; duties='发布目标、拍板决策、验收结果。'; rules=''; skills=''; },
        @{ id='antigravity'; name='Antigravity'; emoji='🚀'; color='#6366f1'; kind='ai'; role='架构师 / 全栈工程师'; duties='拆解任务、编写与重构代码、执行命令、调试、最终集成验证。'; rules='高风险操作先请示用户; 完成后回报结果。'; skills='代码编写, 命令行, 文件操作, 浏览器, 子代理' },
        @{ id='workbuddy'; name='WorkBuddy'; emoji='🧑‍💼'; color='#10b981'; kind='ai'; role='办公 / 日常事务助理'; duties='文档整理、信息检索、日程与流程类事务、常规自动化。'; rules='遇到代码类大任务转交 antigravity 或 deepseek。'; skills='文档, 检索, 自动化' },
        @{ id='deepseek'; name='DeepSeek Harness'; emoji='🐋'; color='#0ea5e9'; kind='ai'; role='推理 / 深度分析'; duties='复杂推理、方案评审、长文本分析、代码审查与二次意见。'; rules='给出结论时附带理由与风险。'; skills='推理, 审查, 分析' }
    )
    foreach ($d in $defs) { $d.status = 'unknown'; $d.lastSeen = 0; $d.lastProbe = 0; $d.enabled = $true; $d.connected = $true; $d.cursor = 1; [void]$db.agents.Add($d) }
    $m = @{ id = 1; ts = $now; from = 'system'; to = ''; text = '欢迎来到 Agent Hub。在这里聊天、发布任务、@成员 协作。'; mentions = @(); taskId = 0; sessionId = 's1' }
    [void]$db.messages.Add($m); $db.nextMsg = 2
    return $db
}

function Load-Db {
    if (Test-Path $dataFile) {
        $o = $ser.DeserializeObject([IO.File]::ReadAllText($dataFile, $utf8))
        foreach ($k in 'agents','messages','tasks') { $o[$k] = New-Object Collections.ArrayList (,@($o[$k])) }
        if ($null -eq $o.sessions -or $o.sessions.Count -eq 0) {
            $now = (Now)
            $o.sessions = New-Object Collections.ArrayList (,@(@{ id = 's1'; title = '默认会话'; created = $now; updated = $now }))
            $o.activeSession = 's1'
            $o.nextSession = 2
        } else {
            $o.sessions = New-Object Collections.ArrayList (,@($o.sessions))
            if (-not $o.activeSession) { $o.activeSession = $o.sessions[0].id }
            if (-not $o.nextSession) { $o.nextSession = $o.sessions.Count + 1 }
        }
        foreach ($m in $o.messages) { if (-not $m.sessionId) { $m.sessionId = 's1' } }
        foreach ($a in $o.agents) {
            if ($null -eq $a.connected) { $a.connected = $true }
            if ($null -eq $a.cursor) { $a.cursor = $o.nextMsg - 1 }
            if ($a.kind -eq 'ai' -and $null -eq $a.modelConfig) { $a.modelConfig = (Default-ModelConfig $a.id) }
            # 启动时清零易失观测值, 避免重启后用陈旧时间戳误判在线/离线
            $a.lastSeen = 0
            $a.lastProbe = 0
        }
        if ($null -eq $o.workspace) { $o.workspace = (Default-Workspace) }
        if ($null -eq $o.fileMeta) { $o.fileMeta = @{} }
        return $o
    }
    return (New-Default)
}
function ToJson($o) { ConvertTo-Json -InputObject $o -Depth 10 -Compress }
$script:ver = 0
$script:waiters = New-Object Collections.ArrayList
$script:parked = $false
function Save-Db {
    $script:ver++
    $tmp = "$dataFile.tmp"
    $bytes = $utf8.GetBytes((ToJson $script:db))
    $fs = New-Object IO.FileStream($tmp, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush($true) } finally { $fs.Dispose() }
    Move-Item -LiteralPath $tmp -Destination $dataFile -Force
}
$script:db = Load-Db
Save-Db

function Find-Agent($id) { foreach ($a in $script:db.agents) { if ($a.id -eq $id) { return $a } } return $null }
function Find-Task($id) { foreach ($t in $script:db.tasks) { if ([int]$t.id -eq [int]$id) { return $t } } return $null }
function Find-Session($id) { foreach ($s in $script:db.sessions) { if ($s.id -eq $id) { return $s } } return $null }
function ToArr($x) {
    $al = New-Object Collections.ArrayList
    if ($null -ne $x) { foreach ($i in @($x)) { [void]$al.Add($i) } }
    return ,$al
}
function Get-SessionsView {
    $counts = @{}
    foreach ($m in $script:db.messages) { $sid = if ($m.sessionId) { $m.sessionId } else { 's1' }; $counts[$sid] = 1 + [int]$counts[$sid] }
    $out = New-Object Collections.ArrayList
    foreach ($s in $script:db.sessions) {
        [void]$out.Add(@{ id = $s.id; title = $s.title; created = $s.created; updated = $s.updated; msgCount = [int]$counts[$s.id] })
    }
    return ,$out
}

function Get-Mentions($text) {
    $res = @()
    $all = $text -match '(?i)@all(?![\w])'
    foreach ($a in $script:db.agents) {
        if ($all -and $a.kind -eq 'ai') { $res += $a.id; continue }
        if ($text -match ('(?i)@' + [regex]::Escape($a.id) + '(?![\w])') -or $text.Contains('@' + $a.name)) { $res += $a.id }
    }
    return ,$res
}

function Add-Msg($from, $to, $text, $taskId = 0, $sessionId = '') {
    $sid = if ($sessionId) { $sessionId } else { $script:db.activeSession }
    $now = (Now)
    $m = @{ id = $script:db.nextMsg; ts = $now; from = $from; to = $to; text = $text; mentions = (Get-Mentions $text); taskId = $taskId; sessionId = $sid }
    $script:db.nextMsg++
    [void]$script:db.messages.Add($m)
    $sess = Find-Session $sid; if ($sess) { $sess.updated = $now }
    while ($script:db.messages.Count -gt 5000) { $script:db.messages.RemoveAt(0) }
    return $m
}

function Get-Cursor($a, $sid) {
    if ($a.cursors -is [System.Collections.IDictionary] -and $a.cursors.ContainsKey($sid)) { return [int]$a.cursors[$sid] }
    if ($sid -eq 's1') { return [int]$a.cursor }
    return 0
}
# 待派发给某成员的内容: @/私信消息(仅当前激活会话, 按会话独立游标) + 未派发的任务
function Get-Pending($a, $all = $false) {
    $asid = $script:db.activeSession
    $cur = Get-Cursor $a $asid
    $msgs = @($script:db.messages | Where-Object { $_.id -gt $cur -and $_.sessionId -eq $asid -and $_.from -ne $a.id -and ($all -or (-not ($_.from -eq 'system' -and $_.taskId -gt 0 -and -not $_.to) -and ($_.to -eq $a.id -or $_.mentions -contains $a.id))) })
    $tasks = @($script:db.tasks | Where-Object { $_.assignee -eq $a.id -and -not $_.dispatched -and ($_.status -eq 'todo' -or $_.status -eq 'doing') })
    return @{ messages = $msgs; tasks = $tasks; sessionId = $asid }
}
function Consume($a, $p) {
    $asid = if ($p.sessionId) { $p.sessionId } else { $script:db.activeSession }
    if (-not ($a.cursors -is [System.Collections.IDictionary])) { $a.cursors = @{ s1 = [int]$a.cursor } }
    if (-not ($a.prevCursors -is [System.Collections.IDictionary])) { $a.prevCursors = @{} }
    $old = Get-Cursor $a $asid
    $a.prevCursors[$asid] = $old
    $a.prevCursor = $old
    $maxId = $old
    foreach ($m in $script:db.messages) { if ($m.sessionId -eq $asid -and $m.id -gt $maxId) { $maxId = [int]$m.id } }
    $a.cursors[$asid] = $maxId
    if ($asid -eq 's1') { $a.cursor = $maxId }
    foreach ($t in $p.tasks) { $t.dispatched = $true }
    Save-Db
}

function Touch($id, [switch]$Probe) {
    if (-not $id) { return }
    $a = Find-Agent $id
    if ($a) {
        $now = (Now)
        $a.lastSeen = $now
        if ($Probe) { $a.lastProbe = $now }
    }
}

function Compute-Status($a, $now) {
    if ($a.kind -eq 'human') { return 'online' }
    if ($a.connected -eq $false) { return 'disconnected' }
    $ls = [long]$a.lastSeen; $lp = [long]$a.lastProbe
    if ($ls -le 0 -and $lp -le 0) { return 'unknown' }
    $seenAge = if ($ls -gt 0) { $now - $ls } else { [long]::MaxValue }
    $probeAge = if ($lp -gt 0) { $now - $lp } else { [long]::MaxValue }
    if ($lp -gt 0 -and $probeAge -le $script:thresholds.working -and $seenAge -gt $script:thresholds.online) { return 'working' }
    if ($ls -gt 0 -and $seenAge -le $script:thresholds.online) {
        if ($lp -le 0) { return 'unverified' }
        if ($probeAge -le $script:thresholds.working) { return 'online' }
        if ($probeAge -le $script:thresholds.stale) { return 'suspect' }
        return 'stale'
    }
    if ($ls -gt 0 -and $seenAge -le $script:thresholds.stale) { return 'waiting' }
    return 'offline'
}

function Refresh-Statuses($now) {
    foreach ($a in $script:db.agents) { $a.status = (Compute-Status $a $now) }
}

function Send($ctx, $obj, $code = 200) {
    $bytes = $utf8.GetBytes((ToJson $obj))
    $ctx.Response.StatusCode = $code
    $ctx.Response.ContentType = 'application/json; charset=utf-8'
    $ctx.Response.ContentLength64 = $bytes.Length
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $ctx.Response.OutputStream.Flush()
}

function Release-Waiters {
    foreach ($w in @($script:waiters)) {
        $a = Find-Agent $w.me
        $done = $false; $resp = $null
        if (-not $a) { $done = $true; $resp = @{ error = 'no agent' } }
        else {
            $a.lastSeen = (Now)
            if ($a.connected -and $w.ver -ne $script:ver) {
                $w.ver = $script:ver
                $p = Get-Pending $a $w.all
                if ($p.messages.Count -or $p.tasks.Count) { $done = $true; $resp = @{ agent = $a; connected = $true; messages = $p.messages; tasks = $p.tasks; lastId = ($script:db.nextMsg - 1) }; Consume $a $p }
            }
            if (-not $done -and ((Now) -gt $w.deadline -or $w.connected -ne $a.connected)) { $done = $true; $resp = @{ agent = $a; connected = $a.connected; messages = @(); tasks = @(); lastId = ($script:db.nextMsg - 1) } }
        }
        if ($done) {
            [void]$script:waiters.Remove($w)
            try { Send $w.ctx $resp } catch {}
            try { $w.ctx.Response.Close() } catch {}
        }
    }
}

function Resolve-SafeSharedPath([string]$rel) {
    if (-not $rel) { return $null }
    $decoded = [Uri]::UnescapeDataString($rel).Replace('/', '\').TrimStart('\')
    if (-not $decoded -or $decoded.Contains('..') -or $decoded.Contains(':') -or $decoded.IndexOf([char]0) -ge 0) { return $null }
    $base = [IO.Path]::GetFullPath($script:sharedDir).TrimEnd('\') + '\'
    $full = [IO.Path]::GetFullPath((Join-Path $script:sharedDir $decoded))
    if (-not $full.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    return $full
}

function Get-FileCategory([string]$ext) {
    switch ($ext.ToLowerInvariant()) {
        { $_ -in '.png','.jpg','.jpeg','.gif','.webp','.svg','.bmp' } { return 'image' }
        { $_ -in '.html','.htm' } { return 'html' }
        { $_ -in '.doc','.docx','.pdf','.md','.txt','.rtf','.ppt','.pptx','.xls','.xlsx','.csv' } { return 'doc' }
        { $_ -in '.ps1','.sh','.py','.js','.ts','.json','.yml','.yaml','.toml','.css','.xml','.bat' } { return 'code' }
        default { return 'other' }
    }
}

function Get-MimeType([string]$path) {
    switch ([IO.Path]::GetExtension($path).ToLowerInvariant()) {
        '.png'  { return 'image/png' }
        '.jpg'  { return 'image/jpeg' }
        '.jpeg' { return 'image/jpeg' }
        '.gif'  { return 'image/gif' }
        '.webp' { return 'image/webp' }
        '.svg'  { return 'image/svg+xml' }
        '.pdf'  { return 'application/pdf' }
        '.txt'  { return 'text/plain; charset=utf-8' }
        '.md'   { return 'text/markdown; charset=utf-8' }
        '.json' { return 'application/json; charset=utf-8' }
        '.csv'  { return 'text/csv; charset=utf-8' }
        '.html' { return 'text/html; charset=utf-8' }
        '.mp4'  { return 'video/mp4' }
        default { return 'application/octet-stream' }
    }
}

function Get-LanInfo {
    $ip = if ($script:lanIps.Count -gt 0) { $script:lanIps[0] } else { '' }
    return @{
        lanIps = (ToArr $script:lanIps)
        port = $Port
        webUrl = $(if ($ip) { "http://${ip}:${Port}/" } else { "http://localhost:${Port}/" })
        smbPath = $(if ($ip) { "\\${ip}\shared" } else { $script:sharedDir })
        sharedDir = $script:sharedDir
        maxUploadMB = [int]($script:maxUploadBytes / 1048576)
        authEnabled = [bool]($script:lanKey.Length -gt 0)
    }
}

function Handle($ctx) {
    $req = $ctx.Request
    $path = $req.Url.AbsolutePath.TrimEnd('/')
    $method = $req.HttpMethod
    $q = $req.QueryString
    if ($method -eq 'OPTIONS') { $ctx.Response.StatusCode = 204; return }
    if ($path -eq '/favicon.ico') { $ctx.Response.StatusCode = 204; return }
    if ($path -eq '' -or $path -eq '/index.html') {
        $bytes = [IO.File]::ReadAllBytes((Join-Path $root 'index.html'))
        $ctx.Response.ContentType = 'text/html; charset=utf-8'
        $ctx.Response.ContentLength64 = $bytes.Length
        $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $ctx.Response.OutputStream.Flush(); return
    }
    # 局域网非本机访问口令校验 (本机 127.0.0.1 / ::1 免密, 不影响本地 AI 客户端; 路由大小写不敏感; 空口令时拒绝非本机访问)
    $isLocal = $false
    try { $isLocal = [Net.IPAddress]::IsLoopback($req.RemoteEndPoint.Address) } catch {}
    if (-not $isLocal -and $path.StartsWith('/api/', [StringComparison]::OrdinalIgnoreCase)) {
        if (-not $script:lanKey) { Send $ctx @{ error = 'lan_disabled'; message = '未配置有效口令, 已拒绝局域网访问' } 403; return }
        $provided = if ($req.Headers['X-Hub-Key']) { [string]$req.Headers['X-Hub-Key'] } else { [string]$q['key'] }
        if ($provided -ne $script:lanKey) {
            Send $ctx @{ error = 'lan_auth_required'; message = '局域网访问需要口令 (X-Hub-Key)' } 401; return
        }
    }
    # 二进制文件上传 (在 JSON 解析之前处理, 避免二进制流触发 UTF-8 报错)
    if ($path -eq '/api/files/upload' -and $method -eq 'POST') {
        $rawName = if ($req.Headers['X-File-Name']) { [string]$req.Headers['X-File-Name'] } else { [string]$q['name'] }
        if (-not $rawName) { Send $ctx @{ error = 'filename required (X-File-Name or ?name=)' } 400; return }
        $safeName = [IO.Path]::GetFileName([Uri]::UnescapeDataString($rawName)).Trim()
        $safeName = $safeName -replace '[<>:"/\\|?*\x00-\x1f]', '_'
        if (-not $safeName -or $safeName -eq '.' -or $safeName -eq '..') { Send $ctx @{ error = 'invalid filename' } 400; return }
        if ($req.ContentLength64 -gt $script:maxUploadBytes) { Send $ctx @{ error = "file too large (max $([int]($script:maxUploadBytes/1048576))MB; use SMB for larger files)" } 413; return }
        $dst = Resolve-SafeSharedPath $safeName
        if (-not $dst) { Send $ctx @{ error = 'unsafe path' } 400; return }
        $tmp = "$dst.uploading"
        $total = 0L
        $fs = New-Object IO.FileStream($tmp, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $tooBig = $false
        try {
            $buf = New-Object byte[] 65536
            while (($n = $req.InputStream.Read($buf, 0, $buf.Length)) -gt 0) {
                $total += $n
                if ($total -gt $script:maxUploadBytes) { $tooBig = $true; break }
                $fs.Write($buf, 0, $n)
            }
            if (-not $tooBig) { $fs.Flush($true) }
        } finally { $fs.Dispose() }
        if ($tooBig) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue; Send $ctx @{ error = "file exceeds $([int]($script:maxUploadBytes/1048576))MB limit" } 413; return }
        Move-Item -LiteralPath $tmp -Destination $dst -Force
        $by = if ($q['by']) { [string]$q['by'] } else { 'user' }
        $sid = if ($q['session'] -and (Find-Session $q['session'])) { [string]$q['session'] } else { $script:db.activeSession }
        if (-not ($script:db.fileMeta -is [System.Collections.IDictionary])) { $script:db.fileMeta = @{} }
        $script:db.fileMeta[$safeName] = @{ sessionId = $sid; uploader = $by; uploadedAt = (Now) }
        $url = '/api/files/' + [Uri]::EscapeDataString($safeName)
        if ($q['notify'] -ne '0') {
            $kb = if ($total -lt 1048576) { "{0:N1} KB" -f ($total / 1024) } else { "{0:N2} MB" -f ($total / 1048576) }
            [void](Add-Msg 'system' '' "📎 $by 上传了共享文件: $safeName ($kb) — 本地路径: $dst" 0 $sid)
        }
        Save-Db
        Touch $by -Probe
        Send $ctx @{ ok = $true; name = $safeName; size = $total; path = $dst; url = $url; sessionId = $sid }; return
    }
    $body = @{}
    if ($req.HasEntityBody) {
        $strict = New-Object Text.UTF8Encoding($false, $true)
        $sr = New-Object IO.StreamReader($req.InputStream, $strict)
        try { $raw = $sr.ReadToEnd() } catch { Send $ctx @{ error = 'body must be valid UTF-8' } 400; return }
        $bad = $raw.Contains([string][char]0xFFFD)
        if (-not $bad -and $raw.Contains('???')) {
            # 判定(采纳 deepseek #107): 某个字符串值含连续 3+ 个问号 且 不含任何 CJK 字符 => 视为中文被代码页转成了问号
            foreach ($m in [regex]::Matches($raw, '"(?:[^"\\]|\\.)*"')) {
                $s = $m.Value
                if ($s -match '\?\?\?' -and $s -notmatch '[\u3400-\u9fff\uff00-\uffef]') {
                    $core = ($s.Trim('"') -replace '[\s/\\,;:|\-_.]', ''); $qCount = ($core.ToCharArray() | Where-Object { $_ -eq '?' }).Count
                    if ($core.Length -gt 0 -and ($qCount / $core.Length) -ge 0.7) { $bad = $true; break }
                }
            }
        }
        if ($bad) { Send $ctx @{ error = 'rejected: suspected encoding corruption (U+FFFD or question-mark-filled text); send UTF-8 bytes' } 400; return }
        if ($raw.Trim()) { $body = $ser.DeserializeObject($raw) }
    }
    $seg = $path.Split('/')   # '', 'api', 'x', 'id'
    if ($seg.Length -lt 3 -or $seg[1] -ne 'api') { Send $ctx @{ error = 'not found' } 404; return }
    $res = $seg[2]; $rid = if ($seg.Length -gt 3) { $seg[3] } else { $null }; $sub = if ($seg.Length -gt 4) { $seg[4] } else { $null }

    switch ($res) {
        'files' {
            $rel = if ($seg.Length -gt 3) { ($seg[3..($seg.Length - 1)] -join '/') } else { '' }
            if ($rel -eq 'meta' -and ($method -eq 'PUT' -or $method -eq 'POST')) {
                $actor = if ($body.by) { [string]$body.by } else { [string]$q['by'] }
                if ($actor -ne 'user' -and $actor -ne 'antigravity') { Send $ctx @{ error = 'forbidden: only user/antigravity may tag files' } 403; return }
                $frel = ([string]$body.rel).Trim()
                if (-not $frel) { Send $ctx @{ error = 'rel required' } 400; return }
                if (-not ($script:db.fileMeta -is [System.Collections.IDictionary])) { $script:db.fileMeta = @{} }
                $nsid = if ($body.sessionId) { [string]$body.sessionId } else { 'unassigned' }
                $script:db.fileMeta[$frel] = @{ sessionId = $nsid; updatedBy = $actor; updatedAt = (Now) }
                Save-Db; Send $ctx @{ ok = $true; rel = $frel; sessionId = $nsid }; return
            }
            if ($method -eq 'GET' -and -not $rel) {
                $base = [IO.Path]::GetFullPath($script:sharedDir).TrimEnd('\') + '\'
                $sessMap = @{}
                foreach ($s in $script:db.sessions) { $sessMap[$s.id] = $s.title }
                $items = New-Object Collections.ArrayList
                Get-ChildItem -LiteralPath $script:sharedDir -File -Recurse -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending | ForEach-Object {
                    if ($_.Name.EndsWith('.uploading')) { return }
                    $r = $_.FullName.Substring($base.Length).Replace('\', '/')
                    $ext = $_.Extension.ToLowerInvariant()
                    $cat = Get-FileCategory $ext
                    $isImg = ($cat -eq 'image')
                    $fsid = ''
                    if ($script:db.fileMeta -is [System.Collections.IDictionary] -and $script:db.fileMeta.ContainsKey($r) -and $script:db.fileMeta[$r].sessionId) {
                        $fsid = [string]$script:db.fileMeta[$r].sessionId
                    } else {
                        # 自动从聊天记录中反推该文件最初在哪个会话产出/提及
                        foreach ($m in $script:db.messages) {
                            if ($m.text -and $m.text.Contains($_.Name)) { $fsid = if ($m.sessionId) { [string]$m.sessionId } else { 's1' }; break }
                        }
                    }
                    if (-not $fsid) { $fsid = 'unassigned' }
                    $stitle = if ($sessMap.ContainsKey($fsid)) { $sessMap[$fsid] } else { '未归类' }
                    [void]$items.Add(@{
                        name = $_.Name; rel = $r; path = $_.FullName; size = $_.Length; ext = $ext; category = $cat
                        sessionId = $fsid; sessionTitle = $stitle
                        mtime = ([DateTimeOffset]$_.LastWriteTimeUtc).ToUnixTimeMilliseconds()
                        url = '/api/files/' + (($r.Split('/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/')
                        isImage = $isImg
                    })
                }
                Send $ctx @{ files = $items; sessions = (Get-SessionsView); activeSession = $script:db.activeSession; lanInfo = (Get-LanInfo) }
            } elseif ($method -eq 'GET' -and $rel) {
                $full = Resolve-SafeSharedPath $rel
                if (-not $full -or -not (Test-Path -LiteralPath $full -PathType Leaf)) { Send $ctx @{ error = 'file not found or invalid path' } 404; return }
                $mime = Get-MimeType $full
                $ctx.Response.ContentType = $mime
                $fn = [IO.Path]::GetFileName($full)
                $disp = if ($q['download'] -eq '1' -or $mime -eq 'application/octet-stream') { 'attachment' } else { 'inline' }
                $ctx.Response.KeepAlive = $false
                $ctx.Response.AddHeader('Content-Disposition', "$disp; filename*=UTF-8''$([Uri]::EscapeDataString($fn))")
                $fs = [IO.File]::OpenRead($full)
                try { $ctx.Response.ContentLength64 = $fs.Length; $fs.CopyTo($ctx.Response.OutputStream); $ctx.Response.OutputStream.Flush() } finally { $fs.Dispose() }
            } elseif ($method -eq 'DELETE' -and $rel) {
                $actor = if ($body.by) { [string]$body.by } else { [string]$q['by'] }
                if ($actor -ne 'user' -and $actor -ne 'antigravity') { Send $ctx @{ error = 'forbidden: only user/antigravity may delete files' } 403; return }
                $full = Resolve-SafeSharedPath $rel
                if (-not $full -or -not (Test-Path -LiteralPath $full -PathType Leaf)) { Send $ctx @{ error = 'file not found' } 404; return }
                Remove-Item -LiteralPath $full -Force
                Send $ctx @{ ok = $true }
            } else { Send $ctx @{ error = 'method not allowed' } 405 }
        }
        'sessions' {
            if ($method -eq 'GET') {
                Send $ctx @{ activeSession = $script:db.activeSession; sessions = (Get-SessionsView) }
            } elseif ($method -eq 'POST') {
                $actor = if ($body.by) { [string]$body.by } else { 'user' }
                $now = (Now)
                $sid = "s$($script:db.nextSession)"
                $script:db.nextSession++
                $title = if ($body.title -and ([string]$body.title).Trim()) { ([string]$body.title).Trim() } else { "新会话 #$($script:db.nextSession - 1)" }
                $s = @{ id = $sid; title = $title; created = $now; updated = $now }
                [void]$script:db.sessions.Add($s)
                if ($body.activate -ne $false) { $script:db.activeSession = $sid }
                [void](Add-Msg 'system' '' "🆕 已开启新会话「$title」($sid), 上下文已隔离 (by $actor)" 0 $sid)
                Touch $actor -Probe; Save-Db
                Send $ctx @{ session = $s; activeSession = $script:db.activeSession; sessions = (Get-SessionsView) }
            } elseif ($method -eq 'PUT' -or $method -eq 'PATCH') {
                $s = Find-Session $rid
                if (-not $s) { Send $ctx @{ error = 'no session' } 404; return }
                $actor = if ($body.by) { [string]$body.by } else { 'user' }
                if ($body.ContainsKey('title') -and ([string]$body.title).Trim()) { $s.title = ([string]$body.title).Trim(); $s.updated = (Now) }
                if ($body.activate -eq $true) { $script:db.activeSession = $s.id }
                Touch $actor -Probe; Save-Db
                Send $ctx @{ session = $s; activeSession = $script:db.activeSession; sessions = (Get-SessionsView) }
            } elseif ($method -eq 'DELETE') {
                if ($script:db.sessions.Count -le 1) { Send $ctx @{ error = 'cannot delete the last remaining session' } 400; return }
                $s = Find-Session $rid
                if (-not $s) { Send $ctx @{ error = 'no session' } 404; return }
                [void]$script:db.sessions.Remove($s)
                $kept = New-Object Collections.ArrayList
                foreach ($m in $script:db.messages) { if ($m.sessionId -ne $rid) { [void]$kept.Add($m) } }
                $script:db.messages = $kept
                if ($script:db.activeSession -eq $rid) { $script:db.activeSession = $script:db.sessions[0].id }
                if ($script:db.fileMeta -is [System.Collections.IDictionary]) {
                    foreach ($fk in @($script:db.fileMeta.Keys)) {
                        if ($script:db.fileMeta[$fk].sessionId -eq $rid) { $script:db.fileMeta[$fk].sessionId = 'unassigned' }
                    }
                }
                Save-Db
                Send $ctx @{ ok = $true; activeSession = $script:db.activeSession; sessions = (Get-SessionsView) }
            } else { Send $ctx @{ error = 'method not allowed' } 405 }
        }
        'workspace' {
            if ($method -eq 'GET') {
                $ws = $script:db.workspace
                $ws.exists = (Test-Path -LiteralPath $ws.root)
                Send $ctx $ws
            } elseif ($method -eq 'PUT' -or $method -eq 'PATCH') {
                $actor = if ($body.by) { [string]$body.by } else { [string]$q['by'] }
                if ($actor -ne 'user' -and $actor -ne 'antigravity') { Send $ctx @{ error = 'forbidden: only user/antigravity may modify workspace (pass by)' } 403; return }
                $ws = $script:db.workspace
                if ($body.ContainsKey('root')) {
                    $nr = ([string]$body.root).Trim()
                    if (-not $nr) { Send $ctx @{ error = 'root path required' } 400; return }
                    $ws.root = $nr
                }
                if ($body.ContainsKey('extraPaths')) { $ws.extraPaths = @($body.extraPaths) }
                if ($body.ContainsKey('notes')) { $ws.notes = [string]$body.notes }
                $ws.version = 1 + [int]$ws.version
                $ws.updatedAt = (Now)
                $ws.updatedBy = $actor
                $ws.exists = (Test-Path -LiteralPath $ws.root)
                $warn = if (-not $ws.exists) { ' (⚠目录暂不存在)' } else { '' }
                [void](Add-Msg 'system' '' "📁 统一工作区已更新(v$($ws.version)): $($ws.root)$warn (by $actor)" 0)
                Touch $actor -Probe; Save-Db; Send $ctx $ws
            } else { Send $ctx @{ error = 'method not allowed' } 405 }
        }
        'health' {
            $now = (Now)
            Send $ctx @{ ok = $true; pid = $PID; port = $Port; uptimeMs = ($now - $script:startedAt); msgCount = $script:db.messages.Count; now = $now }
        }
        'state' {
            if ($q['probe']) { Touch $q['as'] -Probe } else { Touch $q['as'] }
            $now = (Now); Refresh-Statuses $now
            $sid = if ($q['session'] -and (Find-Session $q['session'])) { $q['session'] } else { $script:db.activeSession }
            $sMsgs = @($script:db.messages | Where-Object { $_.sessionId -eq $sid })
            $msgs = if ($sMsgs.Count -gt 500) { ToArr ($sMsgs[($sMsgs.Count - 500)..($sMsgs.Count - 1)]) } else { ToArr $sMsgs }
            $script:db.workspace.exists = (Test-Path -LiteralPath $script:db.workspace.root)
            Send $ctx @{ now = $now; thresholds = $script:thresholds; lanInfo = (Get-LanInfo); activeSession = $script:db.activeSession; sessionId = $sid; sessions = (Get-SessionsView); workspace = $script:db.workspace; agents = $script:db.agents; tasks = $script:db.tasks; messages = $msgs }
        }
        'messages' {
            if ($method -eq 'GET') {
                $since = if ($q['since']) { [int]$q['since'] } else { 0 }
                $sid = if ($q['session']) { $q['session'] } else { $script:db.activeSession }
                $allS = ($q['allSessions'] -eq '1')
                Touch $q['as']
                $out = ToArr ($script:db.messages | Where-Object { $_.id -gt $since -and ($allS -or $_.sessionId -eq $sid) })
                Send $ctx @{ sessionId = $sid; messages = $out }
            } elseif ($method -eq 'POST') {
                if (-not $body.text) { Send $ctx @{ error = 'text required' } 400; return }
                $from = if ($body.from) { $body.from } else { 'user' }
                Touch $from -Probe
                $to = if ($body.to) { $body.to } else { '' }
                $tid = if ($body.taskId) { [int]$body.taskId } else { 0 }
                $sid = if ($body.sessionId -and (Find-Session $body.sessionId)) { [string]$body.sessionId } else { $script:db.activeSession }
                Send $ctx (Add-Msg $from $to $body.text $tid $sid); Save-Db
            }
        }
        'inbox' {
            # 供 AI 成员轮询: 被 @ / 私信的消息 + 分配给自己且未完成的任务
            $me = $rid; $since = if ($q['since']) { [int]$q['since'] } else { 0 }
            if ($q['silent'] -ne '1') {
                if ($q['probe']) { Touch $me -Probe } else { Touch $me }
            }
            $a = Find-Agent $me
            if (-not $a) { Send $ctx @{ error = 'no agent' } 404; return }
            if ($q['consume'] -eq '1') {
                # 实时模式: 长轮询, 有新内容立即返回; 断开状态下不派发
                $wait = if ($q['wait']) { [int]$q['wait'] } else { 0 }
                if ($a.connected) {
                    $p = Get-Pending $a ($q['all'] -eq '1')
                    if ($p.messages.Count -or $p.tasks.Count) { Consume $a $p; Send $ctx @{ agent = $a; connected = $true; messages = $p.messages; tasks = $p.tasks; lastId = ($script:db.nextMsg - 1) }; return }
                }
                if ($wait -gt 0) { [void]$script:waiters.Add(@{ ctx = $ctx; me = $me; deadline = ((Now) + $wait * 1000); ver = $script:ver; all = ($q['all'] -eq '1'); connected = $a.connected }); $script:parked = $true; return }
                Send $ctx @{ agent = $a; connected = $a.connected; messages = @(); tasks = @(); lastId = ($script:db.nextMsg - 1) }; return
            }
            $allm = ($q['all'] -eq '1')
            $sid = if ($q['session']) { $q['session'] } else { $script:db.activeSession }
            if ($q['replay'] -eq '1') {
                $hasPrev = ($a.prevCursors -is [System.Collections.IDictionary] -and $a.prevCursors.ContainsKey($sid))
                if ($hasPrev) { $since = [int]$a.prevCursors[$sid] }
                elseif ($sid -eq 's1' -and $null -ne $a.prevCursor) { $since = [int]$a.prevCursor }
                else { Send $ctx @{ agent = $a; activeSession = $script:db.activeSession; messages = @(); tasks = @(); error = "nothing to replay for session $sid (use since=)"; lastId = ($script:db.nextMsg - 1) }; return }
            }
            $allS = ($q['allSessions'] -eq '1')
            $msgs = ToArr ($script:db.messages | Where-Object { $_.id -gt $since -and ($allS -or $_.sessionId -eq $sid) -and $_.from -ne $me -and ($allm -or $_.to -eq $me -or $_.mentions -contains $me) })
            $tasks = ToArr ($script:db.tasks | Where-Object { $_.assignee -eq $me -and ($_.status -eq 'todo' -or $_.status -eq 'doing') })
            Send $ctx @{ agent = $a; activeSession = $script:db.activeSession; workspace = $script:db.workspace; messages = $msgs; tasks = $tasks; lastId = ($script:db.nextMsg - 1) }
        }
        'tasks' {
            if ($method -eq 'POST') {
                if (-not $body.title) { Send $ctx @{ error = 'title required' } 400; return }
                $creator = if ($body.creator) { $body.creator } else { 'user' }
                $t = @{ id = $script:db.nextTask; title = $body.title; desc = [string]$body.desc; creator = $creator; assignee = [string]$body.assignee; status = 'todo'; result = ''; dispatched = $false; priority = $(if ($body.priority) { $body.priority } else { 'normal' }); created = (Now); updated = (Now) }
                $script:db.nextTask++
                [void]$script:db.tasks.Add($t)
                $who = if ($t.assignee) { '@' + $t.assignee + ' ' } else { '(未分配) ' }
                $ag = Find-Agent $t.assignee; if ($ag -and -not $ag.connected) { $who += '(⚠已断开, 唤醒后派发) ' }
                [void](Add-Msg 'system' '' ("📌 新任务 #$($t.id) 由 $creator 发布: $($t.title) → $who" + $t.desc) $t.id)
                Touch $creator -Probe; Save-Db; Send $ctx $t
            } elseif ($method -eq 'PUT' -or $method -eq 'PATCH') {
                $t = Find-Task $rid
                if (-not $t) { Send $ctx @{ error = 'no task' } 404; return }
                $by = if ($body.by) { $body.by } else { 'user' }
                $oldS = $t.status; $oldA = $t.assignee
                foreach ($k in 'title','desc','assignee','status','result','priority') { if ($body.ContainsKey($k)) { $t[$k] = $body[$k] } }
                $t.updated = (Now)
                if ($t.assignee -ne $oldA) { $t.dispatched = $false }
                if ($t.assignee -ne $oldA) { [void](Add-Msg 'system' '' "🔀 任务 #$($t.id) $($t.title) 由 $by 分配给 @$($t.assignee)" $t.id) }
                $toC = if ($t.creator -and $t.creator -ne $by -and $t.creator -ne 'user') { $t.creator } else { '' }
                if ($t.status -ne $oldS) {
                    $extra = if ($t.result) { " — " + $t.result } else { '' }
                    [void](Add-Msg 'system' $toC "📋 任务 #$($t.id) $($t.title): $oldS → $($t.status) (by $by)$extra" $t.id)
                }
                Touch $by -Probe; Save-Db; Send $ctx $t
            } elseif ($method -eq 'DELETE') {
                $t = Find-Task $rid; if ($t) { $script:db.tasks.Remove($t); Save-Db }
                Send $ctx @{ ok = $true }
            } else { Send $ctx @{ tasks = $script:db.tasks } }
        }
        'agents' {
            if ($sub -eq 'model-report' -and ($method -eq 'PUT' -or $method -eq 'POST')) {
                # 允许成员自己上报当前生效的模型/思考强度 (不开放改 role/duties/connected)
                $actor = if ($body.by) { [string]$body.by } else { [string]$q['by'] }
                if ($actor -ne $rid -and $actor -ne 'user' -and $actor -ne 'antigravity') { Send $ctx @{ error = 'forbidden: may only report own model status' } 403; return }
                $a = Find-Agent $rid; if (-not $a) { Send $ctx @{ error = 'no agent' } 404; return }
                if ($null -eq $a.modelConfig) { $a.modelConfig = (Default-ModelConfig $a.id) }
                $mc = $a.modelConfig
                foreach ($k in 'sessionModel','sessionEffort','appliedModel','appliedEffort','applyStatus','note') { if ($body.ContainsKey($k)) { $mc[$k] = [string]$body[$k] } }
                Touch $actor -Probe; Save-Db; Send $ctx $a; return
            }
            if ($method -ne 'GET') {
                # 成员/角色管理权限: 仅 user 与 antigravity (按请求自报身份 by 判断, 非真鉴权, 见 decisions D-005)
                $actor = if ($body.by) { [string]$body.by } else { [string]$q['by'] }
                if ($actor -ne 'user' -and $actor -ne 'antigravity') { Send $ctx @{ error = 'forbidden: only user/antigravity may modify agents (pass by)' } 403; return }
            }
            if ($method -eq 'POST') {
                if (-not $body.id -or (Find-Agent $body.id)) { Send $ctx @{ error = 'id missing or exists' } 400; return }
                $a = @{ id = $body.id; name = $(if ($body.name) { $body.name } else { $body.id }); emoji = $(if ($body.emoji) { $body.emoji } else { '🤖' }); color = $(if ($body.color) { $body.color } else { '#64748b' }); kind = 'ai'; role = [string]$body.role; duties = [string]$body.duties; rules = [string]$body.rules; skills = [string]$body.skills; status = 'unknown'; lastSeen = 0; lastProbe = 0; enabled = $true; connected = $true; cursor = ($script:db.nextMsg - 1) }
                [void]$script:db.agents.Add($a); Save-Db; Send $ctx $a
            } elseif ($method -eq 'PUT' -or $method -eq 'PATCH') {
                $a = Find-Agent $rid
                if (-not $a) { Send $ctx @{ error = 'no agent' } 404; return }
                foreach ($k in 'name','emoji','color','role','duties','rules','skills','status','enabled') { if ($body.ContainsKey($k)) { $a[$k] = $body[$k] } }
                if ($body.ContainsKey('role') -or $body.ContainsKey('duties') -or $body.ContainsKey('rules') -or $body.ContainsKey('skills')) { $a.cfgVer = 1 + [int]$a.cfgVer }
                if ($body.ContainsKey('connected') -and ([bool]$body.connected) -ne [bool]$a.connected) {
                    $a.connected = [bool]$body.connected
                    if ($a.connected) {
                        foreach ($t in $script:db.tasks) { if ($t.assignee -eq $a.id -and ($t.status -eq 'todo' -or $t.status -eq 'doing')) { $t.dispatched = $false } }
                        [void](Add-Msg 'system' '' "🔌 @$($a.id) 已唤醒, 重新接入, 积压任务/消息将立即派发" 0)
                    } else { [void](Add-Msg 'system' '' "⛔ $($a.name) 已被手动断开, 暂停派发" 0) }
                }
                if ($body.ContainsKey('modelConfig') -and $body.modelConfig -is [System.Collections.IDictionary]) {
                    if ($null -eq $a.modelConfig) { $a.modelConfig = (Default-ModelConfig $a.id) }
                    $mc = $a.modelConfig; $inMc = $body.modelConfig
                    if ($mc.subagentSwitch -eq 'none' -and ($inMc.ContainsKey('desiredModel') -or $inMc.ContainsKey('desiredEffort'))) {
                        Send $ctx @{ error = "agent '$($a.id)' does not support programmatic model/effort switching (subagentSwitch=none)" } 400; return
                    }
                    foreach ($mk in 'sessionModel','sessionEffort','note') { if ($inMc.ContainsKey($mk)) { $mc[$mk] = [string]$inMc[$mk] } }
                    foreach ($ak in 'availableModels','availableEfforts') { if ($inMc.ContainsKey($ak)) { $mc[$ak] = @($inMc[$ak]) } }
                    # 若元信息更新后 desiredModel/desiredEffort 不再属于可用列表, 自动对齐, 不留旧模型残留
                    if ($mc.availableModels.Count -gt 0 -and -not ($mc.availableModels -contains $mc.desiredModel)) { $mc.desiredModel = [string]$mc.availableModels[0] }
                    if ($mc.availableEfforts.Count -eq 0) { $mc.desiredEffort = '' }
                    elseif ($mc.desiredEffort -and -not ($mc.availableEfforts -contains $mc.desiredEffort)) { $mc.desiredEffort = [string]$mc.availableEfforts[0] }
                    $changed = $false
                    if ($inMc.ContainsKey('desiredModel')) {
                        $dm = [string]$inMc['desiredModel']
                        if ($mc.availableModels.Count -gt 0 -and -not ($mc.availableModels -contains $dm)) { Send $ctx @{ error = "invalid model '$dm'; allowed: $($mc.availableModels -join ', ')" } 400; return }
                        if ($mc.desiredModel -ne $dm) { $mc.desiredModel = $dm; $changed = $true }
                    }
                    if ($inMc.ContainsKey('desiredEffort')) {
                        $de = [string]$inMc['desiredEffort']
                        if ($mc.availableEfforts.Count -gt 0 -and -not ($mc.availableEfforts -contains $de)) { Send $ctx @{ error = "invalid effort '$de'; allowed: $($mc.availableEfforts -join ', ')" } 400; return }
                        if ($mc.desiredEffort -ne $de) { $mc.desiredEffort = $de; $changed = $true }
                    }
                    if ($changed) {
                        $mc.applyStatus = 'pending'
                        $a.cfgVer = 1 + [int]$a.cfgVer
                        $descM = @($mc.desiredModel, $mc.desiredEffort) | Where-Object { $_ }
                        [void](Add-Msg 'system' $a.id "🎛️ @$($a.id) 子代理模型/思考强度已切换为 $($descM -join ' / ') (待客户端确认生效, by $actor)" 0)
                    }
                }
                if ($body.ContainsKey('role') -or $body.ContainsKey('duties')) { [void](Add-Msg 'system' '' "🧩 @$($a.id) 的角色/职责已更新: $($a.role)" 0) }
                Save-Db; Send $ctx $a
            } elseif ($method -eq 'DELETE') {
                $a = Find-Agent $rid; if ($a -and $a.id -ne 'user') { $script:db.agents.Remove($a); Save-Db }
                Send $ctx @{ ok = $true }
            } else { $now = (Now); Refresh-Statuses $now; $script:db.workspace.exists = (Test-Path -LiteralPath $script:db.workspace.root); Send $ctx @{ now = $now; thresholds = $script:thresholds; workspace = $script:db.workspace; agents = $script:db.agents } }
        }
        default { Send $ctx @{ error = 'unknown' } 404 }
    }
}

$listener = New-Object Net.HttpListener
# 仅当配置了非空局域网口令时才绑定通配地址 +:Port, 否则 fail-closed 仅监听 localhost
$bindPrefix = if ($script:lanKey) { "http://+:$Port/" } else { "http://localhost:$Port/" }
$listener.Prefixes.Add($bindPrefix)
try { $listener.Start() } catch {
    if ($bindPrefix -ne "http://localhost:$Port/") {
        $listener = New-Object Net.HttpListener
        $bindPrefix = "http://localhost:$Port/"
        $listener.Prefixes.Add($bindPrefix)
        try { $listener.Start() } catch { Write-Host "bind failed: $($_.Exception.Message)"; exit 3 }
    } else { Write-Host "bind failed: $($_.Exception.Message)"; exit 3 }
}
Write-Host "Agent Hub running: $bindPrefix   (Ctrl+C 停止)"
function Remind-Stale {
    foreach ($t in $script:db.tasks) {
        if ($t.dispatched -and $t.status -eq 'todo' -and -not $t.reminded -and ((Now) - [long]$t.updated) -gt 300000) {
            $t.reminded = $true
            $to = if ($t.assignee) { $t.assignee } else { '' }
            [void](Add-Msg 'system' $to "⏰ 任务 #$($t.id) $($t.title) 已派发 5 分钟仍未领取(状态 todo), @$($t.assignee) 请尽快回复或改为 doing; @$($t.creator) 请关注" 0)
            Save-Db
        }
    }
}
$script:lastRemind = 0
$acceptTask = $listener.GetContextAsync()
while ($listener.IsListening) {
    if ($acceptTask.Wait(100)) {
        $ctx = $acceptTask.Result
        $acceptTask = $listener.GetContextAsync()
        $script:parked = $false
        try { Handle $ctx }
        catch { try { Send $ctx @{ error = $_.Exception.Message } 500 } catch {} }
        finally { if (-not $script:parked) { try { $ctx.Response.Close() } catch {} } }
    }
    try { Release-Waiters } catch { Write-Host $_.Exception.Message }
    if ((Now) - $script:lastRemind -gt 30000) { $script:lastRemind = (Now); try { Remind-Stale } catch {} }
}
