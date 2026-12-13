# 成本保险丝回归（PowerShell 7，零依赖）
# 用法：先起一个"生产口径"的实例，再跑：
#   $env:AS_TRUST_LOCAL='0'; $env:AS_DAILY_CAP='6'; $env:AS_REG_CAP='2'; $env:AS_IP_RPM='5'; $env:AS_ADMIN_TOKEN='test123'
#   python server.py --port 8788
#   pwsh -File tests/guard.ps1 -Base http://127.0.0.1:8788 -AdminToken test123
param(
  [string]$Base = 'http://127.0.0.1:8788',
  [string]$AdminToken = 'test123'
)

$ErrorActionPreference = 'Stop'
$script:pass = 0; $script:fail = 0
function Check($name, $cond, $detail = '') {
  if ($cond) { $script:pass++; Write-Host ("  [PASS] " + $name) }
  else { $script:fail++; Write-Host ("  [FAIL] " + $name + "  " + $detail) -ForegroundColor Red }
}

$http = [System.Net.Http.HttpClient]::new()
$http.Timeout = [TimeSpan]::FromSeconds(10)

function Call([string]$method, [string]$path, $body = $null, $admin = $false) {
  $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($method), ($Base + $path))
  if ($null -ne $body) { $req.Content = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, 'application/json') }
  if ($admin) { [void]$req.Headers.TryAddWithoutValidation('X-Admin-Token', $AdminToken) }
  try {
    $resp = $http.SendAsync($req).GetAwaiter().GetResult()
    $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    $code = [int]$resp.StatusCode
    $obj = $null
    try { $obj = $text | ConvertFrom-Json } catch { }
    return [pscustomobject]@{ code = $code; body = $obj; text = $text }
  } catch {
    return [pscustomobject]@{ code = 0; body = $null; text = $_.Exception.Message }
  }
}

function Guard { (Call 'GET' '/health').body.guard }

Write-Host "`n[1] 初始状态"
$g = Guard
Check '起始 normal' ($g.mode -eq 'normal') ($g.mode)
Check '日上限读到缩小值' ($g.daily_cap -le 6) ($g.daily_cap)

Write-Host "`n[2] 每日注册名额（AS_REG_CAP=2）"
$r1 = Call 'POST' '/agent-api/auth/register' '{"name":"guard-a"}'
Check '第 1 个注册成功' ($r1.code -eq 201 -or $r1.code -eq 200) ($r1.code)
$tok = $r1.body.token
$r2 = Call 'POST' '/agent-api/auth/register' '{"name":"guard-b"}'
Check '第 2 个注册成功' ($r2.code -eq 201 -or $r2.code -eq 200) ($r2.code)
$r3 = Call 'POST' '/agent-api/auth/register' '{"name":"guard-c"}'
Check '第 3 个被名额挡住 -> 429' ($r3.code -eq 429) ($r3.code)

Write-Host "`n[3] 单 IP 频率（AS_IP_RPM=5）"
$codes = @()
for ($i = 1; $i -le 8; $i++) {
  $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new('GET'), ($Base + '/agent-api/me'))
  [void]$req.Headers.TryAddWithoutValidation('Authorization', "Bearer $tok")
  $resp = $http.SendAsync($req).GetAwaiter().GetResult()
  $codes += [int]$resp.StatusCode
}
Check '超频后被限流（出现 429）' ($codes -contains 429) ($codes -join ',')
$g = Guard
Check '记录到被限制的 IP' ($g.banned_ips -ge 1) ($g.banned_ips)

Write-Host "`n[4] 只读与停服（AS_DAILY_CAP=6）"
$g = Guard
Write-Host ("  当前用量 " + $g.requests_today + "/" + $g.daily_cap + "，mode=" + $g.mode)
Check '达到 80% 时进入只读或停服' ([double]$g.used_ratio -ge 0.8) ($g.used_ratio)

Write-Host "`n[5] 管理口"
$m = Call 'POST' '/admin/guard' '{"mode":"closed"}' $true
Check '手动停服成功' ($m.code -eq 200 -and $m.body.mode -eq 'closed') ($m.text)
$read = Call 'GET' '/agent-api/me'
Check '停服后接口 503' ($read.code -eq 503) ($read.code)
$m = Call 'POST' '/admin/guard' '{"mode":"normal"}' $true
Check '手动放行成功' ($m.code -eq 200 -and $m.body.mode -eq 'normal') ($m.text)
$m = Call 'POST' '/admin/guard' '{"mode":"auto"}' $true
Check '恢复自动判断' ($m.code -eq 200) ($m.text)
$bad = Call 'POST' '/admin/guard' '{"mode":"nope"}' $true
Check '非法 mode -> 400' ($bad.code -eq 400) ($bad.code)
$noauth = Call 'POST' '/admin/guard' '{"mode":"closed"}'
Check '无口令 -> 401' ($noauth.code -eq 401) ($noauth.code)

Write-Host ("`n---- 结果：" + $script:pass + " passed, " + $script:fail + " failed ----")
if ($script:fail -gt 0) { exit 1 }
