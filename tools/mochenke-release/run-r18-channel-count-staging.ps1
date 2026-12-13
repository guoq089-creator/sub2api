param(
    [string]$OldImage = "mochenke/sub2api:0.2.27-mochenke-r17-safe-release",
    [string]$CandidateImage = "mochenke/sub2api:0.2.27-mochenke-r18-channel-group-count",
    [int]$OldPort = 28200,
    [int]$CandidatePort = 28201
)

$ErrorActionPreference = "Stop"
$workspaceRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$runId = [Guid]::NewGuid().ToString("N").Substring(0, 8)
$prefix = "mochenke-r18-stage-$runId"
$network = "$prefix-net"
$postgres = "$prefix-postgres"
$redis = "$prefix-redis"
$old = "$prefix-old"
$candidate = "$prefix-candidate"
$dataVolume = "$prefix-data"
$outputDir = Join-Path $workspaceRoot "release-output"
$evidencePath = Join-Path $outputDir "r18-channel-count-staging-evidence.json"
$dbName = "sub2api_r18_staging"
$dbUser = "sub2api"
$adminEmail = "staging-r18@mochenke.invalid"
$adminPassword = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(24))
$dbPassword = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(24))
$jwtSecret = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
$totpKey = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
$paymentKey = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
$promotionToken = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
$failure = $null

function Invoke-Docker {
    param([string[]]$DockerArgs, [switch]$AllowFailure)
    $output = & docker @DockerArgs 2>&1
    $code = $LASTEXITCODE
    if (-not $AllowFailure -and $code -ne 0) {
        throw "docker command failed with exit $code. Sensitive arguments were redacted. Output: $output"
    }
    [pscustomobject]@{ Code = $code; Output = ($output -join "`n").Trim() }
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
        [bool]$SkipMigrations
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
        "-e", "REDIS_DB=3",
        "-e", "ADMIN_EMAIL=$adminEmail",
        "-e", "ADMIN_PASSWORD=$adminPassword",
        "-e", "JWT_SECRET=$jwtSecret",
        "-e", "TOTP_ENCRYPTION_KEY=$totpKey",
        "-e", "PAYMENT_PROVIDER_ENCRYPTION_KEY=$paymentKey",
        "-e", "SETUP_MIGRATION_TIMEOUT_SECONDS=600",
        "-e", "SERVER_MODE=release",
        "-e", "TZ=Asia/Shanghai",
        "-e", "LOG_OUTPUT_TO_FILE=false",
        "-e", "LOG_OUTPUT_TO_STDOUT=true",
        "-e", "OPS_ENABLED=false",
        "-e", "CHANNEL_MONITOR_V2_DISABLE_AGGREGATOR=1",
        "-e", "MOCHENKE_MANAGED_RELEASE=true",
        "-e", "MOCHENKE_IN_APP_UPDATE=false",
        "-e", "MOCHENKE_INSTANCE_ROLE=$Role",
        "-e", "MOCHENKE_SKIP_MIGRATIONS=$($SkipMigrations.ToString().ToLowerInvariant())",
        "-e", "MOCHENKE_BACKGROUND_WORKERS=false",
        "-e", "MOCHENKE_WORKER_PROMOTION_ENABLED=true",
        "-e", "MOCHENKE_WORKER_PROMOTION_TOKEN=$promotionToken",
        "-e", "MOCHENKE_WORKER_PROMOTION_STATE_FILE=/app/data/workers-promoted",
        $Image
    )
    Invoke-Docker $args | Out-Null
    Wait-Healthy -Container $Name
    Wait-App -Url "http://127.0.0.1:${Port}/health" -Container $Name
}

function Invoke-Psql {
    param([string]$Sql)
    (Invoke-Docker @(
        "exec", $postgres, "psql", "-U", $dbUser, "-d", $dbName,
        "-v", "ON_ERROR_STOP=1", "-Atc", $Sql
    )).Output
}

