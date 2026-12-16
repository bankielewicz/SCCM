function Get-TriageEndpointFields {
    'SqlHost','SqlInstance','Port','Database','SiteCode','MultiSubnet','Timeout','LogLevel','TestOdbc'
}

function Export-TriageEndpointSettings {
    param($Config)
    Assert-TriageSettings $Config
    if (!$Config.SqlHost -or !$Config.Database) { throw 'Set the SQL host and site database in Settings first.' }
    $path = Join-Path (Get-TriagePaths).Output 'endpoint-target.json'
    $data = $Config | Select-Object -Property (Get-TriageEndpointFields)
    Write-TriageFile $path ($data | ConvertTo-Json)
    return $path
}

function Get-TriageEndpointConfig {
    # Only read an optional, reviewed target beside the protected helper. Never consume a
    # user-writable GUI settings file in a service context. The computer stays local.
    $config = Get-TriageDefaults
    $path = Join-Path $script:TriageHome 'endpoint-target.json'
    if ([IO.File]::Exists($path)) {
        if ([IO.FileInfo]::new($path).Length -gt 8192) { throw 'Endpoint target is too large.' }
        $settings = [IO.File]::ReadAllText($path) | ConvertFrom-Json -ErrorAction Stop
        $allowed = Get-TriageEndpointFields
        foreach ($field in $settings.PSObject.Properties) {
            if ($field.Name -notin $allowed) { throw 'Unexpected endpoint setting. Export a new file from the GUI.' }
            $config.($field.Name) = $field.Value
        }
    }
    $config.ReadEvents = $false
    $config.ReadSqlLog = $false
    Assert-TriageSettings $config
    return $config
}

function Invoke-TriageEndpointRun {
    param($Config,$Progress = $null)
    $ErrorActionPreference = 'Stop'
    $ctx = New-TriageContext $Config Endpoint $Progress
    try {
        Set-TriageProgress $ctx 10 'Checking the local Site Component Manager identity'
        Get-TriageSiteIdentity $ctx
        if ($ctx.Run.ServiceMatch) {
            Invoke-TriageStage $ctx 25 'Checking the site and configured SQL port' { param($c) Test-TriageTransport $c }
            Invoke-TriageStage $ctx 55 'Testing SQL with the current service identity' { param($c) Invoke-TriageSql $c }
        } else {
            Add-TriageCheck $ctx EndpointGuard 'Endpoint check' Skipped 'The local Windows identity did not match the site service or was unverifiable. No SQL connection attempted.' 'Use your approved execution system on the site server under the existing service account.' Identity
        }
        Complete-TriageRun $ctx
    } catch {
        Write-TriageLog $ctx Normal "Endpoint check failed. $($_.Exception.Message)"
        Write-TriageLog $ctx Debug $_.ScriptStackTrace
        throw
    }
}
