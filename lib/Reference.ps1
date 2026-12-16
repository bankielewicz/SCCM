function Add-TriageExample {
    param($Context)
    # A synthetic exercise. It contains no live hosts, accounts or source log excerpts.
    $run = $Context.Run
    $run.Focus = 'Site and SQL'
    $run.SiteServer = $run.SiteCode = $run.SqlHost = $run.Port = $run.SqlInstance = $run.Database = ''
    $run.Target = $run.Identity = $run.Computer = $run.SqlNode = ''
    $run.FromUtc = $run.ToUtc = ''
    $run.SiteZone = $run.SqlZone = 'Example clock, zone unknown'
    $run.Window = 'Example · 08:15 setup / 15:30 site component'
    $run.Inputs = @('Synthetic example for training. No live collection.')
    $run.Case = [pscustomobject]@{
        Title = 'SQL retry example'
        Caption = 'Illustrative times and messages. All values in this example are fictional.'
        Summary = 'A setup cleanup warning precedes a failed site read. Site Component Manager reports SMS ACCESS retries five seconds apart. The SQL error number is missing.'
        Timing = 'Use the timestamps in the original files to bound the first failed read and the last known good operation.'
        Gap = 'A gap between setup and the retries leaves the cause unresolved. Look for successful database reads during the gap.'
        Stops = @(
            [pscustomobject]@{ Label = 'Setup'; Period = '08:15:00'; Text = 'An obsolete program group could not be removed.' }
            [pscustomobject]@{ Label = 'Setup'; Period = '08:15:02'; Text = 'A completion marker follows. Check the exit status.' }
            [pscustomobject]@{ Label = 'Site component'; Period = '15:30:00–15:30:10'; Text = 'Repeated attempts to open the site database fail.' }
        )
    }
    $rows = @(
        @('08:15:00','ConfigMgrSetup.log','Failed to delete program group with error 2'),
        @('08:15:02','ConfigMgrSetup.log','Completed Configuration Manager Site Server Setup'),
        @('15:30:00','sitecomp.log','CSiteControlEx::GetCurrentSiteInfo: Failed to get SQL connection'),
        @('15:30:00','sitecomp.log','CSiteControlEx::GetSCF: Failed to read site information from database, retry in 5 seconds'),
        @('15:30:05','sitecomp.log','Unknown SQL Error'),
        @('15:30:05','sitecomp.log','Failed to connect to the SQL Server, connection type: SMS ACCESS.'),
        @('15:30:10','sitecomp.log','Failed to connect to the SQL Server, connection type: SMS ACCESS.')
    )
    foreach ($row in $rows) {
        $Context.Records.Add([pscustomobject]@{
            Time = $row[0]; Utc = ''; Source = $row[1]; Signal = Get-TriageSignal $row[2] $row[1]
            Detail = $row[2]; Reference = 'Example'
        })
    }
    Add-TriageCheck $Context Setup 'Setup and shortcuts' Info 'A cleanup message appears before the completion marker.' 'Check the setup result and any SQL configuration changes.' Setup
    Add-TriageCheck $Context SiteRead 'Site database read' Warning 'Site Component Manager reports a failed SQL connection and a five-second retry.' 'Find the earliest failure, then compare with the last successful read.' 'SMS ACCESS'
    Add-TriageCheck $Context Native 'Native SQL error' Unknown 'The sample contains no server-side reason or error state.' 'Check the SQL error log and Windows events at the same time.' Coverage
    Add-TriageCheck $Context Identity 'Endpoint and user' Skipped 'Example only. No live connection was attempted.' 'Compare the service account with the user result.' Identity
}
