param(
    [string]$BinaryPath = "backend\sub2api-0.2.27-mochenke-r17-safe-release-linux-amd64",
    [int]$AppPort = 28081,
    [string]$DockerImage = ""
)

$ErrorActionPreference = "Stop"
$workspaceRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$binary = [System.IO.Path]::GetFullPath((Join-Path $workspaceRoot $BinaryPath))
if (-not $binary.StartsWith([System.IO.Path]::GetFullPath($workspaceRoot), [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Binary path escaped the workspace"
}
if (-not (Test-Path -LiteralPath $binary -PathType Leaf)) {
    throw "Binary not found: $binary"
}

$runId = [Guid]::NewGuid().ToString("N").Substring(0, 8)
$prefix = "mochenke-smoke-$runId"
$network = "$prefix-net"
$postgres = "$prefix-postgres"
$redis = "$prefix-redis"
$active = "$prefix-active"
$standby = "$prefix-standby"
$dataVolume = "$prefix-data"
$image = if ($DockerImage) { $DockerImage } else { "mochenke/local-smoke:$runId" }
$simRoot = Join-Path $workspaceRoot ".mochenke-sim"
$tempDir = Join-Path $simRoot $runId
$promotionToken = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
$adminPassword = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(24))
$jwtSecret = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
$totpKey = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
$dbPassword = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(24))
$paymentKey = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()

function Invoke-Docker {
    param([string[]]$DockerArgs, [switch]$AllowFailure)
    $output = & docker @DockerArgs 2>&1
    $code = $LASTEXITCODE
    if (-not $AllowFailure -and $code -ne 0) {
        throw "docker command failed with exit $code; sensitive command arguments were redacted. Output: $output"
    }
    return [pscustomobject]@{ Code = $code; Output = ($output -join "`n").Trim() }
}

function Wait-Healthy {
    param([string]$Container, [int]$Seconds = 180)
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        $state = (Invoke-Docker @("inspect", "--format", "{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}", $Container) -AllowFailure).Output.Trim()
        if ($state -eq "healthy") { return }
        if ($state -in @("unhealthy", "exited", "dead")) {
            $logs = (Invoke-Docker @("logs", "--tail", "80", $Container) -AllowFailure).Output
            throw "Container $Container entered state $state. Logs: $logs"
        }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)
    throw "Container $Container health check timed out"
}

function Wait-App {
    param([string]$Url, [string]$Container, [int]$Seconds = 180)
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        try {
            $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 3
            if ($response.StatusCode -eq 200) { return }
        } catch {
            Start-Sleep -Seconds 1
        }
    } while ((Get-Date) -lt $deadline)
    $logs = (Invoke-Docker @("logs", "--tail", "100", $Container) -AllowFailure).Output
    throw "Application did not become ready. Logs: $logs"
}

function New-AppContainer {
    param([string]$Name, [string]$Role, [bool]$SkipMigrations, [bool]$PromotionEnabled)
    $args = @(
        "run", "-d", "--name", $Name, "--network", $network,
        "-p", "127.0.0.1:${AppPort}:8080",
        "-v", "${dataVolume}:/app/data",
        "-e", "AUTO_SETUP=true",
        "-e", "SERVER_HOST=0.0.0.0",
        "-e", "SERVER_PORT=8080",
        "-e", "DATABASE_HOST=$postgres",
        "-e", "DATABASE_PORT=5432",
        "-e", "DATABASE_USER=sub2api",
        "-e", "DATABASE_PASSWORD=$dbPassword",
        "-e", "DATABASE_DBNAME=sub2api",
        "-e", "DATABASE_SSLMODE=disable",
        "-e", "REDIS_HOST=$redis",
        "-e", "REDIS_PORT=6379",
        "-e", "REDIS_DB=0",
        "-e", "ADMIN_EMAIL=smoke@mochenke.invalid",
        "-e", "ADMIN_PASSWORD=$adminPassword",
        "-e", "JWT_SECRET=$jwtSecret",
        "-e", "TOTP_ENCRYPTION_KEY=$totpKey",
        "-e", "PAYMENT_PROVIDER_ENCRYPTION_KEY=$paymentKey",
        "-e", "SETUP_MIGRATION_TIMEOUT_SECONDS=600",
        "-e", "SERVER_MODE=release",
        "-e", "TZ=Asia/Shanghai",
        "-e", "LOG_OUTPUT_TO_FILE=false",
        "-e", "LOG_LEVEL=debug",
        "-e", "MOCHENKE_MANAGED_RELEASE=true",
        "-e", "MOCHENKE_IN_APP_UPDATE=false",
        "-e", "MOCHENKE_INSTANCE_ROLE=$Role",
        "-e", "MOCHENKE_SKIP_MIGRATIONS=$($SkipMigrations.ToString().ToLowerInvariant())",
        "-e", "MOCHENKE_BACKGROUND_WORKERS=false",
        "-e", "MOCHENKE_WORKER_PROMOTION_ENABLED=$($PromotionEnabled.ToString().ToLowerInvariant())",
        "-e", "MOCHENKE_WORKER_PROMOTION_TOKEN=$promotionToken",
        $image
    )
    Invoke-Docker $args | Out-Null
    Wait-App -Url "http://127.0.0.1:$AppPort/health" -Container $Name
}

