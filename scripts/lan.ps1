#requires -Version 5.1
<#
.SYNOPSIS
  Makes LoveService reachable from phones and other computers on the same Wi-Fi.

.DESCRIPTION
  Detects this computer's LAN IPv4 address, writes the matching PUBLIC_BASE_URL,
  MEDIA_BASE_URL and S3_PUBLIC_URL into .env, opens the required Windows
  Firewall ports and optionally starts the Docker stack.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts/lan.ps1

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts/lan.ps1 -Start
#>
param(
    [switch]$Start,
    [switch]$FixMedia,
    [switch]$NoFirewall,
    [int]$ApiPort = 8080,
    [int]$PostgresPort = 5432,
    [int]$RedisPort = 6379,
    [int]$KafkaPort = 29092,
    [int]$KafkaUIPort = 8081,
    [int]$MinioPort = 9000,
    [int]$MinioConsolePort = 9001
)

$ErrorActionPreference = "Stop"
$repo = Split-Path -Parent $PSScriptRoot
Set-Location $repo

$reservedPorts = New-Object 'System.Collections.Generic.HashSet[int]'

function Test-TcpPortFree([int]$Port) {
    $listening = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue
    if ($listening) { return $false }

    # Fallback for hosts where Get-NetTCPConnection is unavailable.
    $listener = $null
    try {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, $Port)
        $listener.Start()
        return $true
    } catch {
        return $false
    } finally {
        if ($listener) { $listener.Stop() }
    }
}

function Test-OurContainerPort([int]$Port) {
    return $ourPorts.Contains($Port)
}

function Find-FreePort([int]$Start) {
    for ($port = $Start; $port -lt ($Start + 100); $port++) {
        if ($reservedPorts.Contains($port)) { continue }
        if (Test-OurContainerPort $port) {
            [void]$reservedPorts.Add($port)
            return $port
        }
        if (Test-TcpPortFree $port) {
            [void]$reservedPorts.Add($port)
            return $port
        }
    }
    return $Start
}

function Get-DotEnvValue([string]$Path, [string]$Key) {
    if (-not (Test-Path $Path)) { return $null }
    foreach ($line in Get-Content -Encoding UTF8 $Path) {
        if ($line.StartsWith("$Key=")) { return $line.Substring($Key.Length + 1).Trim() }
    }
    return $null
}

function Port-Or([string]$Value, [int]$Fallback) {
    $number = 0
    if ($Value -and [int]::TryParse($Value, [ref]$number)) { return $number }
    return $Fallback
}

# Media rows created before the LAN switch still contain localhost URLs. Rewrite
# them so photos already stored in MinIO keep loading from a phone.
function Repair-StoredMedia([string]$ApiBase, [string]$MinioBase) {
    $ErrorActionPreference = "Continue"
    $running = $null
    try {
        $running = docker compose ps -q postgres 2>$null
    } catch {
        $running = $null
    }
    if (-not $running) {
        Write-Host "Media URL repair skipped: Postgres is not running."
        return
    }
    $sql = @"
UPDATE photos SET url = regexp_replace(url, '^https?://[^/]+/love-media/', '$MinioBase/love-media/')
WHERE url ~ '^https?://[^/]+/love-media/';
UPDATE photos SET url = regexp_replace(url, '^https?://[^/]+/media/', '$ApiBase/media/')
WHERE url ~ '^https?://[^/]+/media/';
UPDATE messages SET media_url = regexp_replace(media_url, '^https?://[^/]+/love-media/', '$MinioBase/love-media/')
WHERE media_url ~ '^https?://[^/]+/love-media/';
UPDATE messages SET media_url = regexp_replace(media_url, '^https?://[^/]+/media/', '$ApiBase/media/')
WHERE media_url ~ '^https?://[^/]+/media/';
UPDATE face_verifications SET selfie_url = regexp_replace(selfie_url, '^https?://[^/]+/love-media/', '$MinioBase/love-media/')
WHERE selfie_url ~ '^https?://[^/]+/love-media/';
UPDATE face_verifications SET selfie_url = regexp_replace(selfie_url, '^https?://[^/]+/media/', '$ApiBase/media/')
WHERE selfie_url ~ '^https?://[^/]+/media/';
"@
    $code = 1
    try {
        $sql | docker compose exec -T postgres psql -U love -d love -v ON_ERROR_STOP=1 2>&1 | Out-Null
        $code = $LASTEXITCODE
    } catch {
        $code = 1
    }
    if ($code -eq 0) {
        Write-Host "Updated stored media URLs to $ApiBase and $MinioBase"
    } else {
        Write-Warning "Could not update stored media URLs (Docker may be stopped)."
    }
}

function Test-VirtualAdapter([string]$name) {
    if (-not $name) { return $false }
    return $name -match '(?i)vEthernet|WSL|Hyper-V|VMware|VirtualBox|VBox|Docker|Loopback|VPN|OpenVPN|Tailscale|ZeroTier|TAP|TUN|Bluetooth|Npcap'
}

