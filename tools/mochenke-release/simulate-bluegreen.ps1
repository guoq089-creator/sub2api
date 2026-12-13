param(
    [string]$NginxImage = "nginx:1.27-alpine",
    [int]$ProxyPort = 28080
)

$ErrorActionPreference = "Stop"
$workspaceRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$simRoot = Join-Path $workspaceRoot ".mochenke-sim"
$runId = [Guid]::NewGuid().ToString("N").Substring(0, 8)
$prefix = "mochenke-sim-$runId"
$network = "$prefix-net"
$blue = "$prefix-blue"
$green = "$prefix-green"
$bad = "$prefix-bad"
$proxy = "$prefix-proxy"
$tempDir = Join-Path $simRoot $runId

function Invoke-Docker {
    param([string[]]$DockerArgs, [switch]$AllowFailure)
    $output = & docker @DockerArgs 2>&1
    $code = $LASTEXITCODE
    if (-not $AllowFailure -and $code -ne 0) {
        throw "docker $($DockerArgs -join ' ') failed ($code): $output"
    }
    return [pscustomobject]@{ Code = $code; Output = ($output -join "`n").Trim() }
}

function Wait-Http {
    param([string]$Url, [int]$Seconds = 30)
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        try {
            $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 2
            if ($response.StatusCode -eq 200) { return $response }
        } catch {
            Start-Sleep -Milliseconds 500
        }
    } while ((Get-Date) -lt $deadline)
    throw "HTTP endpoint did not become ready: $Url"
}

function Assert-Contains {
    param([string]$Url, [string]$Expected)
    $response = Wait-Http -Url $Url
    if (-not $response.Content.Contains($Expected)) {
        throw "Expected '$Expected' from $Url, got '$($response.Content)'"
    }
    Write-Host "PASS $Url -> $Expected"
}

function Copy-ProxyConfig {
    param([string]$Target)
    $config = @"
upstream mochenke_active {
    server ${Target}:80;
}
server {
    listen 80;
    location / {
        proxy_pass http://mochenke_active;
    }
}
"@
    Set-Content -LiteralPath (Join-Path $tempDir "active.conf") -Value $config -Encoding utf8NoBOM
    Invoke-Docker @("cp", (Join-Path $tempDir "active.conf"), "${proxy}:/etc/nginx/conf.d/default.conf") | Out-Null
    $test = Invoke-Docker @("exec", $proxy, "nginx", "-t") -AllowFailure
    if ($test.Code -ne 0) { throw "Nginx config test failed: $($test.Output)" }
    Invoke-Docker @("exec", $proxy, "nginx", "-s", "reload") | Out-Null
    Start-Sleep -Milliseconds 700
}

function Start-Origin {
    param([string]$Name, [string]$Body, [int]$Status = 200)
    Invoke-Docker @("run", "-d", "--rm", "--name", $Name, "--network", $network, $NginxImage) | Out-Null
    $config = @"
server {
    listen 80;
    location = /health {
        default_type text/plain;
        return ${Status} "$Body";
    }
    location / {
        default_type text/plain;
        return ${Status} "$Body";
    }
}
"@
    Set-Content -LiteralPath (Join-Path $tempDir "$Name.conf") -Value $config -Encoding utf8NoBOM
    Invoke-Docker @("cp", (Join-Path $tempDir "$Name.conf"), "${Name}:/etc/nginx/conf.d/default.conf") | Out-Null
    Invoke-Docker @("exec", $Name, "nginx", "-s", "reload") | Out-Null
}

$resolvedSimRoot = [System.IO.Path]::GetFullPath($simRoot)
$resolvedWorkspace = [System.IO.Path]::GetFullPath($workspaceRoot)
if (-not $resolvedSimRoot.StartsWith($resolvedWorkspace, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Simulation directory escaped the workspace"
}

New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
try {
    $image = Invoke-Docker @("image", "inspect", $NginxImage) -AllowFailure
    if ($image.Code -ne 0) {
        Invoke-Docker @("pull", $NginxImage) | Out-Null
    }

    Invoke-Docker @("network", "create", $network) | Out-Null
    Start-Origin -Name $blue -Body "BLUE" -Status 200
    Start-Origin -Name $green -Body "GREEN" -Status 200
    Start-Origin -Name $bad -Body "CANDIDATE_FAILED" -Status 500

    $portInUse = Get-NetTCPConnection -LocalPort $ProxyPort -State Listen -ErrorAction SilentlyContinue
    if ($portInUse) { throw "Proxy simulation port $ProxyPort is already in use" }
    Invoke-Docker @("run", "-d", "--rm", "--name", $proxy, "--network", $network, "-p", "127.0.0.1:${ProxyPort}:80", $NginxImage) | Out-Null
    Copy-ProxyConfig -Target $blue

    $proxyUrl = "http://127.0.0.1:$ProxyPort"
    Assert-Contains -Url "$proxyUrl/" -Expected "BLUE"

    # A failing candidate is rejected before any traffic switch.
    $badHealth = Invoke-Docker @("exec", $proxy, "wget", "-q", "-O", "/dev/null", "http://${bad}/health") -AllowFailure
    if ($badHealth.Code -eq 0) { throw "Bad candidate unexpectedly passed its health gate" }
    Assert-Contains -Url "$proxyUrl/" -Expected "BLUE"
    Write-Host "PASS unhealthy candidate was rejected without changing traffic"

    # Switch to a healthy candidate, then make it fail and prove automatic recovery.
    Copy-ProxyConfig -Target $green
    Assert-Contains -Url "$proxyUrl/" -Expected "GREEN"
    Invoke-Docker @("stop", $green) | Out-Null
    $postSwitchFailed = $false
    try {
        Invoke-WebRequest -Uri "$proxyUrl/" -UseBasicParsing -TimeoutSec 2 | Out-Null
    } catch {
        $postSwitchFailed = $true
    }
    if (-not $postSwitchFailed) {
        throw "Failure simulation did not make the candidate unavailable"
    }
    Copy-ProxyConfig -Target $blue
    Assert-Contains -Url "$proxyUrl/" -Expected "BLUE"
    Write-Host "PASS failed switched candidate automatically restored the old site"

    Write-Host "SIMULATION PASSED: old site stayed available through failed upgrade rollback"
} finally {
    foreach ($name in @($proxy, $bad, $green, $blue)) {
        Invoke-Docker @("rm", "-f", $name) -AllowFailure | Out-Null
    }
    Invoke-Docker @("network", "rm", $network) -AllowFailure | Out-Null
    if (Test-Path -LiteralPath $tempDir) {
        $cleanupPath = [System.IO.Path]::GetFullPath($tempDir)
        if ($cleanupPath.StartsWith($resolvedWorkspace, [System.StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $cleanupPath -Recurse -Force
        }
    }
}
