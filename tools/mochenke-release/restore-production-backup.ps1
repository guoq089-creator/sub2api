param(
    [string]$BackupPath = "C:\Users\30762\.mochenke-backups\production-offsite\sub2api-backup-20261209-022448.tar.gz.gpg",
    [string]$ShaPath = "C:\Users\30762\.mochenke-backups\production-offsite\sub2api-backup-20261209-022448.tar.gz.gpg.sha256",
    [string]$GnuPGHome = "C:\Users\30762\.mochenke-secrets\backup-encryption-20261204\gnupg",
    [string]$PassphraseFile = "C:\Users\30762\.mochenke-secrets\backup-passphrase-20261204\secret.txt"
)

$ErrorActionPreference = "Stop"
$workspaceRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$runId = [Guid]::NewGuid().ToString("N").Substring(0, 8)
$prefix = "mochenke-restore-$runId"
$network = "$prefix-net"
$postgres = "$prefix-postgres"
$redis = "$prefix-redis"
$oldContainer = "$prefix-old"
$candidateContainer = "$prefix-candidate"
$dataVolume = "$prefix-data"
$oldPort = 28200
$candidatePort = 28201
$dbName = "sub2api"
$dbUser = "sub2api"
$dbPassword = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(24))
$outputDir = Join-Path $workspaceRoot "release-output"
$evidencePath = Join-Path $outputDir "backup-restore-evidence.json"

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
    param([string]$Container, [int]$Seconds = 120)
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        $state = (Invoke-Docker @("inspect", "--format", "{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}", $Container) -AllowFailure).Output.Trim()
        if ($state -eq "healthy") { return }
        if ($state -in @("unhealthy", "exited", "dead")) {
            $logs = (Invoke-Docker @("logs", "--tail", "100", $Container) -AllowFailure).Output
            throw "PostgreSQL entered state $state. Logs: $logs"
        }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)
    throw "PostgreSQL health check timed out"
}

function Invoke-PsqlScalar {
    param([string]$Sql)
    return (Invoke-Docker @(
        "exec", $postgres, "psql", "-U", $dbUser, "-d", $dbName,
        "-v", "ON_ERROR_STOP=1", "-Atc", $Sql
    )).Output.Trim()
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
    throw "Application did not become ready: $Url. Logs: $logs"
}

function Stop-Gracefully {
    param([string]$Container)
    Invoke-Docker @("stop", "-t", "30", $Container) | Out-Null
    $exitCode = (Invoke-Docker @("inspect", "--format", "{{.State.ExitCode}}", $Container)).Output.Trim()
    if ($exitCode -ne "0") { throw "Container $Container did not shut down cleanly" }
}

New-Item -ItemType Directory -Path $outputDir -Force | Out-Null
foreach ($path in @($BackupPath, $ShaPath, $PassphraseFile)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Required file missing: $path" }
}
if (-not (Test-Path -LiteralPath $GnuPGHome -PathType Container)) { throw "GnuPG home missing: $GnuPGHome" }

$expectedHash = (Get-Content -LiteralPath $ShaPath).Split()[0].ToUpperInvariant()
$actualHash = (Get-FileHash -LiteralPath $BackupPath -Algorithm SHA256).Hash.ToUpperInvariant()
if ($expectedHash -ne $actualHash) { throw "Encrypted backup SHA-256 mismatch" }

