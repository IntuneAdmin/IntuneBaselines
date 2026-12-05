<#
.SYNOPSIS
    Test of Windows 11 (Schannel) hybride post-quantum TLS-groepen gebruikt bij uitgaande verbindingen.
.DESCRIPTION
    Deel 0 - Voorwaarden: build en de TLS-groepenlijst (registerwaarde EccCurves, lokaal of via policy).
    Deel 1 - PQC bevestigd via Cloudflare: curl.exe (Schannel) naar /cdn-cgi/trace; Cloudflare meldt de kex.
    Deel 2 - TLS-versie per Microsoft-dienst via .NET SslStream (Schannel).
    Deel 3 - Met -Capture: pktmon neemt de handshakes van deel 2 op, zet ze om naar pcapng en het script
             leest per verbinding de gekozen groep uit de ServerHello (key_share). Zo zie je per dienst
             of er echt PQC (bijv. X25519MLKEM768, 0x11ec) is gebruikt.

    Kleuren:  Groen = PQC bevestigd / TLS 1.3   Geel = klassiek of onbekend   Rood = TLS 1.2 of fout
.PARAMETER Capture
    Neem de verbindingen van deel 2 op met pktmon (vereist beheerdersrechten). Let op: bestaande
    pktmon-filters worden gewist.
.EXAMPLE
    .\Test-PQCConnections.ps1
    .\Test-PQCConnections.ps1 -Capture      (als administrator)
#>
param(
    [switch]$Capture
)

# --- Instellingen -------------------------------------------------------------------
$TraceTargets = @(
    'https://pq.cloudflareresearch.com/cdn-cgi/trace'
    'https://www.cloudflare.com/cdn-cgi/trace'
    'https://one.one.one.one/cdn-cgi/trace'
)

# Optioneel: tenantnaam voor SharePoint/OneDrive (bijv. 'contoso' -> contoso.sharepoint.com). Leeg = overslaan.
$TenantName = ''

$TlsTargets = [ordered]@{
    'Identiteit (Entra ID)' = @(
        'login.microsoftonline.com'
        'login.microsoft.com'
        'device.login.microsoftonline.com'
        'enterpriseregistration.windows.net'
        'autologon.microsoftazuread-sso.com'
        'aadcdn.msftauth.net'
        'graph.microsoft.com'
    )
    'Microsoft 365 apps' = @(
        'www.office.com'
        'm365.cloud.microsoft'
        'outlook.office.com'
        'outlook.office365.com'
        'outlook.cloud.microsoft'
        'teams.microsoft.com'
        'teams.cloud.microsoft'
        'config.office.com'
        'officeclient.microsoft.com'
        'officecdn.microsoft.com'
    )
    'Intune / beheer' = @(
        'manage.microsoft.com'
        'r.manage.microsoft.com'
        'enrollment.manage.microsoft.com'
        'portal.manage.microsoft.com'
        'intune.microsoft.com'
        'entra.microsoft.com'
        'admin.microsoft.com'
    )
    'Defender / SmartScreen' = @(
        'security.microsoft.com'
        'winatp-gw-weu.microsoft.com'
        'wdcp.microsoft.com'
        'nf.smartscreen.microsoft.com'
        'events.data.microsoft.com'
    )
    'Windows Update / Store' = @(
        'windowsupdate.microsoft.com'
        'update.microsoft.com'
        'fe3.delivery.mp.microsoft.com'
        'displaycatalog.mp.microsoft.com'
        'settings-win.data.microsoft.com'
        'go.microsoft.com'
    )
    'Windows 365 / AVD' = @(
        'windows365.microsoft.com'
        'windows.cloud.microsoft'
        'rdweb.wvd.microsoft.com'
        'client.wvd.microsoft.com'
        'rdbroker.wvd.microsoft.com'
    )
    'Azure' = @(
        'portal.azure.com'
        'management.azure.com'
    )
    'Edge / Copilot' = @(
        'edge.microsoft.com'
        'config.edge.skype.com'
        'copilot.microsoft.com'
        'www.bing.com'
    )
}
if ($TenantName) {
    $TlsTargets['SharePoint / OneDrive'] = @("$TenantName.sharepoint.com", "$TenantName-my.sharepoint.com")
}