function Get-LanIPv4 {
    # 1) Interface that owns the default route: this is the network the user is on.
    $configs = Get-NetIPConfiguration -ErrorAction SilentlyContinue |
        Where-Object {
            $_.IPv4DefaultGateway -ne $null -and
            $_.NetAdapter.Status -eq 'Up' -and
            -not (Test-VirtualAdapter $_.InterfaceAlias)
        }
    foreach ($cfg in $configs) {
        $addr = $cfg.IPv4Address | Where-Object { $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1
        if ($addr) { return $addr.IPAddress }
    }

    # 2) Ask the OS which source address it would use for outbound traffic.
    try {
        $udp = New-Object System.Net.Sockets.UdpClient
        $udp.Connect("8.8.8.8", 80)
        $ip = $udp.Client.LocalEndPoint.Address.ToString()
        $udp.Close()
        if ($ip -notlike '127.*' -and $ip -notlike '169.254.*') { return $ip }
    } catch {
        # Offline: fall through to adapter scanning.
    }

    # 3) Last resort: first private IPv4 on a non-virtual adapter.
    $addresses = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object {
            $_.IPAddress -notlike '127.*' -and
            $_.IPAddress -notlike '169.254.*' -and
            -not (Test-VirtualAdapter $_.InterfaceAlias)
        }
    foreach ($entry in $addresses) { return $entry.IPAddress }
    return $null
}

function Set-DotEnvValue {
    param(
        [System.Collections.Generic.List[string]]$Lines,
        [string]$Key,
        [string]$Value
    )
    $prefix = "$Key="
    $first = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i].StartsWith($prefix)) {
            if ($first -lt 0) {
                $first = $i
            } else {
                # Drop duplicate keys so the last value cannot win by accident.
                $Lines.RemoveAt($i)
                $i--
            }
        }
    }
    if ($first -ge 0) {
        $Lines[$first] = "$prefix$Value"
    } else {
        $Lines.Add("$prefix$Value")
    }
}

$lanIP = Get-LanIPv4
if (-not $lanIP) {
    Write-Error "Could not detect a LAN IPv4 address. Connect to Wi-Fi or an Ethernet network and run the script again."
    exit 1
}

# Other local stacks often hold 8080/5432/6379. Shift to the next free port so
# LoveService can run next to them without stopping anything. Ports that this
# compose project already publishes are kept, so re-running the script is safe.
$envPath = Join-Path $repo ".env"
$ourPorts = New-Object 'System.Collections.Generic.HashSet[int]'
try {
    foreach ($mapping in (docker compose ps --format '{{.Ports}}' 2>$null)) {
        foreach ($match in [regex]::Matches([string]$mapping, '(?:0\.0\.0\.0|\[::\]):(\d+)(?:-(\d+))?->')) {
            $first = [int]$match.Groups[1].Value
            $last = if ($match.Groups[2].Success) { [int]$match.Groups[2].Value } else { $first }
            for ($port = $first; $port -le $last; $port++) {
                [void]$ourPorts.Add($port)
            }
        }
    }
} catch {
    # No stack running yet.
}

$requested = @{
    Api          = Port-Or (Get-DotEnvValue $envPath 'API_PORT') $ApiPort
    Postgres     = Port-Or (Get-DotEnvValue $envPath 'POSTGRES_PORT') $PostgresPort
    Redis        = Port-Or (Get-DotEnvValue $envPath 'REDIS_PORT') $RedisPort
    Kafka        = Port-Or (Get-DotEnvValue $envPath 'KAFKA_PORT') $KafkaPort
    KafkaUI      = Port-Or (Get-DotEnvValue $envPath 'KAFKA_UI_PORT') $KafkaUIPort
    Minio        = Port-Or (Get-DotEnvValue $envPath 'MINIO_PORT') $MinioPort
    MinioConsole = Port-Or (Get-DotEnvValue $envPath 'MINIO_CONSOLE_PORT') $MinioConsolePort
}
$ApiPort = Find-FreePort $requested.Api
$PostgresPort = Find-FreePort $requested.Postgres
$RedisPort = Find-FreePort $requested.Redis
$KafkaPort = Find-FreePort $requested.Kafka
$KafkaUIPort = Find-FreePort $requested.KafkaUI
$MinioPort = Find-FreePort $requested.Minio
$MinioConsolePort = Find-FreePort $requested.MinioConsole

$publicBase = "http://${lanIP}:$ApiPort"
$mediaBase = "$publicBase/media"
$s3Public = "http://${lanIP}:$MinioPort/love-media"

