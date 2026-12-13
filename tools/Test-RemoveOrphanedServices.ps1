# Runs Remove-OrphanedServices.ps1 against a fake host layout with Docker, NGINX, wacs and the
# GitHub API replaced. Run with: pwsh ./tools/Test-RemoveOrphanedServices.ps1
$ErrorActionPreference = 'Stop'
$tool = Join-Path $PSScriptRoot 'Remove-OrphanedServices.ps1'

function Assert-True($condition, $message) { if (-not $condition) { throw "FAILED: $message" } ; Write-Host "ok - $message" }

function New-Host {
    $root = Join-Path ([IO.Path]::GetTempPath()) ("orphans-" + [guid]::NewGuid().ToString('N'))
    $d = @{
        Root = $root; Nginx = "$root/nginx"; Cert = "$root/certs"; Renewals = "$root/renewals"
        Work = "$root/work"; Archive = "$root/archive"
    }
    foreach ($p in "$($d.Nginx)/conf/http", "$($d.Nginx)/conf/stream", "$($d.Cert)/certs", "$($d.Cert)/.well-known/dead",
                   "$($d.Cert)/.well-known/live", "$($d.Renewals)/acme", "$($d.Work)/dead-by-vincent", "$($d.Work)/live-by-vincent", "$($d.Work)/repos") {
        New-Item -ItemType Directory -Force -Path $p | Out-Null
    }
    foreach ($f in 'live.by.vincent.mahn.ke.conf', 'dead.by.vincent.mahn.ke.conf', 'flaky.by.vincent.mahn.ke.conf', 'empty.conf',
                   'dead.by.vincent.mahn.ke.conf.disabled-20261006') { Set-Content "$($d.Nginx)/conf/http/$f" 'server {}' }
    Set-Content "$($d.Nginx)/conf/stream/api.rustdesk.by.vincent.mahn.ke.conf" 'server {}'
    foreach ($f in 'dead.by.vincent.mahn.ke-crt.pem', 'dead.by.vincent.mahn.ke-key.pem', 'live.by.vincent.mahn.ke-crt.pem') { Set-Content "$($d.Cert)/certs/$f" 'pem' }
    @{ id = 'deadId'; cn = 'dead.by.vincent.mahn.ke' }, @{ id = 'liveId'; cn = 'live.by.vincent.mahn.ke' }, @{ id = 'otherId'; cn = 'example.org' } | ForEach-Object {
        @{ TargetPluginOptions = @{ CommonName = $_.cn } } | ConvertTo-Json | Set-Content "$($d.Renewals)/acme/$($_.id).renewal.json"
    }
    $d
}

$global:orphanCalls = [System.Collections.Generic.List[string]]::new()
$global:orphanNginxTestExit = 0
function Invoke-Docker {
    $a = @($args); $global:LASTEXITCODE = 0
    if ($a[0] -eq 'ps') {
        return @('dead-app-1|C:\actions\_work\dead-by-vincent\dead-by-vincent\src', 'live-app-1|C:\actions\_work\live-by-vincent\live-by-vincent\src', 'manual-1|')
    }
    $global:orphanCalls.Add("docker $($a -join ' ')")
}
function Invoke-Nginx { $a = @($args); $global:orphanCalls.Add("nginx $($a -join ' ')"); $global:LASTEXITCODE = $(if ($a[0] -eq '-t') { $global:orphanNginxTestExit } else { 0 }) }
function Invoke-Wacs { $a = @($args); $global:orphanCalls.Add("wacs $($a -join ' ')"); $global:LASTEXITCODE = 0 }