function Stop-Gracefully {
    param([string]$Container)
    Invoke-Docker @("stop", "-t", "30", $Container) | Out-Null
    $exitCode = (Invoke-Docker @("inspect", "--format", "{{.State.ExitCode}}", $Container)).Output.Trim()
    if ($exitCode -ne "0") {
        $logs = (Invoke-Docker @("logs", "--tail", "120", $Container) -AllowFailure).Output
        throw "Container $Container did not shut down cleanly (exit=$exitCode). Logs: $logs"
    }
}

$resolvedSimRoot = [System.IO.Path]::GetFullPath($simRoot)
$resolvedWorkspace = [System.IO.Path]::GetFullPath($workspaceRoot)
if (-not $resolvedSimRoot.StartsWith($resolvedWorkspace, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Smoke directory escaped the workspace"
}
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
try {
    if (-not $DockerImage) {
        Copy-Item -LiteralPath $binary -Destination (Join-Path $tempDir "sub2api")
        Copy-Item -LiteralPath (Join-Path $workspaceRoot "backend\resources") -Destination (Join-Path $tempDir "resources") -Recurse
        @"
FROM alpine:3.21
RUN apk add --no-cache ca-certificates tzdata && mkdir -p /app/data
COPY sub2api /app/sub2api
COPY resources /app/resources
RUN chmod 0755 /app/sub2api
WORKDIR /app
CMD ["/app/sub2api"]
"@ | Set-Content -LiteralPath (Join-Path $tempDir "Dockerfile") -Encoding utf8NoBOM
        Invoke-Docker @("build", "-t", $image, $tempDir) | Out-Null
    }

    Invoke-Docker @("network", "create", $network) | Out-Null
    Invoke-Docker @("volume", "create", $dataVolume) | Out-Null
    Invoke-Docker @(
        "run", "-d", "--name", $postgres, "--network", $network,
        "-e", "POSTGRES_USER=sub2api",
        "-e", "POSTGRES_PASSWORD=$dbPassword",
        "-e", "POSTGRES_DB=sub2api",
        "--health-cmd", "pg_isready -U sub2api -d sub2api",
        "--health-interval", "2s",
        "--health-timeout", "2s",
        "--health-retries", "30",
        "postgres:18-alpine"
    ) | Out-Null
    Invoke-Docker @(
        "run", "-d", "--name", $redis, "--network", $network,
        "--health-cmd", "redis-cli ping",
        "--health-interval", "2s",
        "--health-timeout", "2s",
        "--health-retries", "30",
        "redis:8-alpine"
    ) | Out-Null
    Wait-Healthy -Container $postgres
    Wait-Healthy -Container $redis

    New-AppContainer -Name $active -Role "active" -SkipMigrations $false -PromotionEnabled $false
    $settings = Invoke-RestMethod -Uri "http://127.0.0.1:$AppPort/api/v1/settings/public" -TimeoutSec 10
    if ($settings.code -ne 0 -or $settings.data.site_name -eq "") {
        throw "Active instance public settings smoke failed"
    }
    if ($settings.data.payment_enabled -ne $false) {
        throw "Payment switch unexpectedly enabled in isolated smoke"
    }
    Invoke-WebRequest -Uri "http://127.0.0.1:$AppPort/home" -UseBasicParsing -TimeoutSec 10 | Out-Null
    Write-Host "PASS active binary migrated, served the homepage, and kept payment disabled"
    Stop-Gracefully -Container $active
    Invoke-Docker @("rm", $active) | Out-Null

    New-AppContainer -Name $standby -Role "standby" -SkipMigrations $true -PromotionEnabled $true
    Stop-Gracefully -Container $standby
    Write-Host "PASS unpromoted standby shut down cleanly without shared workers"
    Invoke-Docker @("rm", $standby) | Out-Null

    New-AppContainer -Name $standby -Role "standby" -SkipMigrations $true -PromotionEnabled $true
    try {
        $promotion = Invoke-WebRequest -Method Post -Uri "http://127.0.0.1:$AppPort/internal/mochenke/release/promote-workers" -Headers @{"X-Mochenke-Release-Token" = $promotionToken} -UseBasicParsing -TimeoutSec 20
    } catch {
        $body = ""
        if ($_.Exception.Response) {
            $body = $_.Exception.Response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        }
        throw "Standby worker promotion request failed: $($_.Exception.Message) body=$body"
    }
    if ($promotion.StatusCode -ne 200 -or -not $promotion.Content.Contains('"promoted":true')) {
        throw "Standby worker promotion failed: status=$($promotion.StatusCode) body=$($promotion.Content)"
    }
    Invoke-WebRequest -Uri "http://127.0.0.1:$AppPort/health" -UseBasicParsing -TimeoutSec 10 | Out-Null
    Write-Host "PASS standby skipped migrations, passed health checks, and promoted workers on demand"
    Stop-Gracefully -Container $standby
    Write-Host "PASS promoted standby shut down cleanly"
} finally {
    foreach ($name in @($standby, $active, $redis, $postgres)) {
        Invoke-Docker @("rm", "-f", $name) -AllowFailure | Out-Null
    }
    Invoke-Docker @("network", "rm", $network) -AllowFailure | Out-Null
    Invoke-Docker @("volume", "rm", $dataVolume) -AllowFailure | Out-Null
    if (-not $DockerImage) {
        Invoke-Docker @("image", "rm", "-f", $image) -AllowFailure | Out-Null
    }
    if (Test-Path -LiteralPath $tempDir) {
        $cleanupPath = [System.IO.Path]::GetFullPath($tempDir)
        if ($cleanupPath.StartsWith($resolvedWorkspace, [System.StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $cleanupPath -Recurse -Force
        }
    }
}
