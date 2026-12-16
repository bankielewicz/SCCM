# Load the fixed set of local files. Never execute scripts from evidence or settings folders.
foreach ($component in 'Support','Topology','Playbooks','Evidence','Windows','Connectivity','SqlDiagnostics','SiteHealth','Clocks','Trace','ExtendedEvents','Capture','Performance','PerfCollector','PerfView','Virtualization','SupportPackage','Reference','Analysis','Investigation','Report','Endpoint','Operations') {
    . (Join-Path $PSScriptRoot ($component + '.ps1'))
}
