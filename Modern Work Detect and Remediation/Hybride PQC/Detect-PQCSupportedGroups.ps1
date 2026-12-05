# Detect-PQCSupportedGroups.ps1
# Intune Remediation - DETECTIESCRIPT
# Controleert of Schannel de hybride PQC TLS-groepen in de juiste volgorde heeft.
# Exit 0 = compliant (niets doen), Exit 1 = non-compliant (remediation starten).
# Instellingen in Intune: logged-on credentials = No, 64-bit PowerShell = Yes.

$Desired = 'x25519_mlkem768,secp256r1_mlkem768,secp384r1_mlkem1024,curve25519,NistP256,NistP384'
$Path    = 'HKLM:\SYSTEM\CurrentControlSet\Control\Cryptography\Configuration\Local\SSL\00010002'

try {
    $value   = (Get-ItemProperty -Path $Path -Name EccCurves -ErrorAction Stop).EccCurves
    $current = (@($value) | ForEach-Object { $_.Trim() }) -join ','
}
catch {
    $current = ''
}

if ($current -eq $Desired) {
    Write-Output "Compliant: $current"
    exit 0
}
else {
    Write-Output "Non-compliant: '$current'"
    exit 1
}