function Invoke-Json {
    param(
        [string]$Method,
        [string]$Url,
        [string]$Token = "",
        [object]$Body = $null
    )
    $headers = @{}
    if ($Token) { $headers.Authorization = "Bearer $Token" }
    $args = @{
        Method = $Method
        Uri = $Url
        Headers = $headers
        TimeoutSec = 20
    }
    if ($null -ne $Body) {
        $args.ContentType = "application/json"
        $args.Body = ($Body | ConvertTo-Json -Depth 20 -Compress)
    }
    try {
        Invoke-RestMethod @args
    } catch {
        $detail = $_.ErrorDetails.Message
        if (-not $detail) { $detail = $_.Exception.Message }
        throw "$Method $Url failed: $detail"
    }
}

function Get-AdminToken {
    param([string]$BaseUrl)
    $login = Invoke-Json -Method Post -Url "$BaseUrl/api/v1/auth/login" -Body @{
        email = $adminEmail
        password = $adminPassword
    }
    if ($login.code -ne 0 -or -not $login.data.access_token) {
        throw "Staging admin login failed"
    }
    $token = [string]$login.data.access_token
    $headers = @{ Authorization = "Bearer $token" }
    $compliance = Invoke-Json -Method Get -Url "$BaseUrl/api/v1/admin/compliance" -Token $token
    if ($compliance.code -ne 0) { throw "Unable to read staging compliance status" }
    if ($compliance.data.required) {
        $accepted = Invoke-Json -Method Post -Url "$BaseUrl/api/v1/admin/compliance/accept" -Token $token -Body @{
            phrase = [string]$compliance.data.ack_phrase_zh
            language = "zh-CN"
        }
        if ($accepted.code -ne 0) { throw "Unable to acknowledge staging compliance gate" }
    }
    return $token
}

function New-TestGroup {
    param([string]$BaseUrl, [string]$Token, [string]$Name)
    $response = Invoke-Json -Method Post -Url "$BaseUrl/api/v1/admin/groups" -Token $Token -Body @{
        name = $Name
        description = "r18 isolated staging group"
        platform = "openai"
        rate_multiplier = 1.0
        subscription_type = "standard"
        long_context_pricing_enabled = $true
        model_allowlist = @{
            enabled = $true
            models = @("gpt-6.2-sol")
        }
    }
    if ($response.code -ne 0 -or -not $response.data.id) {
        throw "Unable to create staging group $Name"
    }
    return [int64]$response.data.id
}

function New-TestChannel {
    param([string]$BaseUrl, [string]$Token, [int64[]]$GroupIDs)
    $response = Invoke-Json -Method Post -Url "$BaseUrl/api/v1/admin/channels" -Token $Token -Body @{
        name = "r18-channel-count-$runId"
        description = "r18 isolated staging channel"
        status = "active"
        group_ids = $GroupIDs
        model_mapping = @{}
        billing_model_source = "requested"
        restrict_models = $false
        features = ""
        features_config = @{}
        apply_pricing_to_account_stats = $false
        account_stats_pricing_rules = @()
        model_pricing = @(
            @{
                platform = "openai"
                models = @("gpt-6.2-sol")
                billing_mode = "token"
                input_price = 0.0000008
                output_price = 0.000004
                cache_read_price = 0.00000004
                intervals = @()
                time_pricing = $null
            }
        )
    }
    if ($response.code -ne 0 -or -not $response.data.id) {
        throw "Unable to create staging channel"
    }
    return [int64]$response.data.id
}

function Get-Channel {
    param([string]$BaseUrl, [string]$Token, [int64]$ChannelID)
    $response = Invoke-Json -Method Get -Url "$BaseUrl/api/v1/admin/channels?page=1&page_size=100" -Token $Token
    if ($response.code -ne 0) { throw "Unable to list staging channels" }
    return @($response.data.items | Where-Object { [int64]$_.id -eq $ChannelID })[0]
}