$PqcGroups = @('x25519_mlkem768', 'secp256r1_mlkem768', 'secp384r1_mlkem1024', 'mlkem512', 'mlkem768', 'mlkem1024')

# IANA TLS Supported Groups
$GroupNames = @{
    0x0017 = 'secp256r1 (P-256)'; 0x0018 = 'secp384r1 (P-384)'; 0x0019 = 'secp521r1 (P-521)'
    0x001D = 'X25519';            0x001E = 'X448'
    0x0200 = 'MLKEM512';          0x0201 = 'MLKEM768';          0x0202 = 'MLKEM1024'
    0x11EB = 'SecP256r1MLKEM768'; 0x11EC = 'X25519MLKEM768';    0x11ED = 'SecP384r1MLKEM1024'
}
$PqcGroupIds = @(0x0200, 0x0201, 0x0202, 0x11EB, 0x11EC, 0x11ED)

# --- Hulpfuncties ---------------------------------------------------------------------
function Write-Row {
    param([string]$Label, [string]$Result, [ValidateSet('Green','Yellow','Red','Gray')][string]$Color)
    Write-Host ('  {0,-45} ' -f $Label) -NoNewline
    Write-Host $Result -ForegroundColor $Color
}

function Get-U16BE([byte[]]$b, [int]$o) { ([int]$b[$o] -shl 8) -bor [int]$b[$o + 1] }

# Leest een pcapng-bestand en geeft per lokale clientpoort de ServerHello-gegevens terug
function Get-ServerHellos {
    param([string]$Path)
    $result = @{}
    $b = [IO.File]::ReadAllBytes($Path)
    $o = 0; $links = @{}; $ifIdx = 0

    while ($o + 12 -le $b.Length) {
        $type = [BitConverter]::ToUInt32($b, $o)
        $len  = [BitConverter]::ToUInt32($b, $o + 4)
        if ($len -lt 12 -or $o + $len -gt $b.Length) { break }

        if ($type -eq 0x0A0D0D0A) { $ifIdx = 0 }                       # Section Header Block
        elseif ($type -eq 1) { $links[$ifIdx] = [BitConverter]::ToUInt16($b, $o + 8); $ifIdx++ }   # Interface Description
        elseif ($type -eq 6) {                                          # Enhanced Packet Block
            $ifId   = [BitConverter]::ToUInt32($b, $o + 8)
            $capLen = [BitConverter]::ToUInt32($b, $o + 20)
            $p      = $o + 28
            $end    = [Math]::Min($p + $capLen, $o + $len)
            $link   = $links[[int]$ifId]

            try {
                # Laag 2
                if ($link -eq 1) {
                    $eth = Get-U16BE $b ($p + 12); $p += 14
                    while ($eth -eq 0x8100 -or $eth -eq 0x88A8) { $eth = Get-U16BE $b ($p + 2); $p += 4 }
                } elseif ($link -in 101, 228, 229) {
                    $eth = if (($b[$p] -shr 4) -eq 4) { 0x0800 } else { 0x86DD }
                } else { $o += $len; continue }

                # Laag 3
                if ($eth -eq 0x0800) {
                    $ihl = ($b[$p] -band 0x0F) * 4; $proto = $b[$p + 9]; $p += $ihl
                } elseif ($eth -eq 0x86DD) {
                    $proto = $b[$p + 6]; $p += 40
                } else { $o += $len; continue }
                if ($proto -ne 6) { $o += $len; continue }

                # Laag 4 (TCP)
                $srcPort = Get-U16BE $b $p
                $dstPort = Get-U16BE $b ($p + 2)
                $p += (($b[$p + 12] -shr 4) * 4)

                # TLS ServerHello: record 0x16, handshake type 0x02
                if ($srcPort -eq 443 -and ($p + 50) -lt $end -and $b[$p] -eq 0x16 -and $b[$p + 5] -eq 0x02) {
                    $q = $p + 9 + 2 + 32                       # recordheader + hs-header + version + random
                    $q += 1 + $b[$q]                           # session id
                    $cipher = Get-U16BE $b $q; $q += 3         # cipher suite + compression
                    $group = $null; $ver = $null
                    if ($q + 2 -le $end) {
                        $extEnd = [Math]::Min($q + 2 + (Get-U16BE $b $q), $end); $q += 2
                        while ($q + 4 -le $extEnd) {
                            $et = Get-U16BE $b $q; $el = Get-U16BE $b ($q + 2); $q += 4
                            if ($et -eq 0x002B -and $el -ge 2) { $ver = Get-U16BE $b $q }
                            if ($et -eq 0x0033 -and $el -ge 2) { $group = Get-U16BE $b $q }
                            $q += $el
                        }
                    }
                    # Laatste ServerHello wint (na een HelloRetryRequest volgt de echte ServerHello)
                    $result[[int]$dstPort] = [pscustomobject]@{ Group = $group; Version = $ver; Cipher = $cipher }
                }
            } catch { }
        }
        $o += $len
    }
    $result
}

