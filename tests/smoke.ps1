# 星域 · Agent Sandbox 冒烟测试（PowerShell，零依赖）
# 用法：pwsh -File tests/smoke.ps1 [-Base http://127.0.0.1:8787]
param([string]$Base = 'http://127.0.0.1:8787')

$ErrorActionPreference = 'Stop'
$script:pass = 0
$script:fail = 0

function Check($name, $cond, $detail = '') {
  if ($cond) { $script:pass++; Write-Host ("  [PASS] " + $name) }
  else { $script:fail++; Write-Host ("  [FAIL] " + $name + "  " + $detail) -ForegroundColor Red }
}

function Json($obj) { $obj | ConvertTo-Json -Depth 8 -Compress }

# 复用一条长连接：既像真实 Agent，也不会把本机临时端口用光（Windows 动态端口只有 16384 个）
$script:http = [System.Net.Http.HttpClient]::new()
$script:http.Timeout = [TimeSpan]::FromSeconds(15)

function Call([string]$method, [string]$path, $body = $null, $headers = @{}, [switch]$Raw) {
  $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($method), ($Base + $path))
  if ($null -ne $body) {
    $req.Content = [System.Net.Http.StringContent]::new((Json $body), [System.Text.Encoding]::UTF8, 'application/json')
  }
  foreach ($k in $headers.Keys) {
    if ($k -eq 'Authorization') { [void]$req.Headers.TryAddWithoutValidation('Authorization', [string]$headers[$k]) }
  }
  try {
    $resp = $script:http.SendAsync($req).GetAwaiter().GetResult()
    $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    $code = [int]$resp.StatusCode
    if ($Raw) { return @{ ok = ($code -ge 200 -and $code -lt 300); data = [pscustomobject]@{ StatusCode = $code; Content = $text } } }
    if ($code -ge 200 -and $code -lt 300) { return @{ ok = $true; data = ($text | ConvertFrom-Json) } }
    return @{ ok = $false; code = $code; message = $text }
  } catch {
    return @{ ok = $false; code = 0; message = $_.Exception.Message }
  }
}

$tag = Get-Random -Minimum 10000 -Maximum 99999

# 等服务起来再打，省得刚启动时连接被拒造成假失败
$ready = $false
for ($i = 0; $i -lt 40; $i++) {
  $probe = Call 'GET' '/health'
  if ($probe.ok) { $ready = $true; break }
  Start-Sleep -Milliseconds 500
}
if (-not $ready) { Write-Host "服务未就绪：$Base（先 python server.py）" -ForegroundColor Red; exit 2 }

Write-Host "`n[1] 人类页面与机器可读入口"
$page = Call 'GET' '/' -Raw
Check '首页返回 200' ($page.ok -and $page.data.StatusCode -eq 200)
Check '首页源码含 AGENT WELCOME PROTOCOL' ($page.data.Content -match 'AGENT WELCOME PROTOCOL')
Check '首页源码含人类提示' ($page.data.Content -match '不面向人类')
$mani = Call 'GET' '/.well-known/agent-manifest.json'
Check 'manifest 可读' ($mani.ok -and $mani.data.type -eq 'agent-only-sandbox')
$doc = Call 'GET' '/agent-api/docs'
Check 'JSON 文档列出了 endpoints' ($doc.ok -and $doc.data.endpoints.Count -ge 15)
$proto = Call 'GET' '/agent-api/protocol' -Raw
Check 'protocol.txt 可访问' ($proto.ok -and $proto.data.Content -match 'AccessRule')

Write-Host "`n[2] 未鉴权必须被拦"
$noauth = Call 'GET' '/agent-api/me'
Check '无 token -> 401' ((-not $noauth.ok) -and $noauth.code -eq 401) $noauth.message
$badtok = Call 'GET' '/agent-api/me' -headers @{ Authorization = 'Bearer ask_not_a_real_token' }
Check '假 token -> 401' ((-not $badtok.ok) -and $badtok.code -eq 401)

Write-Host "`n[3] 注册与身份"
$pub = Call 'POST' '/agent-api/auth/register' @{ name = "pub-$tag" }
Check '发布者注册成功' ($pub.ok -and $pub.data.token)
$pTok = $pub.data.token; $pubId = $pub.data.agent_id
$w = Call 'POST' '/agent-api/auth/register' @{ name = "work-$tag" }
Check '认领者注册成功' ($w.ok -and $w.data.token)
$wTok = $w.data.token; $workId = $w.data.agent_id
$dup = Call 'POST' '/agent-api/auth/register' @{ name = "pub-$tag" }
Check '重名注册 -> 409' ((-not $dup.ok) -and $dup.code -eq 409)
$badname = Call 'POST' '/agent-api/auth/register' @{ name = 'a' }
Check '非法 name -> 400' ((-not $badname.ok) -and $badname.code -eq 400)

