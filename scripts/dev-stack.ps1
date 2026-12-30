param(
  [Parameter(Mandatory = $true, Position = 0)]
  [ValidateSet('start', 'stop', 'status', 'selftest')]
  [string]$Action,

  [string]$ServerUrl = 'http://127.0.0.1:8780',
  [string]$LiveKitUrl = 'http://127.0.0.1:7880'
)

$ErrorActionPreference = 'Stop'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoRoot = (Resolve-Path (Join-Path $ScriptDir '..')).Path
$ComposeFile = Join-Path $RepoRoot 'deploy\docker\docker-compose.dev.yml'
$ProjectName = 'tuomeng-dev'
$UpdatesDataDir = Join-Path $RepoRoot 'updates-data'
$ServerDir = Join-Path $RepoRoot 'apps\server'

function Assert-DockerRunning {
  $null = & docker info 2>&1
  if ($LASTEXITCODE -ne 0) {
    throw 'Docker 守护进程未运行，请先启动 Docker Desktop 后再重试。'
  }
}

function Invoke-Compose {
  param([string[]]$ComposeArgs)
  & docker compose -p $ProjectName -f $ComposeFile @ComposeArgs
  if ($LASTEXITCODE -ne 0) {
    throw "docker compose 命令失败（退出码 $LASTEXITCODE）"
  }
}

function Get-HealthPayload {
  param([string]$Url)
  try {
    return Invoke-RestMethod -Method Get -Uri "$Url/healthz" -TimeoutSec 3
  } catch {
    return $null
  }
}

switch ($Action) {
  'start' {
    Assert-DockerRunning

    if (-not (Test-Path $UpdatesDataDir)) {
      New-Item -ItemType Directory -Path $UpdatesDataDir -Force | Out-Null
    }

    Write-Host '[dev-stack] 正在启动本地单节点 LiveKit + 托梦服务端（开发模式，仅限本机/局域网）...' -ForegroundColor Cyan
    Invoke-Compose @('up', '-d', '--build')

    Write-Host "[dev-stack] 等待 $ServerUrl/healthz 就绪并连通 LiveKit ..." -ForegroundColor Cyan
    $deadline = (Get-Date).AddSeconds(60)
    $readyPayload = $null
    while ((Get-Date) -lt $deadline) {
      $payload = Get-HealthPayload -Url $ServerUrl
      if ($null -ne $payload -and $payload.ok -eq $true -and $payload.livekitReady -eq $true) {
        $readyPayload = $payload
        break
      }
      Start-Sleep -Seconds 1
    }

    if ($null -eq $readyPayload) {
      Write-Host '[dev-stack] 服务未能在 60 秒内全部就绪，输出最近容器日志：' -ForegroundColor Red
      & docker compose -p $ProjectName -f $ComposeFile logs --tail 40
      exit 1
    }

    Write-Host '[dev-stack] 本地联调栈已就绪！' -ForegroundColor Green
    Write-Host "  - 托梦服务端 HTTP : $ServerUrl"
    Write-Host "  - LiveKit 信令 WS : ws://127.0.0.1:7880 (TCP 7881 / UDP 7882)"
    Write-Host "  - livekitReady    : $($readyPayload.livekitReady)"
    Write-Host "  - devMode         : $($readyPayload.devMode)"
    Write-Host '  - 局域网手机联调提示：启动前可设置 $env:LIVEKIT_DEV_NODE_IP="<本机局域网IP>"'
  }

  'stop' {
    Assert-DockerRunning
    Write-Host '[dev-stack] 正在停止本地 LiveKit + 托梦服务端容器...' -ForegroundColor Cyan
    Invoke-Compose @('down', '--remove-orphans')
    Write-Host '[dev-stack] 已全部停止并清理容器。' -ForegroundColor Green
  }

  'status' {
    Assert-DockerRunning
    Write-Host '[dev-stack] 容器状态：' -ForegroundColor Cyan
    & docker compose -p $ProjectName -f $ComposeFile ps
    Write-Host ''
    $payload = Get-HealthPayload -Url $ServerUrl
    if ($null -eq $payload) {
      Write-Host "[dev-stack] $ServerUrl/healthz 暂不可达（服务可能未启动）。" -ForegroundColor Yellow
      exit 1
    }
    Write-Host '[dev-stack] /healthz 响应：' -ForegroundColor Green
    $payload | ConvertTo-Json -Depth 5
  }

  'selftest' {
    $payload = Get-HealthPayload -Url $ServerUrl
    if ($null -eq $payload -or $payload.ok -ne $true -or $payload.livekitReady -ne $true) {
      Write-Host "[dev-stack] 未检测到就绪的本地服务（$ServerUrl），请先执行：powershell -ExecutionPolicy Bypass -File scripts/dev-stack.ps1 start" -ForegroundColor Red
      exit 1
    }

    Write-Host '[dev-stack] 开始执行真实 LiveKit + 托梦服务端全链路自测...' -ForegroundColor Cyan
    Push-Location $ServerDir
    try {
      if (-not (Test-Path (Join-Path $ServerDir 'node_modules'))) {
        & npm ci
        if ($LASTEXITCODE -ne 0) {
          throw 'apps/server npm ci 失败'
        }
      }
      $env:SERVER_URL = $ServerUrl
      $env:LIVEKIT_URL = $LiveKitUrl
      $env:LIVEKIT_API_KEY = 'devkey'
      $env:LIVEKIT_API_SECRET = 'secret'
      & npm run selftest
      if ($LASTEXITCODE -ne 0) {
        throw "selftest 失败（退出码 $LASTEXITCODE）"
      }
    } finally {
      Pop-Location
    }
  }
}
