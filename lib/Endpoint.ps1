function Get-TriageEndpointFields {
    'SqlHost','SqlInstance','Port','Database','SiteCode','MultiSubnet','Timeout','LogLevel'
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
