<#
Finds what hetzner2 still serves or runs for services whose repository no longer exists, and with
-Apply archives or removes it.

Removing a service from mahn-ke/repos (infrastructure/services.tf) deletes its GitHub repository,
but nothing cleaned up the host: NGINX vhosts kept proxying, simple-acme kept failing to renew,
containers kept running. This collects every service-shaped item on the host, derives the
repository the deploy tooling created it for (Deploy.ps1 and New-Certificate.ps1: repository
"<a>-<b>-by-vincent" serves "<a>.<b>.by.vincent.mahn.ke"), and treats it as orphaned only if the
GitHub API answers 404 for that repository. Any other answer (403, timeout) keeps the item.

With -Apply, for each orphaned service:
- NGINX vhosts (conf\http, conf\stream) move to the archive. NGINX reloads only if `nginx -t`
  passes; otherwise they move back and the run fails.
- simple-acme renewals are copied to the archive and cancelled.
- PEM files, the ACME validation folder and the runner's checkout move to the archive.
- Its containers are removed. Volumes stay: storage-management's prune workflow deletes unused
  volumes only after approval.
Without -Apply it only reports. The summary also goes to GITHUB_STEP_SUMMARY when set.
#>
[CmdletBinding()]
param(
    [string]$NginxHome = $env:NGINX_HOME,
    [string]$CertHome = $env:CERT_HOME,
    [string]$AcmeHome = $env:ACME_HOME,
    [string]$RenewalRoot = 'C:\ProgramData\simple-acme',
    # The runner's _work folder: GITHUB_WORKSPACE is <_work>\<repository>\<repository>
    [string]$WorkRoot = $(if ($env:GITHUB_WORKSPACE) { Split-Path (Split-Path $env:GITHUB_WORKSPACE -Parent) -Parent }),
    [string]$ArchiveRoot = 'C:\decommissioned',
    [string]$Owner = 'mahn-ke',
    # More orphans than this in one run points at a broken token or API, not a cleanup
    [int]$MaxServices = 5,
    [switch]$Apply,
    # Returns 'exists', 'missing' (404) or 'unknown' for a repository name; replaceable for tests
    [scriptblock]$GetRepositoryState
)
$ErrorActionPreference = 'Stop'
$domain = 'by.vincent.mahn.ke'
$prefixPattern = '(?<p>[a-z0-9-]+(?:\.[a-z0-9-]+)*)\.' + [regex]::Escape($domain)

if (-not $GetRepositoryState) {
    $GetRepositoryState = {
        param($name)
        $headers = @{ Authorization = "Bearer $env:GITHUB_PAT"; Accept = 'application/vnd.github+json'; 'User-Agent' = 'remove-orphaned-services' }
        try {
            Invoke-RestMethod -Uri "https://api.github.com/repos/$Owner/$name" -Headers $headers -TimeoutSec 30 | Out-Null
            'exists'
        } catch {
            if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) { 'missing' } else { 'unknown' }
        }
    }
}

# The host's commands; tests define their own before running this script
if (-not (Get-Command Invoke-Docker -ErrorAction SilentlyContinue)) {
    function Invoke-Docker { & docker @args }
}
if (-not (Get-Command Invoke-Nginx -ErrorAction SilentlyContinue)) {
    function Invoke-Nginx { Push-Location $NginxHome; try { & (Join-Path $NginxHome 'nginx.exe') @args 2>&1 } finally { Pop-Location } }
}
if (-not (Get-Command Invoke-Wacs -ErrorAction SilentlyContinue)) {
    function Invoke-Wacs { Push-Location $AcmeHome; try { & (Join-Path $AcmeHome 'wacs.exe') @args 2>&1 } finally { Pop-Location } }
}

function ConvertTo-RepositoryName([string]$prefix) { ($prefix -replace '\.', '-') + '-by-vincent' }

$found = @{}
function Add-Found([string]$repository, [string]$kind, [string]$path, [string]$extra) {
    if (-not $found.ContainsKey($repository)) { $found[$repository] = [System.Collections.Generic.List[object]]::new() }
    $found[$repository].Add([pscustomobject]@{ Kind = $kind; Path = $path; Extra = $extra })
}