function Get-GroupIDs {
    param([string]$BaseUrl, [string]$Token)
    $response = Invoke-Json -Method Get -Url "$BaseUrl/api/v1/admin/groups/all" -Token $Token
    if ($response.code -ne 0) { throw "Unable to list staging groups" }
    return @($response.data | ForEach-Object { [int64]$_.id })
}

function Remove-TestGroup {
    param([string]$BaseUrl, [string]$Token, [int64]$GroupID)
    $response = Invoke-Json -Method Delete -Url "$BaseUrl/api/v1/admin/groups/$GroupID" -Token $Token
    if ($response.code -ne 0) { throw "Unable to delete staging group $GroupID" }
}

$evidence = [ordered]@{
    schema_version = 1
    release_id = "local-r18-staging-$runId"
    old_image = $OldImage
    candidate_image = $CandidateImage
    testing_scope = "isolated-local-staging"
    result = "fail"
    scenarios = [ordered]@{}
}

try {
    foreach ($port in @($OldPort, $CandidatePort)) {
        if (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue) {
            throw "Staging port $port is already in use"
        }
    }
    foreach ($image in @($OldImage, $CandidateImage)) {
        if ((Invoke-Docker @("image", "inspect", $image) -AllowFailure).Code -ne 0) {
            throw "Required image is missing: $image"
        }
    }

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

    New-AppContainer -Name $old -Image $OldImage -Port $OldPort -Role "active" -SkipMigrations $false
    $oldToken = Get-AdminToken -BaseUrl "http://127.0.0.1:$OldPort"
    New-AppContainer -Name $candidate -Image $CandidateImage -Port $CandidatePort -Role "standby" -SkipMigrations $true
    $candidateToken = Get-AdminToken -BaseUrl "http://127.0.0.1:$CandidatePort"
    $migrationsBefore = Invoke-Psql -Sql "SELECT count(*) FROM schema_migrations;"

    $groupA = New-TestGroup -BaseUrl "http://127.0.0.1:$OldPort" -Token $oldToken -Name "r18-stage-$runId-a"
    $groupB = New-TestGroup -BaseUrl "http://127.0.0.1:$OldPort" -Token $oldToken -Name "r18-stage-$runId-b"
    $groupC = New-TestGroup -BaseUrl "http://127.0.0.1:$OldPort" -Token $oldToken -Name "r18-stage-$runId-c"
    $unlinkedGroup = New-TestGroup -BaseUrl "http://127.0.0.1:$OldPort" -Token $oldToken -Name "r18-stage-$runId-unlinked"
    $channelID = New-TestChannel -BaseUrl "http://127.0.0.1:$OldPort" -Token $oldToken -GroupIDs @($groupA, $groupB, $groupC)

    $oldInitial = Get-Channel -BaseUrl "http://127.0.0.1:$OldPort" -Token $oldToken -ChannelID $channelID
    $candidateInitial = Get-Channel -BaseUrl "http://127.0.0.1:$CandidatePort" -Token $candidateToken -ChannelID $channelID
    if (@($oldInitial.group_ids).Count -ne 3 -or @($candidateInitial.group_ids).Count -ne 3) {
        throw "Initial staging channel link count is not 3"
    }
    $initialPricing = $candidateInitial.model_pricing | ConvertTo-Json -Depth 20 -Compress
    $evidence.scenarios["multiple_groups_linked_to_channel"] = $true

    Remove-TestGroup -BaseUrl "http://127.0.0.1:$OldPort" -Token $oldToken -GroupID $groupA
    $oldAfterOne = Get-Channel -BaseUrl "http://127.0.0.1:$OldPort" -Token $oldToken -ChannelID $channelID
    $candidateAfterOne = Get-Channel -BaseUrl "http://127.0.0.1:$CandidatePort" -Token $candidateToken -ChannelID $channelID
    if (@($oldAfterOne.group_ids).Count -ne 3) {
        throw "Old r17 baseline no longer reproduces the stale group count"
    }
    if (@($candidateAfterOne.group_ids).Count -ne 2) {
        throw "Candidate did not reduce the group count to 2"
    }
    $candidateGroups = Get-GroupIDs -BaseUrl "http://127.0.0.1:$CandidatePort" -Token $candidateToken
    if ($candidateGroups -contains $groupA) {
        throw "Soft-deleted group is still visible in candidate group selector"
    }
    $evidence.scenarios["delete_one_group_old_stale_count_reproduced"] = $true
    $evidence.scenarios["delete_one_group_candidate_count_reduced_to_2"] = $true
    $evidence.scenarios["soft_deleted_group_hidden_from_selector"] = $true

    Remove-TestGroup -BaseUrl "http://127.0.0.1:$OldPort" -Token $oldToken -GroupID $groupB
    Remove-TestGroup -BaseUrl "http://127.0.0.1:$OldPort" -Token $oldToken -GroupID $groupC
    $oldAfterAll = Get-Channel -BaseUrl "http://127.0.0.1:$OldPort" -Token $oldToken -ChannelID $channelID
    $candidateAfterAll = Get-Channel -BaseUrl "http://127.0.0.1:$CandidatePort" -Token $candidateToken -ChannelID $channelID
    if (@($oldAfterAll.group_ids).Count -ne 3) {
        throw "Old r17 baseline did not retain all stale links"
    }
    if (@($candidateAfterAll.group_ids).Count -ne 0) {
        throw "Candidate did not reduce the group count to 0"
    }
    $finalPricing = $candidateAfterAll.model_pricing | ConvertTo-Json -Depth 20 -Compress
    if ($initialPricing -ne $finalPricing) {
        throw "Channel pricing changed during group deletion"
    }
    $candidateGroups = Get-GroupIDs -BaseUrl "http://127.0.0.1:$CandidatePort" -Token $candidateToken
    if ($candidateGroups -notcontains $unlinkedGroup) {
        throw "Unlinked valid group was affected"
    }
    $evidence.scenarios["delete_all_groups_candidate_count_zero"] = $true
    $evidence.scenarios["channel_pricing_unchanged"] = $true
    $evidence.scenarios["unlinked_valid_group_unaffected"] = $true

    foreach ($path in @("/home", "/login", "/model-plaza")) {
        $response = Invoke-WebRequest -Uri "http://127.0.0.1:$CandidatePort$path" -UseBasicParsing -TimeoutSec 15
        if ($response.StatusCode -ne 200) { throw "Candidate page failed: $path" }
    }
    $evidence.scenarios["candidate_home_login_model_plaza_http_200"] = $true
    $migrationsAfter = Invoke-Psql -Sql "SELECT count(*) FROM schema_migrations;"
    if ($migrationsBefore -ne $migrationsAfter) {
        throw "Schema migration count changed unexpectedly"
    }
    $evidence["schema_migrations_before"] = [int]$migrationsBefore
    $evidence["schema_migrations_after"] = [int]$migrationsAfter
    $evidence.scenarios["no_database_migrations_applied"] = $true
    $evidence["group_count_sequence"] = @(3, 2, 0)
    $evidence["result"] = "pass"
} catch {
    $failure = $_
    $evidence["failure"] = $_.Exception.Message
} finally {
    foreach ($name in @($candidate, $old, $redis, $postgres)) {
        Invoke-Docker @("rm", "-f", $name) -AllowFailure | Out-Null
    }
    Invoke-Docker @("network", "rm", $network) -AllowFailure | Out-Null
    Invoke-Docker @("volume", "rm", $dataVolume) -AllowFailure | Out-Null
}

$evidence["tested_at"] = (Get-Date).ToString("o")
New-Item -ItemType Directory -Path $outputDir -Force | Out-Null
$evidence | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $evidencePath -Encoding utf8NoBOM
if ($failure) {
    throw "r18 staging verification failed: $($failure.Exception.Message)"
}

Write-Host "PASS r18 channel group count staging verification"
Write-Host "EVIDENCE=$evidencePath"
Write-Host "EVIDENCE_SHA256=$((Get-FileHash -LiteralPath $evidencePath -Algorithm SHA256).Hash.ToLowerInvariant())"
