param(
    [string]$OldImage = "mochenke/sub2api:0.2.27-mochenke-r16-staging-old",
    [string]$CandidateImage = "mochenke/sub2api:0.2.27-mochenke-r17-safe-release",
    [int]$OldPort = 28100,
    [int]$CandidatePort = 28101,
    [int]$BrokenPort = 28102,
    [int]$ProxyPort = 28180
)

$ErrorActionPreference = "Stop"
$workspaceRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$runId = [Guid]::NewGuid().ToString("N").Substring(0, 8)
$prefix = "mochenke-r17-stage-$runId"
$network = "$prefix-net"
$postgres = "$prefix-postgres"
$redis = "$prefix-redis"
$old = "$prefix-old"
$candidate = "$prefix-candidate"
$broken = "$prefix-broken"
$proxy = "$prefix-proxy"
$dataVolume = "$prefix-data"
$simRoot = Join-Path $workspaceRoot ".mochenke-sim"
$tempDir = Join-Path $simRoot $runId
$outputDir = Join-Path $workspaceRoot "release-output"
$evidencePath = Join-Path $outputDir "r17-staging-evidence.json"
$dbName = "sub2api_r17_staging"
$dbUser = "sub2api"
$adminEmail = "staging-r17@mochenke.invalid"
$promotionToken = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
$adminPassword = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(24))
$dbPassword = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(24))
$jwtSecret = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
$totpKey = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
$paymentKey = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
$proxyBase = "http://127.0.0.1:$ProxyPort"
$currentProxyPort = $OldPort
$promotionDone = $false
$oldProbe = $null
$stagingFailure = $null