# NGINX vhosts, named <prefix>.by.vincent.mahn.ke.conf; other files (empty.conf, *.disabled-*) don't match
if ($NginxHome) {
    foreach ($dir in 'http', 'stream') {
        $path = Join-Path (Join-Path $NginxHome 'conf') $dir
        if (-not (Test-Path $path)) { continue }
        foreach ($file in Get-ChildItem $path -File) {
            if ($file.Name -match "^$prefixPattern\.conf$") { Add-Found (ConvertTo-RepositoryName $Matches.p) 'NGINX vhost' $file.FullName }
        }
    }
}
# simple-acme renewals for <prefix>.by.vincent.mahn.ke
if ($RenewalRoot -and (Test-Path $RenewalRoot)) {
    foreach ($file in Get-ChildItem $RenewalRoot -Recurse -File -Filter '*.renewal.json') {
        $commonName = "$((Get-Content $file.FullName -Raw | ConvertFrom-Json).TargetPluginOptions.CommonName)"
        if ($commonName -match "^$prefixPattern$") {
            Add-Found (ConvertTo-RepositoryName $Matches.p) 'Certificate renewal' $file.FullName ($file.Name -replace '\.renewal\.json$', '')
        }
    }
}
# PEM files and ACME validation folders
if ($CertHome) {
    $certs = Join-Path $CertHome 'certs'
    if (Test-Path $certs) {
        foreach ($file in Get-ChildItem $certs -File) {
            if ($file.Name -match "^$prefixPattern-[a-z-]+\.pem$") { Add-Found (ConvertTo-RepositoryName $Matches.p) 'Certificate file' $file.FullName }
        }
    }
    $wellKnown = Join-Path $CertHome '.well-known'
    if (Test-Path $wellKnown) {
        foreach ($dir in Get-ChildItem $wellKnown -Directory) {
            if ($dir.Name -match '^[a-z0-9-]+(?:\.[a-z0-9-]+)*$') { Add-Found (ConvertTo-RepositoryName $dir.Name) 'ACME validation folder' $dir.FullName }
        }
    }
}
# The runner's checkouts of service repositories
if ($WorkRoot -and (Test-Path $WorkRoot)) {
    foreach ($dir in Get-ChildItem $WorkRoot -Directory -Filter '*-by-vincent') { Add-Found $dir.Name 'Runner checkout' $dir.FullName }
}
# Containers deployed from such a checkout
foreach ($line in @(Invoke-Docker ps -a --format '{{.Names}}|{{.Label "com.docker.compose.project.working_dir"}}')) {
    $name, $workingDir = "$line" -split '\|', 2
    if ($workingDir -match '[\\/]_work[\\/](?<r>[^\\/]+-by-vincent)[\\/]') { Add-Found $Matches.r 'Container' $name $name }
}

if ((& $GetRepositoryState 'repos') -ne 'exists') {
    throw "Cannot see $Owner/repos with the given token; refusing to decide what is orphaned"
}
$state = @{}
foreach ($repository in $found.Keys) { $state[$repository] = & $GetRepositoryState $repository }
$orphans = @($found.Keys | Where-Object { $state[$_] -eq 'missing' } | Sort-Object)
$unknown = @($found.Keys | Where-Object { $state[$_] -eq 'unknown' } | Sort-Object)

$summary = [System.Collections.Generic.List[string]]::new()
$summary.Add("## Leftovers of removed services on $env:COMPUTERNAME$(if (-not $Apply) { ' (report only)' })")
if (-not $orphans) { $summary.Add('Nothing found: every service-shaped item belongs to an existing repository.') }
foreach ($repository in $orphans) {
    $summary.Add("- **$repository** (repository deleted): " + (($found[$repository] | Group-Object Kind | ForEach-Object { "$($_.Count) $($_.Name)" }) -join ', '))
}
foreach ($repository in $unknown) { $summary.Add("- ${repository}: kept, the API didn't confirm the repository is gone") }
$text = $summary -join "`n"
Write-Host $text
if ($env:GITHUB_STEP_SUMMARY) { Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value $text }

if ($orphans.Count -gt $MaxServices) {
    throw "$($orphans.Count) services look orphaned, more than -MaxServices $MaxServices; refusing. Check the token, or rerun with a higher -MaxServices if this is right."
}
if (-not $Apply -or -not $orphans) { return }

$archiveDay = Join-Path $ArchiveRoot (Get-Date -Format 'yyyy-MM-dd')
$movedVhosts = [System.Collections.Generic.List[object]]::new()
foreach ($repository in $orphans) {
    $archive = Join-Path $archiveDay $repository
    New-Item -ItemType Directory -Force -Path $archive | Out-Null
    foreach ($item in $found[$repository]) {
        switch ($item.Kind) {
            'NGINX vhost' {
                $target = Join-Path $archive (Split-Path $item.Path -Leaf)
                Move-Item -Path $item.Path -Destination $target
                $movedVhosts.Add([pscustomobject]@{ From = $item.Path; To = $target })
            }
            'Certificate renewal' {
                Copy-Item -Path $item.Path -Destination $archive
                $output = Invoke-Wacs --cancel --id $item.Extra
                if ($LASTEXITCODE -ne 0) { Write-Warning "Cancelling renewal $($item.Extra) failed: $output" }
            }
            'Container' {
                $output = Invoke-Docker rm -f $item.Extra
                if ($LASTEXITCODE -ne 0) { Write-Warning "Removing container $($item.Extra) failed: $output" }
            }
            default { Move-Item -Path $item.Path -Destination $archive }
        }
        Write-Host "${repository}: $($item.Kind) $($item.Path) handled"
    }
}
if ($movedVhosts.Count) {
    $test = Invoke-Nginx -t | Out-String
    if ($LASTEXITCODE -ne 0) {
        foreach ($vhost in $movedVhosts) { Move-Item -Path $vhost.To -Destination $vhost.From }
        throw "nginx -t failed without the removed vhosts, so they were moved back:`n$test"
    }
    $output = Invoke-Nginx -s reload | Out-String
    if ($LASTEXITCODE -ne 0) { throw "nginx -s reload failed: $output" }
}
Write-Host "Archived to $archiveDay"
