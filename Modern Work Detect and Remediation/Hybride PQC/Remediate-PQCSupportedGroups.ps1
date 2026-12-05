<#
.SYNOPSIS
    Remediatie: zet de hybride post-quantum TLS-groepen (ML-KEM) in Schannel, met klassieke terugval.
.DESCRIPTION
    Schrijft EccCurves (REG_MULTI_SZ, een naam per regel) naar:
      HKLM\SYSTEM\CurrentControlSet\Control\Cryptography\Configuration\Local\SSL\00010002
    Daarna wordt teruggelezen en gecontroleerd.

    Ondersteund vanaf Windows 11 25H2 (build 26200.8524+), inclusief 26H2 (26300) en 26H1 (28000.2173+).
    Veiligheid: op een niet-ondersteunde build (o.a. 24H2 en ouder) schrijft het
    script NIETS en geeft het een fout (exit 1). Onbekende groepsnamen kunnen Schannel na een herstart
    onbruikbaar maken (geen TLS meer, ook niet naar Intune).

    Werkt na een herstart. Dit script herstart niet zelf.
    Terugdraaien naar Windows-standaard (EccCurves bestaat standaard al met deze drie waarden):
      New-ItemProperty -Path <LocalPath> -Name EccCurves -PropertyType MultiString -Value 'curve25519','NistP256','NistP384' -Force
      + herstart.
    Uitvoeren als SYSTEM, 64-bit PowerShell.
#>

$Desired = @(
    'x25519_mlkem768'
    'secp256r1_mlkem768'
    'secp384r1_mlkem1024'
    'curve25519'
    'NistP256'
    'NistP384'
)

$LocalPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Cryptography\Configuration\Local\SSL\00010002'

try {
    # Veiligheidscheck: ondersteunt deze build ML-KEM?
    $cv    = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $build = [int]$cv.CurrentBuild
    $ubr   = [int]$cv.UBR
    # Ondersteund vanaf Windows 11 25H2:
    #   25H2 (26200), 26H2 (26300) en verder op dezelfde basis: vanaf UBR .8524 (KB5089573)
    #   26H1 (28000): vanaf .2173 (KB5095091). Nieuwere builds daarboven: altijd.
    #   24H2 (26100) en ouder: niet ondersteund.
    $supported = (($build -ge 26200 -and $build -lt 28000) -and $ubr -ge 8524) -or
                 ($build -eq 28000 -and $ubr -ge 2173) -or
                 ($build -gt 28000)
    if (-not $supported) {
        Write-Output "Niet toegepast - build $build.$ubr wordt niet ondersteund (minimaal Windows 11 25H2, build 26200.8524 / KB5089573)."
        exit 1
    }

    # Schrijven
    if (-not (Test-Path -Path $LocalPath)) { New-Item -Path $LocalPath -Force | Out-Null }
    New-ItemProperty -Path $LocalPath -Name EccCurves -PropertyType MultiString -Value ([string[]]$Desired) -Force | Out-Null

    # Teruglezen en controleren
    $after = @((Get-ItemProperty -Path $LocalPath -Name EccCurves).EccCurves)
    if (($after -join ',') -ne ($Desired -join ',')) {
        Write-Output "Controle mislukt - gelezen: $($after -join ',')"
        exit 1
    }

    Write-Output "Toegepast - Build $build.$ubr | $($after -join ',') | Herstart vereist"
    exit 0
}
catch {
    Write-Output "Fout bij remediatie: $($_.Exception.Message)"
    exit 1
}