# --- Deel 0: voorwaarden ------------------------------------------------------------
Write-Host "`n=== Deel 0 - Voorwaarden ===" -ForegroundColor Cyan

$cv    = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$build = [int]$cv.CurrentBuild; $ubr = [int]$cv.UBR
$supported = (($build -ge 26200 -and $build -lt 28000) -and $ubr -ge 8524) -or ($build -eq 28000 -and $ubr -ge 2173) -or ($build -gt 28000)
Write-Row "Windows build" "$build.$ubr" $(if ($supported) { 'Green' } else { 'Red' })

# Lijst uit het register (Get-TlsEccCurve geeft één array-object terug; als string wordt dat één regel)
$localKey  = 'HKLM:\SYSTEM\CurrentControlSet\Control\Cryptography\Configuration\Local\SSL\00010002'
$policyKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Cryptography\Configuration\SSL\00010002'
$policyVal = (Get-ItemProperty -Path $policyKey -Name EccCurves -ErrorAction SilentlyContinue).EccCurves
$localVal  = (Get-ItemProperty -Path $localKey  -Name EccCurves -ErrorAction SilentlyContinue).EccCurves

if ($policyVal) {
    $groups = @($policyVal | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    Write-Row "Bron groepenlijst" "Policy (GPO/CSP) - heeft voorrang" 'Yellow'
} elseif ($localVal) {
    $groups = @($localVal | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    Write-Row "Bron groepenlijst" "Lokaal (EccCurves)" 'Green'
} else {
    $groups = @('curve25519', 'NistP256', 'NistP384')
    Write-Row "Bron groepenlijst" "Windows-standaard (geen eigen lijst)" 'Yellow'
}

$firstIsPqc = $groups.Count -gt 0 -and ($PqcGroups -contains $groups[0].ToLower())
$hasPqc     = @($groups | Where-Object { $PqcGroups -contains $_.ToLower() }).Count -gt 0
$invalid    = @($groups | Where-Object { $_ -match '[\s;,]' })

Write-Row "TLS-groepen (volgorde)" ($groups -join ', ') $(if ($firstIsPqc -and -not $invalid) { 'Green' } elseif ($hasPqc) { 'Yellow' } else { 'Red' })
if ($invalid) { Write-Row "Ongeldige regel in lijst" ($invalid -join ' | ') 'Red' }
if (-not $hasPqc) { Write-Host "  -> Geen PQC-groepen actief. Verwacht hieronder geen MLKEM." -ForegroundColor Yellow }
elseif (-not $firstIsPqc) { Write-Host "  -> PQC staat niet op positie 0; Schannel kiest mogelijk klassiek." -ForegroundColor Yellow }

# --- Deel 1: PQC bevestigd via Cloudflare trace ---------------------------------------
Write-Host "`n=== Deel 1 - PQC bevestigd (Cloudflare meldt de onderhandelde kex) ===" -ForegroundColor Cyan

$curl = Join-Path $env:SystemRoot 'System32\curl.exe'
foreach ($url in $TraceTargets) {
    $label = ([uri]$url).Host
    try {
        $out = & $curl -s --max-time 10 "$url`?r=$(Get-Random)" 2>$null
        $tls = ($out | Where-Object { $_ -like 'tls=*' }) -replace '^tls=', ''
        $kex = ($out | Where-Object { $_ -like 'kex=*' }) -replace '^kex=', ''

        if (-not $tls)                { Write-Row $label "FOUT - geen antwoord (netwerk/proxy/TLS-fout)" 'Red' }
        elseif ($kex -match 'MLKEM')  { Write-Row $label "PQC  - $tls, kex=$kex" 'Green' }
        elseif ($tls -eq 'TLSv1.3')   { Write-Row $label "Klassiek - $tls, kex=$(if ($kex) { $kex } else { 'onbekend' })" 'Yellow' }
        else                          { Write-Row $label "Geen PQC mogelijk - $tls, kex=$(if ($kex) { $kex } else { 'onbekend' })" 'Red' }
    } catch {
        Write-Row $label "FOUT - $($_.Exception.Message)" 'Red'
    }
}

# --- Deel 2: TLS-versie per dienst (optioneel met pktmon-opname) -----------------------
$captureOn = $false
if ($Capture) {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        Write-Host "`n-Capture vereist beheerdersrechten; deel 2 draait zonder opname." -ForegroundColor Yellow
    } else {
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $etl   = Join-Path $env:TEMP "PQC-$stamp.etl"
        $pcap  = Join-Path $env:TEMP "PQC-$stamp.pcapng"
        pktmon stop          2>$null | Out-Null
        pktmon filter remove 2>$null | Out-Null
        pktmon filter add PQC-TLS -t TCP -p 443 | Out-Null
        pktmon start --capture --pkt-size 0 --file-name $etl | Out-Null
        if ($LASTEXITCODE -eq 0) { $captureOn = $true } else { Write-Host "pktmon kon niet starten; deel 2 draait zonder opname." -ForegroundColor Yellow }
    }
}

Write-Host "`n=== Deel 2 - Microsoft-diensten (TLS-versie via Schannel$(if ($captureOn) { ', pktmon neemt op' })) ===" -ForegroundColor Cyan

$conns = New-Object System.Collections.Generic.List[object]
$count = @{ Tls13 = 0; Tls12 = 0; Fout = 0 }

try {
    foreach ($category in $TlsTargets.Keys) {
        Write-Host "  -- $category" -ForegroundColor DarkCyan
        foreach ($h in $TlsTargets[$category]) {
            $tcp = $null; $ssl = $null
            try {
                $tcp = New-Object Net.Sockets.TcpClient
                $iar = $tcp.BeginConnect($h, 443, $null, $null)
                if (-not $iar.AsyncWaitHandle.WaitOne(5000)) { throw "time-out bij verbinden" }
                $tcp.EndConnect($iar)
                $localPort = $tcp.Client.LocalEndPoint.Port

                $ssl = New-Object Net.Security.SslStream($tcp.GetStream(), $false)
                $ssl.ReadTimeout = 5000; $ssl.WriteTimeout = 5000
                $ssl.AuthenticateAsClient($h, $null, [Security.Authentication.SslProtocols]::None, $false)   # None = OS-standaard

                $proto = "$($ssl.SslProtocol)"
                $is13  = ($proto -eq 'Tls13' -or $proto -eq '12288')   # 12288 = Tls13 op oudere .NET Framework-builds
                $conns.Add([pscustomobject]@{ Category = $category; Host = $h; LocalPort = $localPort; Tls = $(if ($is13) { 'TLS 1.3' } else { $proto }) })

                if ($is13) { Write-Row $h "TLS 1.3 - PQC mogelijk (afhankelijk van server)" 'Green'; $count.Tls13++ }
                else       { Write-Row $h "$proto - geen PQC mogelijk" 'Red'; $count.Tls12++ }
            } catch {
                $msg = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
                Write-Row $h "FOUT - $msg" 'Red'
                $count.Fout++
            } finally {
                if ($ssl) { $ssl.Dispose() }
                if ($tcp) { $tcp.Dispose() }
            }
        }
    }
}
finally {
    if ($captureOn) {
        Start-Sleep -Seconds 2
        pktmon stop | Out-Null
        pktmon filter remove 2>$null | Out-Null
    }
}

Write-Host ("`n  Totaal deel 2: {0} x TLS 1.3, {1} x TLS 1.2, {2} x fout" -f $count.Tls13, $count.Tls12, $count.Fout) -ForegroundColor Cyan

# --- Deel 3: gekozen groep per dienst uit de opname ------------------------------------
if ($captureOn) {
    Write-Host "`n=== Deel 3 - Gekozen TLS-groep per dienst (uit ServerHello, pktmon) ===" -ForegroundColor Cyan

    pktmon etl2pcap $etl --out $pcap | Out-Null
    if (-not (Test-Path $pcap)) {
        Write-Host "  Omzetten naar pcapng mislukt. ETL-bestand: $etl" -ForegroundColor Red
    } else {
        $hellos = Get-ServerHellos -Path $pcap
        $stats  = @{ Pqc = 0; Klassiek = 0; Tls12 = 0; Onbekend = 0 }
        $lastCat = ''

        foreach ($c in $conns) {
            if ($c.Category -ne $lastCat) { Write-Host "  -- $($c.Category)" -ForegroundColor DarkCyan; $lastCat = $c.Category }
            $sh = $hellos[[int]$c.LocalPort]

            if (-not $sh) {
                Write-Row $c.Host "Geen handshake gezien (mogelijk via GSA-tunnel of proxy)" 'Gray'; $stats.Onbekend++
            } elseif ($null -eq $sh.Group) {
                Write-Row $c.Host "$($c.Tls) - geen key_share (TLS 1.2), klassiek" 'Red'; $stats.Tls12++
            } else {
                $name = if ($GroupNames.ContainsKey([int]$sh.Group)) { $GroupNames[[int]$sh.Group] } else { 'onbekend' }
                $hex  = '0x{0:x4}' -f [int]$sh.Group
                if ($PqcGroupIds -contains [int]$sh.Group) { Write-Row $c.Host "PQC  - $name ($hex)" 'Green'; $stats.Pqc++ }
                else                                       { Write-Row $c.Host "Klassiek - $name ($hex)" 'Yellow'; $stats.Klassiek++ }
            }
        }

        Write-Host ("`n  Totaal deel 3: {0} x PQC, {1} x klassiek (TLS 1.3), {2} x TLS 1.2, {3} x niet gezien" -f $stats.Pqc, $stats.Klassiek, $stats.Tls12, $stats.Onbekend) -ForegroundColor Cyan
        Write-Host "  Opname (voor Wireshark): $pcap" -ForegroundColor Gray
        Remove-Item $etl -ErrorAction SilentlyContinue
    }
}

Write-Host "`nLegenda: " -NoNewline
Write-Host "groen = PQC bevestigd / TLS 1.3  " -ForegroundColor Green -NoNewline
Write-Host "geel = klassiek of onbekend  " -ForegroundColor Yellow -NoNewline
Write-Host "rood = TLS 1.2 of fout" -ForegroundColor Red
if (-not $captureOn) {
    Write-Host "Tip: draai als administrator met -Capture om per dienst de gekozen groep te zien (pktmon).`n" -ForegroundColor Gray
} else { Write-Host "" }