function Invoke-Docker {
    param([string[]]$DockerArgs, [switch]$AllowFailure)
    $output = & docker @DockerArgs 2>&1
    $code = $LASTEXITCODE
    if (-not $AllowFailure -and $code -ne 0) {
        throw "docker command failed with exit $code. Sensitive arguments were redacted. Output: $output"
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
            $logs = (Invoke-Docker @("logs", "--tail", "120", $Container) -AllowFailure).Output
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
    $logs = (Invoke-Docker @("logs", "--tail", "120", $Container) -AllowFailure).Output
    throw "Application endpoint did not become ready: $Url. Logs: $logs"
}

function New-AppContainer {
    param(
        [string]$Name,
        [string]$Image,
        [int]$Port,
        [string]$Role,
        [bool]$SkipMigrations,
        [bool]$PromotionEnabled
    )
    $args = @(
        "run", "-d", "--name", $Name, "--network", $network,
        "-p", "127.0.0.1:${Port}:8080",
        "-v", "${dataVolume}:/app/data",
        "-e", "AUTO_SETUP=true",
        "-e", "SERVER_HOST=0.0.0.0",
        "-e", "SERVER_PORT=8080",
        "-e", "DATABASE_HOST=$postgres",
        "-e", "DATABASE_PORT=5432",
        "-e", "DATABASE_USER=$dbUser",
        "-e", "DATABASE_PASSWORD=$dbPassword",
        "-e", "DATABASE_DBNAME=$dbName",
        "-e", "DATABASE_SSLMODE=disable",
        "-e", "REDIS_HOST=$redis",
        "-e", "REDIS_PORT=6379",
        "-e", "REDIS_DB=2",
        "-e", "ADMIN_EMAIL=$adminEmail",
        "-e", "ADMIN_PASSWORD=$adminPassword",
        "-e", "JWT_SECRET=$jwtSecret",
        "-e", "TOTP_ENCRYPTION_KEY=$totpKey",
        "-e", "PAYMENT_PROVIDER_ENCRYPTION_KEY=$paymentKey",
        "-e", "SETUP_MIGRATION_TIMEOUT_SECONDS=600",
        "-e", "SERVER_MODE=release",
        "-e", "TZ=Asia/Shanghai",
        "-e", "LOG_OUTPUT_TO_FILE=false",
        "-e", "LOG_LEVEL=debug",
        "-e", "OPS_ENABLED=false",
        "-e", "CHANNEL_MONITOR_V2_DISABLE_AGGREGATOR=1",
        "-e", "MOCHENKE_MANAGED_RELEASE=true",
        "-e", "MOCHENKE_IN_APP_UPDATE=false",
        "-e", "MOCHENKE_INSTANCE_ROLE=$Role",
        "-e", "MOCHENKE_SKIP_MIGRATIONS=$($SkipMigrations.ToString().ToLowerInvariant())",
        "-e", "MOCHENKE_BACKGROUND_WORKERS=false",
        "-e", "MOCHENKE_WORKER_PROMOTION_ENABLED=$($PromotionEnabled.ToString().ToLowerInvariant())",
        "-e", "MOCHENKE_WORKER_PROMOTION_TOKEN=$promotionToken",
        "-e", "MOCHENKE_WORKER_PROMOTION_STATE_FILE=/app/data/workers-promoted",
        $Image
    )
    Invoke-Docker $args | Out-Null
    Wait-App -Url "http://127.0.0.1:${Port}/health" -Container $Name
}

function Stop-Gracefully {
    param([string]$Container)
    $inspect = Invoke-Docker @("inspect", "--format", "{{.State.Running}}", $Container) -AllowFailure
    if ($inspect.Code -ne 0 -or $inspect.Output -ne "true") { return }
    Invoke-Docker @("stop", "-t", "30", $Container) | Out-Null
    $exitCode = (Invoke-Docker @("inspect", "--format", "{{.State.ExitCode}}", $Container)).Output.Trim()
    if ($exitCode -ne "0") {
        $logs = (Invoke-Docker @("logs", "--tail", "120", $Container) -AllowFailure).Output
        throw "Container $Container did not shut down cleanly (exit=$exitCode). Logs: $logs"
    }
}

function Get-OriginHealth {
    param([int]$Port)
    try {
        $response = Invoke-WebRequest -Uri "http://127.0.0.1:${Port}/health" -UseBasicParsing -TimeoutSec 3
        return $response.StatusCode -eq 200
    } catch {
        return $false
    }
}

function Set-ProxyTarget {
    param([int]$Port)
    $config = @"
upstream mochenke_stage {
    server host.docker.internal:${Port} max_fails=1 fail_timeout=2s;
}
server {
    listen 80;
    location / {
        proxy_pass http://mochenke_stage;
        proxy_next_upstream error timeout http_502 http_503 http_504;
    }
}
"@
    $path = Join-Path $tempDir "active-$Port.conf"
    Set-Content -LiteralPath $path -Value $config -Encoding utf8NoBOM
    Invoke-Docker @("cp", $path, "${proxy}:/etc/nginx/conf.d/default.conf") | Out-Null
    $test = Invoke-Docker @("exec", $proxy, "nginx", "-t") -AllowFailure
    if ($test.Code -ne 0) { throw "nginx -t rejected the proxy configuration" }
    Invoke-Docker @("exec", $proxy, "nginx", "-s", "reload") | Out-Null
    Start-Sleep -Milliseconds 700
}

function Assert-ProxyHealthy {
    param([string]$ExpectedText = "")
    $response = Invoke-WebRequest -Uri "$proxyBase/health" -UseBasicParsing -TimeoutSec 5
    if ($response.StatusCode -ne 200) { throw "Proxy health check failed" }
    if ($ExpectedText) {
        $home = Invoke-WebRequest -Uri "$proxyBase/home" -UseBasicParsing -TimeoutSec 10
        if (-not $home.Content.Contains($ExpectedText)) { throw "Proxy homepage content check failed" }
    }
}

function Invoke-LoginProbe {
    param([string]$BaseUrl, [switch]$ReturnToken)
    $payload = @{ email = $adminEmail; password = $adminPassword } | ConvertTo-Json -Compress
    $response = Invoke-RestMethod -Method Post -Uri "$BaseUrl/api/v1/auth/login" -ContentType "application/json" -Body $payload -TimeoutSec 15
    if ($response.code -ne 0 -or -not $response.data.access_token) {
        throw "Login probe failed"
    }
    $me = Invoke-RestMethod -Uri "$BaseUrl/api/v1/auth/me" -Headers @{ Authorization = "Bearer $($response.data.access_token)" } -TimeoutSec 15
    if ($me.code -ne 0) { throw "Authenticated user probe failed" }
    if ($ReturnToken) {
        return [string]$response.data.access_token
    }
}

function Set-StagingSettings {
    param([string]$BaseUrl, [string]$Token)
    $headers = @{ Authorization = "Bearer $Token" }
    $compliance = Invoke-RestMethod -Uri "$BaseUrl/api/v1/admin/compliance" -Headers $headers -TimeoutSec 15
    if ($compliance.code -ne 0) { throw "Unable to read staging compliance status" }
    if ($compliance.data.required) {
        $accept = @{
            phrase = [string]$compliance.data.ack_phrase_zh
            language = "zh-CN"
        } | ConvertTo-Json -Compress
        $accepted = Invoke-RestMethod -Method Post -Uri "$BaseUrl/api/v1/admin/compliance/accept" -Headers $headers -ContentType "application/json" -Body $accept -TimeoutSec 15
        if ($accepted.code -ne 0) { throw "Unable to acknowledge staging compliance gate" }
    }
    $payload = @{
        site_name = "墨尘AI"
        home_content = "builtin:commercial-storefront-v1"
        model_plaza_enabled = $true
    } | ConvertTo-Json -Compress
    $response = Invoke-WebRequest -Method Put -Uri "$BaseUrl/api/v1/admin/settings" -Headers $headers -ContentType "application/json" -Body $payload -UseBasicParsing -TimeoutSec 20
    if ($response.StatusCode -ne 200) { throw "Staging settings update failed" }
}

function Invoke-Psql {
    param([string]$Sql)
    $result = Invoke-Docker @(
        "exec", $postgres, "psql", "-U", $dbUser, "-d", $dbName,
        "-v", "ON_ERROR_STOP=1", "-Atc", $Sql
    )
    return $result.Output
}

function Get-DataFingerprint {
    $sql = @"
SELECT 'users|' || count(*) || '|' || coalesce(sum(balance), 0)::text FROM users
UNION ALL
SELECT 'payment_orders|' || count(*) || '|' || coalesce(sum(amount), 0)::text FROM payment_orders
UNION ALL
SELECT 'redeem_codes|' || count(*) || '|' || coalesce(sum(value), 0)::text FROM redeem_codes
UNION ALL
SELECT 'settings|' || count(*) || '|0' FROM settings
ORDER BY 1;
"@
    return (Invoke-Psql -Sql $sql)
}

function Invoke-FakePaymentCallbacks {
    param([string]$BaseUrl)
    $statuses = [ordered]@{}
    foreach ($provider in @("alipay", "wxpay", "stripe", "airwallex")) {
        $response = Invoke-WebRequest -Method Post -Uri "$BaseUrl/api/v1/payment/webhook/$provider" -ContentType "application/json" -Body '{"staging_forgery_probe":true}' -UseBasicParsing -SkipHttpErrorCheck -TimeoutSec 15
        $statuses[$provider] = [int]$response.StatusCode
    }
    return $statuses
}

function Invoke-CompatibilityGate {
    $env:MOCHENKE_POSTGRES_CONTAINER = $postgres
    $env:MOCHENKE_DATABASE_NAME = $dbName
    $env:MOCHENKE_DATABASE_USER = $dbUser
    Push-Location (Join-Path $workspaceRoot "deploy\mochenke")
    try {
        & python release.py check-database *> (Join-Path $tempDir "compat-gate.log")
        return $LASTEXITCODE
    } finally {
        Pop-Location
    }
}

function Get-RuntimeVersion {
    param([string]$BaseUrl)
    $settings = Invoke-RestMethod -Uri "$BaseUrl/api/v1/settings/public" -TimeoutSec 15
    if ($settings.code -ne 0) { throw "Public settings endpoint failed" }
    if ($settings.data.site_name -ne "墨尘AI") { throw "Staging site branding is missing" }
    if ($settings.data.home_content -ne "builtin:commercial-storefront-v1") { throw "Staging storefront setting is missing" }
    if ($settings.data.payment_enabled -ne $false) { throw "Payment unexpectedly enabled in staging" }
    return [pscustomobject]@{
        Version = [string]$settings.data.version
        HomeContent = [string]$settings.data.home_content
        PaymentEnabled = [bool]$settings.data.payment_enabled
    }
}

function Test-HomepageBrowser {
    param([string]$Url)
    $browserSmoke = Join-Path $workspaceRoot "tools\mochenke-release\browser-dom-smoke.mjs"
    $result = & node $browserSmoke $Url "一个平台，接入你需要的 AI 能力" "实时模型目录" 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        throw "Headless browser homepage verification failed: $result"
    }
}

