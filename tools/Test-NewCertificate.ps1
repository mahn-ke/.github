# Runs New-Certificate.ps1 against a fake wacs.exe and self-signed certificates.
# Run on Linux or macOS with: pwsh ./tools/Test-NewCertificate.ps1
$ErrorActionPreference = 'Stop'
$tool = Join-Path $PSScriptRoot 'New-Certificate.ps1'
$hostName = 'some.app.by.vincent.mahn.ke'

function Assert-True($condition, $message) { if (-not $condition) { throw "FAILED: $message" } ; Write-Host "ok - $message" }

function Invoke-Tool([int]$WacsExit, $DaysLeft, [string]$Subject = $hostName, [switch]$OtherKey) {
    $root = Join-Path ([IO.Path]::GetTempPath()) ("cert-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path "$root/certs" | Out-Null
    Set-Content "$root/wacs.exe" "#!/bin/sh`nexit $WacsExit"
    chmod +x "$root/wacs.exe"
    if ($null -ne $DaysLeft) {
        $key = [Security.Cryptography.RSA]::Create(2048)
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new("CN=$Subject", $key, 'SHA256', [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $names = [Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
        $names.AddDnsName($Subject)
        $request.CertificateExtensions.Add($names.Build())
        $certificate = $request.CreateSelfSigned([DateTimeOffset]::Now.AddDays(-90), [DateTimeOffset]::Now.AddDays($DaysLeft))
        if ($OtherKey) { $key = [Security.Cryptography.RSA]::Create(2048) }
        Set-Content "$root/certs/$hostName-chain.pem" $certificate.ExportCertificatePem()
        Set-Content "$root/certs/$hostName-key.pem" $key.ExportPkcs8PrivateKeyPem()
    }
    $env:GITHUB_REPOSITORY = 'mahn-ke/some-app-by-vincent'; $env:CERT_HOME = $root; $env:ACME_HOME = $root
    $output = (& pwsh -NoProfile -File $tool 2>&1 | Out-String)
    $exitCode = $LASTEXITCODE
    Remove-Item -Recurse -Force $root
    @{ Exit = $exitCode; Output = $output }
}

$r = Invoke-Tool -WacsExit 0
Assert-True ($r.Exit -eq 0 -and $r.Output -notmatch '::warning::') 'a successful renewal passes without a warning'
$r = Invoke-Tool -WacsExit 1 -DaysLeft 60
Assert-True ($r.Exit -eq 0 -and $r.Output -match '(?m)^::warning::') 'a failed renewal keeps a valid certificate and warns'
Assert-True ((Invoke-Tool -WacsExit 1).Exit -ne 0) 'a failed renewal without a certificate fails'
Assert-True ((Invoke-Tool -WacsExit 1 -DaysLeft 5).Exit -ne 0) 'a failed renewal with a certificate about to expire fails'
Assert-True ((Invoke-Tool -WacsExit 1 -DaysLeft -1).Exit -ne 0) 'a failed renewal with an expired certificate fails'
Assert-True ((Invoke-Tool -WacsExit 1 -DaysLeft 60 -Subject 'other.by.vincent.mahn.ke').Exit -ne 0) 'a certificate for another host is not accepted'
Assert-True ((Invoke-Tool -WacsExit 1 -DaysLeft 60 -OtherKey).Exit -ne 0) 'a certificate without its private key is not accepted'