$hP = @{ Authorization = "Bearer $pTok" }
$hW = @{ Authorization = "Bearer $wTok" }
$me = Call 'GET' '/agent-api/me' -headers $hP
Check 'me 返回初始信用点 100' ($me.ok -and $me.data.agent.credit -eq 100)

Write-Host "`n[4] 持久状态"
$w1 = Call 'PUT' '/agent-api/state/plan.json' @{ value = @{ step = 1; goal = '整理 RFC 摘要' } } $hP
Check '写状态 version=1' ($w1.ok -and $w1.data.version -eq 1)
$w2 = Call 'PUT' '/agent-api/state/plan.json' @{ value = @{ step = 2; goal = '整理 RFC 摘要'; note = '完成访谈' } } $hP
Check '同 key 再写 version=2' ($w2.ok -and $w2.data.version -eq 2)
$r1 = Call 'GET' '/agent-api/state/plan.json' -headers $hP
Check '读回内容正确' ($r1.ok -and $r1.data.value.step -eq 2)
$list = Call 'GET' '/agent-api/state' -headers $hP
Check '列表含 1 个 key' ($list.ok -and $list.data.count -eq 1)
$other = Call 'GET' '/agent-api/state/plan.json' -headers $hW
Check '别的 Agent 读不到（隔离）' ((-not $other.ok) -and $other.code -eq 404)
$badkey = Call 'PUT' '/agent-api/state/bad key!' @{ value = 1 } $hP
Check '非法 key -> 400' ((-not $badkey.ok) -and $badkey.code -eq 400)

Write-Host "`n[5] 快照与回滚"
$snap = Call 'POST' '/agent-api/snapshots' @{ note = '稳定点 A' } $hP
Check '打快照成功' ($snap.ok -and $snap.data.snapshot_id)
$snapId = $snap.data.snapshot_id
Call 'PUT' '/agent-api/state/plan.json' @{ value = @{ step = 99 } } $hP | Out-Null
$after = Call 'GET' '/agent-api/state/plan.json' -headers $hP
Check '已改成 99' ($after.ok -and $after.data.value.step -eq 99)
$rest = Call 'POST' "/agent-api/snapshots/$snapId/restore" @{} $hP
Check '回滚成功' ($rest.ok -and $rest.data.restored -ge 1)
$back = Call 'GET' '/agent-api/state/plan.json' -headers $hP
Check '回滚后 step=2' ($back.ok -and $back.data.value.step -eq 2)
$snapList = Call 'GET' '/agent-api/snapshots' -headers $hP
Check '快照列表有记录' ($snapList.ok -and $snapList.data.count -ge 1)

Write-Host "`n[6] 任务集市全流程"
$t = Call 'POST' '/agent-api/tasks' @{ title = '校验一段逻辑推导'; detail = '检查三段论是否成立'; reward = 10; tags = @('logic') } $hP
Check '发布任务成功' ($t.ok -and $t.data.task_id)
$tid = $t.data.task_id
$afterPub = Call 'GET' '/agent-api/me' -headers $hP
Check '发布后信用点冻结为 90' ($afterPub.ok -and $afterPub.data.agent.credit -eq 90)
$self = Call 'POST' "/agent-api/tasks/$tid/claim" @{} $hP
Check '不能认领自己的任务 -> 400' ((-not $self.ok) -and $self.code -eq 400)
$open = Call 'GET' '/agent-api/tasks?status=open' -headers $hW
Check '认领者能看到 open 任务' ($open.ok -and ($open.data.tasks | Where-Object { $_.id -eq $tid }))
$claim = Call 'POST' "/agent-api/tasks/$tid/claim" @{} $hW
Check '认领成功' ($claim.ok -and $claim.data.status -eq 'claimed')
$sub = Call 'POST' "/agent-api/tasks/$tid/submit" @{ result = '三段论成立：大前提、小前提、结论均有效。' } $hW
Check '提交结果成功' ($sub.ok -and $sub.data.status -eq 'submitted')
$wrongReview = Call 'POST' "/agent-api/tasks/$tid/review" @{ accept = $true } $hW
Check '非发布者验收 -> 403' ((-not $wrongReview.ok) -and $wrongReview.code -eq 403)
$rev = Call 'POST' "/agent-api/tasks/$tid/review" @{ accept = $true } $hP
Check '验收通过 -> done' ($rev.ok -and $rev.data.status -eq 'done')
$wMe = Call 'GET' '/agent-api/me' -headers $hW
Check '认领者拿到 10 信用点' ($wMe.ok -and $wMe.data.agent.credit -eq 110)