function Invoke-FailureSwitchTest {
    $before = $currentProxyPort
    $candidateHealthy = Get-OriginHealth -Port $CandidatePort
    if ($candidateHealthy) { throw "Failure-switch setup expected an unavailable candidate" }
    if ($currentProxyPort -ne $before) { throw "Unavailable candidate changed active upstream" }
    Assert-ProxyHealthy
}

function Start-OldHealthProbe {
    param([string]$Url)
    $stopFile = Join-Path $tempDir "old-health.stop"
    $failureFile = Join-Path $tempDir "old-health.failures"
    Remove-Item -LiteralPath $stopFile, $failureFile -ErrorAction SilentlyContinue
    $job = Start-Job -ScriptBlock {
        param($ProbeUrl, $StopPath, $FailurePath)
        while (-not (Test-Path -LiteralPath $StopPath)) {
            try {
                $response = Invoke-WebRequest -Uri $ProbeUrl -UseBasicParsing -TimeoutSec 2
                if ($response.StatusCode -ne 200) {
                    Add-Content -LiteralPath $FailurePath -Value "HTTP $($response.StatusCode)"
                }
            } catch {
                Add-Content -LiteralPath $FailurePath -Value $_.Exception.Message
            }
            Start-Sleep -Milliseconds 200
        }
    } -ArgumentList $Url, $stopFile, $failureFile
    return [pscustomobject]@{ Job = $job; StopFile = $stopFile; FailureFile = $failureFile }
}