$restoreStarted = Get-Date
try {
    Invoke-Docker @("network", "create", $network) | Out-Null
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
    Wait-Healthy -Container $postgres
    Invoke-Docker @(
        "run", "-d", "--name", $redis, "--network", $network,
        "--health-cmd", "redis-cli ping",
        "--health-interval", "2s",
        "--health-timeout", "2s",
        "--health-retries", "30",
        "redis:8-alpine"
    ) | Out-Null
    Wait-Healthy -Container $redis

    $backupDir = Split-Path -Parent ([System.IO.Path]::GetFullPath($BackupPath))
    $backupName = Split-Path -Leaf $BackupPath
    $gnupgPath = [System.IO.Path]::GetFullPath($GnuPGHome)
    $passDir = Split-Path -Parent ([System.IO.Path]::GetFullPath($PassphraseFile))
    $passName = Split-Path -Leaf $PassphraseFile

    $restoreScript = @"
set -eu
apk add --no-cache gnupg >/dev/null
mkdir -p /tmp/gnupg /tmp/extract
chmod 700 /tmp/gnupg
cp -a /keys/. /tmp/gnupg/
export GNUPGHOME=/tmp/gnupg
gpg --batch --yes --pinentry-mode loopback --passphrase-file "/pass/$passName" \
  --output /tmp/backup.tar.gz --decrypt "/backup/$backupName"
tar -xzf /tmp/backup.tar.gz -C /tmp/extract
cd /tmp/extract
sha256sum -c manifest.sha256 >/dev/null
PGPASSWORD="$dbPassword" pg_restore -h "$postgres" -U "$dbUser" -d "$dbName" \
  --no-owner --no-acl /tmp/extract/sub2api.dump >/dev/null 2>&1
awk -F= '/^(JWT_SECRET|TOTP_ENCRYPTION_KEY|PAYMENT_PROVIDER_ENCRYPTION_KEY|PAYMENT_PROVIDER_ENCRYPTION_KEY_PREVIOUS)=/{print "__ENV__"`$0}' /tmp/extract/env
rm -rf /tmp/backup.tar.gz /tmp/extract /tmp/gnupg
"@
    $restoreResult = Invoke-Docker @(
        "run", "--rm", "--network", $network,
        "--entrypoint", "sh",
        "-v", "${backupDir}:/backup:ro",
        "-v", "${gnupgPath}:/keys:ro",
        "-v", "${passDir}:/pass:ro",
        "-e", "DATABASE_HOST=$postgres",
        "-e", "DATABASE_USER=$dbUser",
        "-e", "DATABASE_DBNAME=$dbName",
        "postgres:18-alpine",
        "-c", $restoreScript
    )

    $userCount = [int64](Invoke-PsqlScalar "SELECT count(*) FROM users;")
    $orderCount = [int64](Invoke-PsqlScalar "SELECT count(*) FROM payment_orders;")
    $redeemCount = [int64](Invoke-PsqlScalar "SELECT count(*) FROM redeem_codes;")
    $settingCount = [int64](Invoke-PsqlScalar "SELECT count(*) FROM settings;")
    $migrationCount = [int64](Invoke-PsqlScalar "SELECT count(*) FROM schema_migrations;")
    $balanceTotal = Invoke-PsqlScalar "SELECT coalesce(sum(balance), 0)::text FROM users;"

    $env:MOCHENKE_POSTGRES_CONTAINER = $postgres
    $env:MOCHENKE_DATABASE_NAME = $dbName
    $env:MOCHENKE_DATABASE_USER = $dbUser
    Push-Location (Join-Path $workspaceRoot "deploy\mochenke")
    try {
        & python release.py check-database *> (Join-Path $outputDir "restore-compatibility.log")
        $compatExit = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    if ($compatExit -ne 0) { throw "Restored database failed compatibility probe" }

    $secretEnvironment = @{}
    foreach ($line in ($restoreResult.Output -split "`r?`n")) {
        if ($line.StartsWith("__ENV__")) {
            $entry = $line.Substring(7)
            $index = $entry.IndexOf("=")
            if ($index -gt 0) {
                $secretEnvironment[$entry.Substring(0, $index)] = $entry.Substring($index + 1)
            }
        }
    }
    foreach ($requiredSecret in @("JWT_SECRET", "TOTP_ENCRYPTION_KEY", "PAYMENT_PROVIDER_ENCRYPTION_KEY")) {
        if (-not $secretEnvironment.ContainsKey($requiredSecret) -or -not $secretEnvironment[$requiredSecret]) {
            throw "Restored production environment is missing required bootstrap secret: $requiredSecret"
        }
    }

    $beforeFingerprint = Invoke-PsqlScalar @"
SELECT concat_ws('|',
  (SELECT count(*) FROM users),
  (SELECT coalesce(sum(balance), 0)::text FROM users),
  (SELECT count(*) FROM payment_orders),
  (SELECT coalesce(sum(amount), 0)::text FROM payment_orders),
  (SELECT count(*) FROM redeem_codes),
  (SELECT coalesce(sum(value), 0)::text FROM redeem_codes),
  (SELECT count(*) FROM api_keys),
  (SELECT count(*) FROM payment_provider_instances),
  (SELECT count(*) FROM payment_audit_logs),
  (SELECT count(*) FROM settings),
  (SELECT count(*) FROM schema_migrations)
);
"@

    Invoke-Docker @("volume", "create", $dataVolume) | Out-Null
    Invoke-Docker @(
        "run", "--rm", "-v", "${dataVolume}:/app/data", "alpine:3.21",
        "sh", "-c", "mkdir -p /app/data/logs /app/data/pages /app/data/plugins && printf 'installed_at=%s\n' '2026-12-09T00:00:00Z' > /app/data/.installed"
    ) | Out-Null

    $baseAppArgs = @(
        "--network", $network,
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
        "-e", "SERVER_MODE=release",
        "-e", "TZ=Asia/Shanghai",
        "-e", "LOG_OUTPUT_TO_FILE=false",
        "-e", "LOG_LEVEL=debug",
        "-e", "OPS_ENABLED=false",
        "-e", "CHANNEL_MONITOR_V2_DISABLE_AGGREGATOR=1",
        "-e", "MOCHENKE_MANAGED_RELEASE=true",
        "-e", "MOCHENKE_IN_APP_UPDATE=false"
    )
    foreach ($key in $secretEnvironment.Keys) {
        if ($secretEnvironment[$key]) { $baseAppArgs += @("-e", "$key=$($secretEnvironment[$key])") }
    }

    # Old production version boots against the restored production snapshot.
    $oldArgs = @(
        "run", "-d", "--name", $oldContainer,
        "-p", "127.0.0.1:${oldPort}:8080"
    ) + $baseAppArgs + @(
        "-e", "MOCHENKE_INSTANCE_ROLE=active",
        "-e", "MOCHENKE_BACKGROUND_WORKERS=false",
        "mochenke/sub2api:0.2.27-mochenke-r16-staging-old"
    )
    Invoke-Docker $oldArgs | Out-Null
    Wait-App -Url "http://127.0.0.1:${oldPort}/health" -Container $oldContainer
    Invoke-WebRequest -Uri "http://127.0.0.1:${oldPort}/api/v1/settings/public" -UseBasicParsing -TimeoutSec 15 | Out-Null

    # Candidate migration runs as a one-shot job while old stays online.
    $migrateArgs = @(
        "run", "--rm", "--name", "$prefix-migrate"
    ) + $baseAppArgs + @(
        "-e", "MOCHENKE_INSTANCE_ROLE=active",
        "-e", "MOCHENKE_BACKGROUND_WORKERS=false",
        "-e", "MOCHENKE_SKIP_MIGRATIONS=false",
        "mochenke/sub2api:0.2.27-mochenke-r17-safe-release",
        "/app/sub2api", "--migrate-only"
    )
    Invoke-Docker $migrateArgs | Out-Null
    Invoke-WebRequest -Uri "http://127.0.0.1:${oldPort}/health" -UseBasicParsing -TimeoutSec 10 | Out-Null

    $candidateArgs = @(
        "run", "-d", "--name", $candidateContainer,
        "-p", "127.0.0.1:${candidatePort}:8080"
    ) + $baseAppArgs + @(
        "-e", "MOCHENKE_INSTANCE_ROLE=standby",
        "-e", "MOCHENKE_SKIP_MIGRATIONS=true",
        "-e", "MOCHENKE_WORKER_PROMOTION_ENABLED=false",
        "mochenke/sub2api:0.2.27-mochenke-r17-safe-release"
    )
    Invoke-Docker $candidateArgs | Out-Null
    Wait-App -Url "http://127.0.0.1:${candidatePort}/health" -Container $candidateContainer
    Invoke-WebRequest -Uri "http://127.0.0.1:${candidatePort}/api/v1/settings/public" -UseBasicParsing -TimeoutSec 15 | Out-Null
    Stop-Gracefully -Container $candidateContainer
    Stop-Gracefully -Container $oldContainer

    $afterFingerprint = Invoke-PsqlScalar @"
SELECT concat_ws('|',
  (SELECT count(*) FROM users),
  (SELECT coalesce(sum(balance), 0)::text FROM users),
  (SELECT count(*) FROM payment_orders),
  (SELECT coalesce(sum(amount), 0)::text FROM payment_orders),
  (SELECT count(*) FROM redeem_codes),
  (SELECT coalesce(sum(value), 0)::text FROM redeem_codes),
  (SELECT count(*) FROM api_keys),
  (SELECT count(*) FROM payment_provider_instances),
  (SELECT count(*) FROM payment_audit_logs),
  (SELECT count(*) FROM settings),
  (SELECT count(*) FROM schema_migrations)
);
"@
    if ($beforeFingerprint -ne $afterFingerprint) {
        throw "Production snapshot data changed during compatibility startup"
    }

    $evidence = [ordered]@{
        schema_version = 1
        backup_file = [System.IO.Path]::GetFileName($BackupPath)
        backup_size = (Get-Item -LiteralPath $BackupPath).Length
        backup_sha256 = $actualHash.ToLowerInvariant()
        restored_at = (Get-Date).ToString("o")
        restore_duration_seconds = [Math]::Round(((Get-Date) - $restoreStarted).TotalSeconds, 2)
        checksum_verified = $true
        manifest_verified = $true
        compatibility_probe_passed = $true
        r16_started_on_production_snapshot = $true
        r17_started_on_production_snapshot = $true
        production_snapshot_unchanged = $true
        schema_migrations = $migrationCount
        users = $userCount
        payment_orders = $orderCount
        redeem_codes = $redeemCount
        settings = $settingCount
        user_balance_sum = $balanceTotal
        result = "pass"
    }
    $evidence | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $evidencePath -Encoding utf8NoBOM
} finally {
    foreach ($name in @($candidateContainer, $oldContainer, $redis, $postgres)) {
        Invoke-Docker @("rm", "-f", $name) -AllowFailure | Out-Null
    }
    Invoke-Docker @("network", "rm", $network) -AllowFailure | Out-Null
    Invoke-Docker @("volume", "rm", $dataVolume) -AllowFailure | Out-Null
    Remove-Item Env:\MOCHENKE_POSTGRES_CONTAINER -ErrorAction SilentlyContinue
    Remove-Item Env:\MOCHENKE_DATABASE_NAME -ErrorAction SilentlyContinue
    Remove-Item Env:\MOCHENKE_DATABASE_USER -ErrorAction SilentlyContinue
}

$hash = (Get-FileHash -LiteralPath $evidencePath -Algorithm SHA256).Hash.ToLowerInvariant()
Write-Host "PASS encrypted production backup restored into isolated PostgreSQL"
Write-Host "EVIDENCE=$evidencePath"
Write-Host "EVIDENCE_SHA256=$hash"
