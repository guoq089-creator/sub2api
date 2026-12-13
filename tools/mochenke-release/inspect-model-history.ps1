param(
    [string[]]$BackupPaths = @(
        "C:\Users\30762\.mochenke-backups\production-offsite\sub2api-backup-20261205-234554.tar.gz.gpg",
        "C:\Users\30762\.mochenke-backups\production-offsite\sub2api-backup-20261206-030136.tar.gz.gpg",
        "C:\Users\30762\.mochenke-backups\production-offsite\sub2api-backup-20261206-163002.tar.gz.gpg",
        "C:\Users\30762\.mochenke-backups\production-offsite\sub2api-backup-20261207-163001.tar.gz.gpg",
        "C:\Users\30762\.mochenke-backups\production-offsite\sub2api-backup-20261208-163001.tar.gz.gpg",
        "C:\Users\30762\.mochenke-backups\production-offsite\sub2api-backup-20261209-022448.tar.gz.gpg"
    ),
    [string]$GnuPGHome = "C:\Users\30762\.mochenke-secrets\backup-encryption-20261204\gnupg",
    [string]$PassphraseFile = "C:\Users\30762\.mochenke-secrets\backup-passphrase-20261204\secret.txt"
)

$ErrorActionPreference = "Stop"
$workspaceRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$outputDir = Join-Path $workspaceRoot "release-output\model-history"
$runId = [Guid]::NewGuid().ToString("N").Substring(0, 8)
$prefix = "mochenke-model-history-$runId"
$network = "$prefix-net"
$postgres = "$prefix-postgres"
$dbUser = "sub2api"
$dbPassword = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(24))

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
        if ($state -in @("unhealthy", "exited", "dead")) { throw "PostgreSQL entered state $state" }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)
    throw "PostgreSQL health check timed out"
}

New-Item -ItemType Directory -Path $outputDir -Force | Out-Null
$gnupgPath = [System.IO.Path]::GetFullPath($GnuPGHome)
$passDir = Split-Path -Parent ([System.IO.Path]::GetFullPath($PassphraseFile))
$passName = Split-Path -Leaf $PassphraseFile

try {
    Invoke-Docker @("network", "create", $network) | Out-Null
    Invoke-Docker @(
        "run", "-d", "--name", $postgres, "--network", $network,
        "-e", "POSTGRES_USER=$dbUser",
        "-e", "POSTGRES_PASSWORD=$dbPassword",
        "-e", "POSTGRES_DB=postgres",
        "--health-cmd", "pg_isready -U $dbUser -d postgres",
        "--health-interval", "2s",
        "--health-timeout", "2s",
        "--health-retries", "30",
        "postgres:18-alpine"
    ) | Out-Null
    Wait-Healthy -Container $postgres

    $index = 0
    foreach ($backupPathValue in $BackupPaths) {
        $backupPath = [System.IO.Path]::GetFullPath($backupPathValue)
        if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf)) { throw "Missing backup: $backupPath" }
        $shaPath = "$backupPath.sha256"
        if (-not (Test-Path -LiteralPath $shaPath -PathType Leaf)) { throw "Missing checksum: $shaPath" }
        $expected = (Get-Content -LiteralPath $shaPath).Split()[0].ToUpperInvariant()
        $actual = (Get-FileHash -LiteralPath $backupPath -Algorithm SHA256).Hash.ToUpperInvariant()
        if ($expected -ne $actual) { throw "SHA-256 mismatch for $([System.IO.Path]::GetFileName($backupPath))" }

        $dbName = "history_$index"
        Invoke-Docker @("exec", $postgres, "createdb", "-U", $dbUser, $dbName) | Out-Null
        $backupDir = Split-Path -Parent $backupPath
        $backupName = Split-Path -Leaf $backupPath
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
rm -rf /tmp/backup.tar.gz /tmp/extract /tmp/gnupg
"@
        Invoke-Docker @(
            "run", "--rm", "--network", $network,
            "--entrypoint", "sh",
            "-v", "${backupDir}:/backup:ro",
            "-v", "${gnupgPath}:/keys:ro",
            "-v", "${passDir}:/pass:ro",
            "postgres:18-alpine",
            "-c", $restoreScript
        ) | Out-Null

        $query = @"
SELECT json_build_object(
  'groups', COALESCE((
    SELECT json_agg(json_build_object(
      'id', id,
      'name', name,
      'platform', platform,
      'status', status,
      'model_allowlist', model_allowlist
    ) ORDER BY id)
    FROM groups
  ), '[]'::json),
  'channels', COALESCE((
    SELECT json_agg(json_build_object(
      'id', id,
      'name', name,
      'status', status,
      'model_mapping', model_mapping,
      'billing_model_source', billing_model_source,
      'restrict_models', restrict_models,
      'group_ids', COALESCE((
        SELECT json_agg(group_id ORDER BY group_id)
        FROM channel_groups
        WHERE channel_id = channels.id
      ), '[]'::json)
    ) ORDER BY id)
    FROM channels
  ), '[]'::json),
  'accounts', COALESCE((
    SELECT json_agg(json_build_object(
      'id', id,
      'name', name,
      'platform', platform,
      'type', type,
      'status', status,
      'model_mapping', CASE WHEN credentials ? 'model_mapping' THEN credentials->'model_mapping' ELSE '{}'::jsonb END,
      'group_ids', COALESCE((
        SELECT json_agg(group_id ORDER BY group_id)
        FROM account_groups
        WHERE account_id = accounts.id
      ), '[]'::json)
    ) ORDER BY id)
    FROM accounts
  ), '[]'::json)
);
"@
        $json = (Invoke-Docker @("exec", $postgres, "psql", "-U", $dbUser, "-d", $dbName, "-Atc", $query)).Output
        $pretty = ($json | ConvertFrom-Json) | ConvertTo-Json -Depth 100
        $slug = [System.IO.Path]::GetFileNameWithoutExtension([System.IO.Path]::GetFileNameWithoutExtension($backupName))
        $outputPath = Join-Path $outputDir "$slug.json"
        Set-Content -LiteralPath $outputPath -Value $pretty -Encoding utf8NoBOM
        Write-Host "restored=$($backupName) output=$outputPath"
        $index++
    }
} finally {
    Invoke-Docker @("rm", "-f", $postgres) -AllowFailure | Out-Null
    Invoke-Docker @("network", "rm", $network) -AllowFailure | Out-Null
}