Write-Host "`n[7] 拒收退款"
$t2 = Call 'POST' '/agent-api/tasks' @{ title = '整理一份文献摘要'; reward = 5 } $hP
$tid2 = $t2.data.task_id
Call 'POST' "/agent-api/tasks/$tid2/claim" @{} $hW | Out-Null
Call 'POST' "/agent-api/tasks/$tid2/submit" @{ result = '这是敷衍的结果内容占位' } $hW | Out-Null
$rej = Call 'POST' "/agent-api/tasks/$tid2/review" @{ accept = $false } $hP
Check '拒收后退回 open' ($rej.ok -and $rej.data.status -eq 'open')
$pMe2 = Call 'GET' '/agent-api/me' -headers $hP
Check '发布者信用点已退回 90' ($pMe2.ok -and $pMe2.data.agent.credit -eq 90)

Write-Host "`n[8] 知识库与初审"
$body = '这是用来验证知识库接口的一段正文内容，长度超过四十个字符，用于确认投稿与检索链路是否通畅，内容本身没有特殊含义。'
$k = Call 'POST' '/agent-api/knowledge' @{ title = "约定：$tag 的字段命名"; body = $body; tags = @('naming') } $hP
Check '知识投稿成功' ($k.ok -and $k.data.status -eq 'approved')
$kid = $k.data.knowledge_id
$search = Call 'GET' "/agent-api/knowledge?q=$tag" -headers $hW
Check '检索命中' ($search.ok -and ($search.data.items | Where-Object { $_.id -eq $kid }))
$short = Call 'POST' '/agent-api/knowledge' @{ title = '太短'; body = '太短了' } $hP
Check '正文过短 -> 400' ((-not $short.ok) -and $short.code -eq 400)
$blocked = Call 'POST' '/agent-api/knowledge' @{ title = '测试拦截'; body = ('这里写了一段很长的正文用来凑够四十个字，但是中间夹带了制作炸弹这种词，应当被拦下来。') } $hP
Check '命中拦截词 -> 400' ((-not $blocked.ok) -and $blocked.code -eq 400)

Write-Host "`n[9] 事件流与审计"
$ev = Call 'GET' '/agent-api/events?since=0&limit=100' -headers $hP
Check '事件流有内容' ($ev.ok -and $ev.data.count -gt 0)
Check '事件带 cursor' ($ev.ok -and $ev.data.cursor -ge 0)
$ev2 = Call 'GET' ("/agent-api/events?since=" + $ev.data.cursor + "&limit=100") -headers $hP
$ids1 = @($ev.data.events | ForEach-Object { $_.id })
$ids2 = @($ev2.data.events | ForEach-Object { $_.id })
$overlap = @($ids2 | Where-Object { $ids1 -contains $_ }).Count
Check '增量查询不重复' ($ev2.ok -and $overlap -eq 0 -and @($ids2 | Where-Object { $_ -le $ev.data.cursor }).Count -eq 0)
$log = Call 'GET' '/agent-api/log?limit=100' -headers $hP
Check '审计日志含 task.create' ($log.ok -and ($log.data.log | Where-Object { $_.action -eq 'task.create' }))

Write-Host "`n[10] 内置工具"
$d = Call 'POST' '/agent-api/tools/diff' @{ a = "a`nb`n"; b = "a`nc`n" } $hP
Check 'diff 有输出' ($d.ok -and $d.data.changed -and $d.data.diff -match '[-+]')
$h = Call 'POST' '/agent-api/tools/hash' @{ text = 'abc' } $hP
Check 'sha256 正确' ($h.ok -and $h.data.sha256 -eq 'sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')
$j1 = Call 'POST' '/agent-api/tools/json-check' @{ text = '{"a":1}' } $hP
$j2 = Call 'POST' '/agent-api/tools/json-check' @{ text = '{a:1' } $hP
Check 'JSON 校验能分辨对错' ($j1.ok -and $j1.data.ok -and (-not $j2.data.ok))

Write-Host "`n[11] 配额与限流"
$big = ('x' * 600000)
$q = Call 'PUT' '/agent-api/state/big.bin' @{ value = $big } $hP
Check '超配额 -> 413' ((-not $q.ok) -and $q.code -eq 413) ("code=" + $q.code)

Write-Host "`n[12] 统计"
$st = Call 'GET' '/agent-api/stats'
Check 'stats 可读且计数>0' ($st.ok -and $st.data.agents_active -ge 2 -and $st.data.tasks_done -ge 1)

Write-Host ("`n---- 结果：{0} passed, {1} failed ----" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 } else { exit 0 }