$lines = New-Object 'System.Collections.Generic.List[string]'
if (Test-Path $envPath) {
    Get-Content -Encoding UTF8 $envPath | ForEach-Object { $lines.Add($_) }
} elseif (Test-Path (Join-Path $repo ".env.example")) {
    Get-Content -Encoding UTF8 (Join-Path $repo ".env.example") | ForEach-Object { $lines.Add($_) }
}

Set-DotEnvValue $lines "HTTP_ADDR" ":$ApiPort"
Set-DotEnvValue $lines "API_PORT" "$ApiPort"
Set-DotEnvValue $lines "POSTGRES_PORT" "$PostgresPort"
Set-DotEnvValue $lines "REDIS_PORT" "$RedisPort"
Set-DotEnvValue $lines "KAFKA_PORT" "$KafkaPort"
Set-DotEnvValue $lines "KAFKA_UI_PORT" "$KafkaUIPort"
Set-DotEnvValue $lines "MINIO_PORT" "$MinioPort"
Set-DotEnvValue $lines "MINIO_CONSOLE_PORT" "$MinioConsolePort"
Set-DotEnvValue $lines "PUBLIC_BASE_URL" $publicBase
Set-DotEnvValue $lines "MEDIA_BASE_URL" $mediaBase
Set-DotEnvValue $lines "S3_PUBLIC_URL" $s3Public
Set-DotEnvValue $lines "CORS_ORIGINS" "*"

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllLines($envPath, $lines, $utf8NoBom)

Write-Host ""
Write-Host "LAN address: $lanIP"
if ($requested.Api -ne $ApiPort) { Write-Host "Port $($requested.Api) was busy: API uses $ApiPort" }
if ($requested.Postgres -ne $PostgresPort) { Write-Host "Port $($requested.Postgres) was busy: Postgres uses $PostgresPort" }
if ($requested.Redis -ne $RedisPort) { Write-Host "Port $($requested.Redis) was busy: Redis uses $RedisPort" }
if ($requested.Kafka -ne $KafkaPort) { Write-Host "Port $($requested.Kafka) was busy: Kafka uses $KafkaPort" }
if ($requested.Minio -ne $MinioPort) { Write-Host "Port $($requested.Minio) was busy: MinIO uses $MinioPort" }
Write-Host "Wrote $envPath"
Write-Host "  PUBLIC_BASE_URL=$publicBase"
Write-Host "  MEDIA_BASE_URL=$mediaBase"
Write-Host "  S3_PUBLIC_URL=$s3Public"

if (-not $NoFirewall) {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
    if ($isAdmin) {
        $rules = @(
            @{ Name = "LoveService API (TCP $ApiPort)"; Port = $ApiPort },
            @{ Name = "LoveService Kafka UI (TCP $KafkaUIPort)"; Port = $KafkaUIPort },
            @{ Name = "LoveService MinIO (TCP $MinioPort)"; Port = $MinioPort },
            @{ Name = "LoveService MinIO Console (TCP $MinioConsolePort)"; Port = $MinioConsolePort }
        )
        foreach ($rule in $rules) {
            $existing = Get-NetFirewallRule -DisplayName $rule.Name -ErrorAction SilentlyContinue
            if (-not $existing) {
                New-NetFirewallRule -DisplayName $rule.Name -Direction Inbound -Action Allow `
                    -Protocol TCP -LocalPort $rule.Port -Profile Private,Domain | Out-Null
                Write-Host "Firewall: opened TCP $($rule.Port)"
            } else {
                Write-Host "Firewall: TCP $($rule.Port) already allowed"
            }
        }
    } else {
        Write-Warning "Not running as Administrator: firewall ports were not opened."
        Write-Host "Run this in an elevated PowerShell to allow phones to connect:"
        Write-Host "  powershell -ExecutionPolicy Bypass -File scripts/lan.ps1"
    }
}

Write-Host ""
Write-Host "On your phone (same Wi-Fi) open:"
Write-Host "  $publicBase/docs"

if ($Start) {
    Write-Host ""
    Write-Host "Starting Docker stack..."
    docker compose up -d --build
    if ($LASTEXITCODE -ne 0) {
        Write-Error "docker compose up failed. Is Docker Desktop running?"
        exit 1
    }
    $ready = $false
    for ($i = 0; $i -lt 60; $i++) {
        try {
            $response = Invoke-WebRequest -Uri "http://127.0.0.1:$ApiPort/ready" -UseBasicParsing -TimeoutSec 3
            if ($response.StatusCode -eq 200) { $ready = $true; break }
        } catch {
            Start-Sleep -Seconds 2
        }
    }
    if ($ready) {
        Write-Host "API is ready: $publicBase"
        Repair-StoredMedia -ApiBase $publicBase -MinioBase "http://${lanIP}:$MinioPort"
    } else {
        Write-Warning "API did not become ready in time. Check: docker compose logs api"
    }
} elseif ($FixMedia) {
    Repair-StoredMedia -ApiBase $publicBase -MinioBase "http://${lanIP}:$MinioPort"
}