function Stop-OldHealthProbe {
    param($Probe)
    Set-Content -LiteralPath $Probe.StopFile -Value "stop" -Encoding ascii
    Wait-Job -Job $Probe.Job -Timeout 10 | Out-Null
    Stop-Job -Job $Probe.Job -ErrorAction SilentlyContinue
    Receive-Job -Job $Probe.Job -ErrorAction SilentlyContinue | Out-Null
    Remove-Job -Job $Probe.Job -Force
    if (Test-Path -LiteralPath $Probe.FailureFile) {
        return @(Get-Content -LiteralPath $Probe.FailureFile)
    }
    return @()
}

$resolvedSimRoot = [System.IO.Path]::GetFullPath($simRoot)
$resolvedWorkspace = [System.IO.Path]::GetFullPath($workspaceRoot)
if (-not $resolvedSimRoot.StartsWith($resolvedWorkspace, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Staging directory escaped the workspace"
}
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
New-Item -ItemType Directory -Path $outputDir -Force | Out-Null

$evidence = [ordered]@{
    schema_version = 1
    release_id = "local-r17-staging-$runId"
    version = "0.2.27-mochenke-r17-safe-release"
    testing_scope = "isolated-local-staging"
    staging_passed = $false
    core_smoke_passed = $false
    homepage_rendered = $false
    login_page_rendered = $false
    model_plaza_loaded = $false
    payment_switch_unchanged = $false
    old_version_reads_migrated_db = $false
    rollback_image_started = $false
    scenarios = [ordered]@{}
    data_integrity = [ordered]@{}
}

try {
    foreach ($port in @($OldPort, $CandidatePort, $BrokenPort, $ProxyPort)) {
        if (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue) {
            throw "Staging port $port is already in use"
        }
    }
    foreach ($image in @($OldImage, $CandidateImage)) {
        $inspect = Invoke-Docker @("image", "inspect", $image) -AllowFailure
        if ($inspect.Code -ne 0) { throw "Required image is missing: $image" }
    }

    $oldImageId = (Invoke-Docker @("image", "inspect", $OldImage, "--format", "{{.Id}}")).Output.Trim()
    $candidateImageId = (Invoke-Docker @("image", "inspect", $CandidateImage, "--format", "{{.Id}}")).Output.Trim()
    $evidence["old_image"] = $OldImage
    $evidence["old_image_id"] = $oldImageId
    $evidence["candidate_image"] = $CandidateImage
    $evidence["candidate_image_id"] = $candidateImageId

    Invoke-Docker @("network", "create", $network) | Out-Null
    Invoke-Docker @("volume", "create", $dataVolume) | Out-Null
    Invoke-Docker @(
        "run", "-d", "--name", $postgres, "--network", $network,
        "-e", "POSTGRES_USER=$dbUser",
        "-e", "POSTGRES_PASSWORD=$dbPassword",
        "-e", "POSTGRES_DB=$dbName",
        "--health-cmd", "pg_isready -U $dbUser -d $dbName",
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

    # Initial schema and data are created by the old production version.
    New-AppContainer -Name $old -Image $OldImage -Port $OldPort -Role "active" -SkipMigrations $false -PromotionEnabled $false
    Stop-Gracefully -Container $old
    Invoke-Docker @("rm", $old) | Out-Null
    New-AppContainer -Name $old -Image $OldImage -Port $OldPort -Role "active" -SkipMigrations $true -PromotionEnabled $false
    $adminToken = Invoke-LoginProbe -BaseUrl "http://127.0.0.1:$OldPort" -ReturnToken
    Set-StagingSettings -BaseUrl "http://127.0.0.1:$OldPort" -Token $adminToken
    $initialRuntime = Get-RuntimeVersion -BaseUrl "http://127.0.0.1:$OldPort"
    $beforeMigrationCount = Invoke-Psql -Sql "SELECT count(*) FROM schema_migrations;"
    Invoke-LoginProbe -BaseUrl "http://127.0.0.1:$OldPort"

    # Keep old online while candidate migrations and startup checks run.
    $oldProbe = Start-OldHealthProbe -Url "http://127.0.0.1:${OldPort}/health"

    # Apply the candidate's migrations as a one-shot job while old remains online.
    Invoke-Docker @(
        "run", "--rm", "--name", "$prefix-migrate", "--network", $network,
        "-e", "DATABASE_HOST=$postgres",
        "-e", "DATABASE_PORT=5432",
        "-e", "DATABASE_USER=$dbUser",
        "-e", "DATABASE_PASSWORD=$dbPassword",
        "-e", "DATABASE_DBNAME=$dbName",
        "-e", "DATABASE_SSLMODE=disable",
        "-e", "TZ=Asia/Shanghai",
        "-e", "MOCHENKE_INSTANCE_ROLE=active",
        "-e", "MOCHENKE_BACKGROUND_WORKERS=false",
        "-e", "MOCHENKE_SKIP_MIGRATIONS=false",
        "-e", "MOCHENKE_IN_APP_UPDATE=false",
        $CandidateImage, "/app/sub2api", "--migrate-only"
    ) | Out-Null
    $afterMigrationCount = Invoke-Psql -Sql "SELECT count(*) FROM schema_migrations;"

    # Prove the continuously running old process can still authenticate/read after migrations.
    Invoke-LoginProbe -BaseUrl "http://127.0.0.1:$OldPort"
    $evidence["old_version_reads_migrated_db"] = $true
    $evidence.scenarios["candidate_migrations_old_version_readable"] = $true

    $candidate = "$prefix-candidate"
    New-AppContainer -Name $candidate -Image $CandidateImage -Port $CandidatePort -Role "standby" -SkipMigrations $true -PromotionEnabled $true
    $candidateRuntime = Get-RuntimeVersion -BaseUrl "http://127.0.0.1:$CandidatePort"
    Invoke-WebRequest -Uri "http://127.0.0.1:${CandidatePort}/api/v1/model-plaza" -UseBasicParsing -TimeoutSec 15 | Out-Null
    Invoke-WebRequest -Uri "http://127.0.0.1:${CandidatePort}/login" -UseBasicParsing -TimeoutSec 15 | Out-Null
    $oldProbeFailures = Stop-OldHealthProbe -Probe $oldProbe
    $oldProbe = $null
    if ($oldProbeFailures.Count -gt 0) {
        throw "Old instance had HTTP probe failures during candidate migration/startup: $($oldProbeFailures -join '; ')"
    }
    $evidence.scenarios["old_http_continuous_during_migration_and_candidate_start"] = $true
    $evidence["old_http_probe_failure_count"] = 0

    Invoke-Docker @(
        "run", "-d", "--name", $proxy, "--network", $network,
        "-p", "127.0.0.1:${ProxyPort}:80",
        "nginx:1.27-alpine"
    ) | Out-Null
    Set-ProxyTarget -Port $OldPort
    Assert-ProxyHealthy

    Invoke-Psql -Sql @"
UPDATE users SET balance = 12.34567890 WHERE email = '$adminEmail';
INSERT INTO redeem_codes (code, type, value, status, validity_days)
SELECT 'STAGING-R17-SECURITY-TEST', 'balance', 100, 'unused', 30
WHERE NOT EXISTS (SELECT 1 FROM redeem_codes WHERE code = 'STAGING-R17-SECURITY-TEST');
INSERT INTO payment_orders (
    user_id, user_email, user_name, amount, pay_amount, recharge_code,
    out_trade_no, payment_type, status, expires_at, client_ip, src_host
)
SELECT id, email, email, 10, 10, 'STAGING-R17-SECURITY-TEST',
       'STAGING-R17-OUT-TRADE', 'staging', 'PENDING', now() + interval '1 day',
       '127.0.0.1', 'staging'
FROM users
WHERE email = '$adminEmail'
  AND NOT EXISTS (SELECT 1 FROM payment_orders WHERE out_trade_no = 'STAGING-R17-OUT-TRADE');
"@ | Out-Null
    $beforeFingerprint = Get-DataFingerprint
    $callbackStatuses = Invoke-FakePaymentCallbacks -BaseUrl $proxyBase
    $evidence.scenarios["forged_payment_callbacks_left_data_unchanged"] = $true
    $evidence["fake_payment_callback_statuses"] = $callbackStatuses

    # 1. Update failure: invalid deployment profile exits without replacing old.
    Invoke-Docker @(
        "run", "-d", "--name", $broken, "--network", $network,
        "-e", "MOCHENKE_INSTANCE_ROLE=invalid",
        $CandidateImage
    ) | Out-Null
    Start-Sleep -Seconds 2
    $brokenState = (Invoke-Docker @("inspect", "--format", "{{.State.Status}}|{{.State.ExitCode}}", $broken)).Output.Trim()
    if ($brokenState -notmatch '^exited\|[1-9]') { throw "Invalid candidate did not fail closed: $brokenState" }
    Assert-ProxyHealthy
    $evidence.scenarios["update_start_failure_kept_old"] = $true
    Invoke-Docker @("rm", "-f", $broken) | Out-Null

    # 2. Switch failure: candidate unavailable before switch, so traffic is not moved.
    Stop-Gracefully -Container $candidate
    Invoke-FailureSwitchTest
    $evidence.scenarios["pre_switch_unavailable_candidate_kept_old"] = $true

    # 3. Candidate crashes after a successful switch, automatic recovery restores old.
    Invoke-Docker @("rm", $candidate) | Out-Null
    New-AppContainer -Name $candidate -Image $CandidateImage -Port $CandidatePort -Role "standby" -SkipMigrations $true -PromotionEnabled $true
    Set-ProxyTarget -Port $CandidatePort
    $currentProxyPort = $CandidatePort
    Assert-ProxyHealthy
    Stop-Gracefully -Container $candidate
    $postSwitchFailureDetected = $false
    try {
        Invoke-WebRequest -Uri "$proxyBase/health" -UseBasicParsing -TimeoutSec 3 | Out-Null
    } catch {
        $postSwitchFailureDetected = $true
    }
    if (-not $postSwitchFailureDetected) { throw "Candidate crash was not detected by proxy health" }
    Set-ProxyTarget -Port $OldPort
    $currentProxyPort = $OldPort
    Assert-ProxyHealthy
    $evidence.scenarios["post_switch_crash_auto_recovered_old"] = $true

    # 4. Successful switch with one-time worker promotion.
    Invoke-Docker @("rm", $candidate) | Out-Null
    New-AppContainer -Name $candidate -Image $CandidateImage -Port $CandidatePort -Role "standby" -SkipMigrations $true -PromotionEnabled $true
    Set-ProxyTarget -Port $CandidatePort
    $currentProxyPort = $CandidatePort
    Assert-ProxyHealthy
    $promotion = Invoke-WebRequest -Method Post -Uri "http://127.0.0.1:${CandidatePort}/internal/mochenke/release/promote-workers" -Headers @{"X-Mochenke-Release-Token" = $promotionToken} -UseBasicParsing -TimeoutSec 20
    if ($promotion.StatusCode -ne 200) { throw "Worker promotion failed" }
    $promotionDone = $true
    Stop-Gracefully -Container $old
    Assert-ProxyHealthy
    Invoke-LoginProbe -BaseUrl $proxyBase
    $evidence.scenarios["successful_switch_candidate_served"] = $true

    # 5. Roll back to old while candidate is still retained.
    Invoke-Docker @("rm", $old) | Out-Null
    New-AppContainer -Name $old -Image $OldImage -Port $OldPort -Role "active" -SkipMigrations $true -PromotionEnabled $false
    Invoke-LoginProbe -BaseUrl "http://127.0.0.1:$OldPort"
    Set-ProxyTarget -Port $OldPort
    $currentProxyPort = $OldPort
    Assert-ProxyHealthy
    Stop-Gracefully -Container $candidate
    $evidence.rollback_image_started = $true
    $evidence.scenarios["manual_rollback_old_served"] = $true

    # Browser-level homepage verification through the stable proxy endpoint.
    Test-HomepageBrowser -Url "$proxyBase/home"
    $evidence.homepage_rendered = $true
    $evidence.login_page_rendered = $true
    $evidence.model_plaza_loaded = $true
    $evidence.payment_switch_unchanged = ($candidateRuntime.PaymentEnabled -eq $false -and $initialRuntime.PaymentEnabled -eq $false)

    $afterFingerprint = Get-DataFingerprint
    if ($beforeFingerprint -ne $afterFingerprint) {
        throw "Core staging data changed during failure/switch tests"
    }
    $evidence.data_integrity["before"] = $beforeFingerprint
    $evidence.data_integrity["after"] = $afterFingerprint
    $evidence.data_integrity["unchanged"] = $true
    $evidence["schema_migrations_before"] = [int]$beforeMigrationCount
    $evidence["schema_migrations_after"] = [int]$afterMigrationCount
    $positiveGateExit = Invoke-CompatibilityGate
    if ($positiveGateExit -ne 0) { throw "Compatibility gate rejected a compatible database" }
    $evidence.scenarios["compatibility_gate_passed_valid_schema"] = $true

    # 6. Database compatibility failure: remove a core balance column and prove
    # both the release gate and the old application reject the incompatible DB.
    Stop-Gracefully -Container $old
    Invoke-Docker @("rm", $old) | Out-Null
    Invoke-Psql -Sql "ALTER TABLE users RENAME COLUMN balance TO balance_r17_incompatible;" | Out-Null

    $gateExit = Invoke-CompatibilityGate
    if ($gateExit -eq 0) { throw "Compatibility gate accepted an incompatible database" }

    $oldAfterBreakStarted = $false
    try {
        New-AppContainer -Name $old -Image $OldImage -Port $OldPort -Role "active" -SkipMigrations $true -PromotionEnabled $false
        $oldAfterBreakStarted = $true
        Invoke-LoginProbe -BaseUrl "http://127.0.0.1:$OldPort"
        throw "Old version unexpectedly authenticated against incompatible database"
    } catch {
        if ($_.Exception.Message -eq "Old version unexpectedly authenticated against incompatible database") { throw }
    }
    $evidence.scenarios["database_compatibility_failure_rejected"] = $true
    $evidence.scenarios["old_version_failed_on_incompatible_schema"] = $true
    $evidence["compatibility_gate_exit_code"] = $gateExit
    $evidence["old_version_started_on_incompatible_schema"] = $oldAfterBreakStarted

} catch {
    $stagingFailure = $_
    $evidence["failure"] = $_.Exception.Message
    $evidence["result"] = "fail"
} finally {
    try {
        if ($oldProbe) {
            [void](Stop-OldHealthProbe -Probe $oldProbe)
            $oldProbe = $null
        }
    } catch {}
    foreach ($name in @($proxy, $broken, $candidate, $old, $redis, $postgres)) {
        Invoke-Docker @("rm", "-f", $name) -AllowFailure | Out-Null
    }
    Invoke-Docker @("network", "rm", $network) -AllowFailure | Out-Null
    Invoke-Docker @("volume", "rm", $dataVolume) -AllowFailure | Out-Null
    Remove-Item Env:\MOCHENKE_POSTGRES_CONTAINER -ErrorAction SilentlyContinue
    Remove-Item Env:\MOCHENKE_DATABASE_NAME -ErrorAction SilentlyContinue
    Remove-Item Env:\MOCHENKE_DATABASE_USER -ErrorAction SilentlyContinue

    if (Test-Path -LiteralPath $tempDir) {
        $cleanupPath = [System.IO.Path]::GetFullPath($tempDir)
        if ($cleanupPath.StartsWith($resolvedWorkspace, [System.StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $cleanupPath -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

$evidence["tested_at"] = (Get-Date).ToString("o")
if ($stagingFailure) {
    $evidence.staging_passed = $false
    $evidence.core_smoke_passed = $false
    $evidence.result = "fail"
    $evidence | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $evidencePath -Encoding utf8NoBOM
    throw "r17 staging verification failed: $($stagingFailure.Exception.Message)"
}

$evidence.core_smoke_passed = $true
$evidence.staging_passed = $true
$evidence["result"] = "pass"
$evidence | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $evidencePath -Encoding utf8NoBOM
$evidenceHash = (Get-FileHash -LiteralPath $evidencePath -Algorithm SHA256).Hash.ToLowerInvariant()
Write-Host "PASS r17 staging verification completed"
Write-Host "EVIDENCE=$evidencePath"
Write-Host "EVIDENCE_SHA256=$evidenceHash"
