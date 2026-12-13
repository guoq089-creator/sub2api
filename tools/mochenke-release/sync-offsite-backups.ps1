param(
    [string]$SshTarget = "root@167.104.166.106",
    [string]$SshKey = "C:\Users\30762\.ssh\sub2api_deploy2_ed25519",
    [string]$Destination = "C:\Users\30762\.mochenke-backups\production-offsite",
    [string]$RemoteDirectory = "/root/sub2api-backups/daily",
    [int]$KeepLatest = 7
)

$ErrorActionPreference = "Stop"
New-Item -ItemType Directory -Path $Destination -Force | Out-Null

$remoteFiles = ssh -o BatchMode=yes -o ConnectTimeout=15 -i $SshKey $SshTarget `
    "find $RemoteDirectory -maxdepth 1 -type f -name '*.tar.gz.gpg' -printf '%f\n' | sort -r | head -$KeepLatest"
if ($LASTEXITCODE -ne 0) { throw "Unable to list remote encrypted backups" }

$copied = 0
foreach ($file in @($remoteFiles | Where-Object { $_ })) {
    $localBackup = Join-Path $Destination $file
    $localSha = "$localBackup.sha256"
    scp -q -i $SshKey "${SshTarget}:${RemoteDirectory}/${file}" $localBackup
    if ($LASTEXITCODE -ne 0) { throw "Failed to copy encrypted backup $file" }
    scp -q -i $SshKey "${SshTarget}:${RemoteDirectory}/${file}.sha256" $localSha
    if ($LASTEXITCODE -ne 0) { throw "Failed to copy checksum for $file" }

    $expected = (Get-Content -LiteralPath $localSha).Split()[0].ToUpperInvariant()
    $actual = (Get-FileHash -LiteralPath $localBackup -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($expected -ne $actual) { throw "SHA-256 mismatch after copying $file" }
    $copied++
}

$allFiles = @(Get-ChildItem -LiteralPath $Destination -File -Filter '*.tar.gz.gpg')
$totalBytes = ($allFiles | Measure-Object Length -Sum).Sum
Write-Host "PASS offsite encrypted backup sync completed"
Write-Host "verified_this_run=$copied"
Write-Host "encrypted_backups_retained=$($allFiles.Count)"
Write-Host "total_bytes=$totalBytes"