$states = @{ 'repos' = 'exists'; 'live-by-vincent' = 'exists'; 'api-rustdesk-by-vincent' = 'exists'; 'dead-by-vincent' = 'missing'; 'flaky-by-vincent' = 'unknown' }
$getState = { param($name) if ($states.ContainsKey($name)) { $states[$name] } else { 'unknown' } }
function Invoke-Tool($d, [switch]$Apply, [int]$MaxServices = 5, $State = $getState) {
    & $tool -NginxHome $d.Nginx -CertHome $d.Cert -AcmeHome $d.Root -RenewalRoot $d.Renewals -WorkRoot $d.Work `
        -ArchiveRoot $d.Archive -MaxServices $MaxServices -GetRepositoryState $State -Apply:$Apply 6>$null
}

# 1. Report only: nothing changes
$h = New-Host; $global:orphanCalls.Clear()
Invoke-Tool $h
Assert-True (Test-Path "$($h.Nginx)/conf/http/dead.by.vincent.mahn.ke.conf") 'report only keeps the orphaned vhost'
Assert-True ($global:orphanCalls.Count -eq 0) 'report only calls no docker, nginx or wacs command'

# 2. Apply: the orphaned service's items go, everything else stays
$h = New-Host; $global:orphanCalls.Clear()
Invoke-Tool $h -Apply
$archive = Get-ChildItem $h.Archive -Directory | Select-Object -First 1
$a = Join-Path $archive.FullName 'dead-by-vincent'
Assert-True (-not (Test-Path "$($h.Nginx)/conf/http/dead.by.vincent.mahn.ke.conf")) 'orphaned vhost removed'
Assert-True (Test-Path "$a/dead.by.vincent.mahn.ke.conf") 'orphaned vhost archived'
Assert-True (Test-Path "$($h.Nginx)/conf/http/live.by.vincent.mahn.ke.conf") 'live vhost kept'
Assert-True (Test-Path "$($h.Nginx)/conf/stream/api.rustdesk.by.vincent.mahn.ke.conf") 'dotted live stream vhost kept'
Assert-True (Test-Path "$($h.Nginx)/conf/http/flaky.by.vincent.mahn.ke.conf") 'vhost kept when the API gives no clear answer'
Assert-True ((Test-Path "$($h.Nginx)/conf/http/empty.conf") -and (Test-Path "$($h.Nginx)/conf/http/dead.by.vincent.mahn.ke.conf.disabled-20261006")) 'non-service files untouched'
Assert-True ((Test-Path "$a/dead.by.vincent.mahn.ke-crt.pem") -and (Test-Path "$a/dead.by.vincent.mahn.ke-key.pem") -and (Test-Path "$($h.Cert)/certs/live.by.vincent.mahn.ke-crt.pem")) 'only the orphaned PEM files archived'
Assert-True ((Test-Path "$a/dead") -and (Test-Path "$($h.Cert)/.well-known/live")) 'only the orphaned validation folder archived'
Assert-True ((Test-Path "$a/dead-by-vincent") -and (Test-Path "$($h.Work)/live-by-vincent") -and (Test-Path "$($h.Work)/repos")) 'only the orphaned runner checkout archived'
Assert-True (Test-Path "$a/deadId.renewal.json") 'orphaned renewal archived'
Assert-True (($global:orphanCalls -contains 'wacs --cancel --id deadId') -and -not ($global:orphanCalls -match 'liveId|otherId')) 'only the orphaned renewal cancelled'
Assert-True (($global:orphanCalls -contains 'docker rm -f dead-app-1') -and -not ($global:orphanCalls -match 'live-app-1|manual-1')) 'only the orphaned container removed'
Assert-True (($global:orphanCalls -contains 'nginx -t') -and ($global:orphanCalls -contains 'nginx -s reload')) 'nginx tested and reloaded'
Assert-True (-not ($global:orphanCalls -match 'volume')) 'no volume touched'

# 3. nginx -t fails: vhosts go back, the run fails
$h = New-Host; $global:orphanCalls.Clear(); $global:orphanNginxTestExit = 1
$failed = $false; try { Invoke-Tool $h -Apply } catch { $failed = $_.Exception.Message -like '*moved back*' }
$global:orphanNginxTestExit = 0
Assert-True $failed 'failing nginx -t fails the run'
Assert-True (Test-Path "$($h.Nginx)/conf/http/dead.by.vincent.mahn.ke.conf") 'vhost moved back after failing nginx -t'
Assert-True (-not ($global:orphanCalls -contains 'nginx -s reload')) 'no reload after failing nginx -t'

# 4. Too many orphans: refuse before changing anything
$h = New-Host; $global:orphanCalls.Clear()
$failed = $false; try { Invoke-Tool $h -Apply -MaxServices 0 } catch { $failed = $_.Exception.Message -like '*refusing*' }
Assert-True $failed 'more orphans than -MaxServices refuses'
Assert-True ((Test-Path "$($h.Nginx)/conf/http/dead.by.vincent.mahn.ke.conf") -and $global:orphanCalls.Count -eq 0) 'nothing changed after refusing'

# 5. The token can't see mahn-ke/repos: refuse
$h = New-Host; $global:orphanCalls.Clear()
$failed = $false; try { Invoke-Tool $h -Apply -State { param($n) 'missing' } } catch { $failed = $_.Exception.Message -like '*Cannot see*' }
Assert-True $failed 'a token that cannot see mahn-ke/repos refuses'
Assert-True (Test-Path "$($h.Nginx)/conf/http/dead.by.vincent.mahn.ke.conf") 'nothing changed with a blind token'

Write-Host 'All Remove-OrphanedServices tests passed'
