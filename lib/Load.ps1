# Load the fixed set of local files. Never execute scripts from evidence or settings folders.
foreach ($component in 'Support','Playbooks','Evidence','Windows','Connectivity','SqlDiagnostics','Reference','Analysis','Investigation','Report','Endpoint') {
    . (Join-Path $PSScriptRoot ($component + '.ps1'))
}
