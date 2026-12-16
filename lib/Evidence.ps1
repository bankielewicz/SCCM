function New-TriageBucket {
    param([string]$Source, [int]$Limit)
    [pscustomobject]@{
        Source = $Source; Limit = $Limit; Read = 0; Matches = 0; Undated = 0
        Partial = $false; First = $null; Last = $null
        Highlights = [ordered]@{}
        Head = [Collections.Generic.List[object]]::new()
        Tail = [Collections.Generic.Queue[object]]::new()
    }
}

function Add-TriageRecord {
    param($Context, $Bucket, [datetime]$Utc, [string]$Signal, [string]$Message, [string]$Reference = '')
    if ($Utc -lt $Context.Window.Start -or $Utc -gt $Context.Window.End -or !$Signal) { return }
    $Bucket.Matches++
    $record = [pscustomobject][ordered]@{
        Time = [TimeZoneInfo]::ConvertTimeFromUtc($Utc,$Context.SiteZone).ToString('yyyy-MM-dd HH:mm:ss.fff',[cultureinfo]::InvariantCulture)
        Utc = Get-TriageTime $Utc
        Source = $Bucket.Source
        Signal = $Signal
        Detail = Protect-TriageText $Message
        Reference = Protect-TriageText $Reference 150
        Ordinal = $Bucket.Matches
    }
    # A native reason can occur only once in the middle of thousands of retry lines.
    $key = $Signal
    if ($Signal -eq 'Login rejected' -and $Message -match '\bState\s*:\s*(\d{1,3})\b') {
        $key = 'SQL state ' + $Matches[1]
    } elseif ($Signal -eq 'Login rejected' -and $Context.Run.ExpectedNetwork -and
        $Message.IndexOf($Context.Run.ExpectedNetwork,[StringComparison]::OrdinalIgnoreCase) -ge 0) {
        $key = 'Expected login'
    }
    if (!$Bucket.Highlights.Contains($key)) { $Bucket.Highlights[$key] = $record }
    # Reserve both ends of the source regardless of other matches.
    if ($Bucket.Head.Count -lt [math]::Floor($Bucket.Limit / 2)) { $Bucket.Head.Add($record) }
    else {
        if (($Bucket.Head.Count + $Bucket.Tail.Count) -ge $Bucket.Limit) { $null = $Bucket.Tail.Dequeue() }
        $Bucket.Tail.Enqueue($record)
    }
}

function Complete-TriageBucket {
    param($Context, $Bucket, [string]$Note = '')
    $kept = @($Bucket.Head.ToArray()) + @($Bucket.Tail.ToArray())
    if ($Bucket.Matches -gt $Bucket.Limit) {
        $selected = @{}
        $selected[1] = $kept[0]
        $selected[$Bucket.Matches] = $kept[-1]
        foreach ($row in $Bucket.Highlights.Values) {
            if ($selected.Count -ge $Bucket.Limit) { break }
            $selected[$row.Ordinal] = $row
        }
        for ($i = 0; $selected.Count -lt $Bucket.Limit -and $i -lt $kept.Count; $i++) {
            foreach ($row in $kept[$i],$kept[-1-$i]) {
                if ($selected.Count -eq $Bucket.Limit) { break }
                $selected[$row.Ordinal] = $row
            }
        }
        $kept = @($selected.Values | Sort-Object Ordinal)
    }
    foreach ($item in $kept) { $Context.Records.Add($item) }
    $retained = $kept.Count
    $message = "$($Bucket.Read) read, $($Bucket.Matches) matches in window, $retained retained."
    $status = 'Info'
    $next = 'Matches are leads. Review the original source and surrounding lines for context.'
    if ($Bucket.Partial) { $message += ' Read limit reached.' }
    if ($Bucket.Matches -gt $retained) { $message += ' Showing first and last matches plus distinct signals where space permits.' }
    if ($Bucket.Undated) { $message += " $($Bucket.Undated) candidate lines had no usable time and were excluded." }
    if ($Bucket.Partial -or $Bucket.Undated -or $Bucket.Matches -gt $retained) {
        $status = 'Warning'
        $next = 'Coverage is partial. Inspect the raw file and rotations or increase the limits in Settings.'
    }
    if ($Bucket.First) {
        $message += ' Sample spans {0} to {1} UTC.' -f $Bucket.First.ToString('yyyy-MM-dd HH:mm:ss'),$Bucket.Last.ToString('yyyy-MM-dd HH:mm:ss')
        if ($Bucket.Last -lt $Context.Window.Start -or $Bucket.First -gt $Context.Window.End) {
            $status = 'Warning'
            $next = 'Sample is outside the incident window. Confirm clocks and inspect the correct archived log.'
        }
    }
    Add-TriageCheck $Context ('Source.' + $Bucket.Source) $Bucket.Source $status "$message $Note" $next 'Coverage'
}

function ConvertFrom-TriageLogLine {
    param([string]$Line, [TimeZoneInfo]$Zone)
    $stamp = $thread = $bias = ''
    $flagged = $false
    $text = $Line
    if ($Line -match '^(?:<!\[LOG\[)?(?<msg>.*?)\]LOG\]!><time="(?<clock>[^"]+)"\s+date="(?<day>[^"]+)"(?<attrs>.*)$') {
        $text = $Matches.msg
        $attrs = $Matches.attrs
        $stamp = $Matches.day + ' ' + $Matches.clock
        if ($attrs -match 'thread="(\d+)"') { $thread = $Matches[1] }
        $flagged = $attrs -match 'type="[23]"'
    } elseif ($Line -match '^(?<msg>.*?)\${1,2}<[^>]*><(?<stamp>[^>]+)><thread=(?<thread>\d+)') {
        $text = $Matches.msg
        $stamp = $Matches.stamp
        $thread = $Matches.thread
    } elseif ($Line -match '^(?<stamp>\d{1,4}[-/]\d{1,2}[-/]\d{1,4}[ T]\d{1,2}:\d{2}:\d{2}(?:[.,]\d{1,7})?(?: [AP]M)?)\s+(?<msg>.+)$') {
        $stamp = $Matches.stamp
        $text = $Matches.msg
    } else { return }
    # ConfigMgr's signed suffix is a Windows bias in MINUTES (UTC = local + bias).
    if ($stamp -match '^(.*?)([+-]\d{1,4})$') { $stamp = $Matches[1]; $bias = $Matches[2] }
    $stamp = ($stamp -replace '(?<=\d)T(?=\d)',' ') -replace ',','.'
    $wall = [datetime]::MinValue
    if (![datetime]::TryParse($stamp,[cultureinfo]::InvariantCulture,[Globalization.DateTimeStyles]::AllowWhiteSpaces,[ref]$wall)) { return }
    if ($bias) {
        if ([math]::Abs([int]$bias) -gt 840) { return }
        $utc = [datetime]::SpecifyKind($wall.AddMinutes([int]$bias),'Utc')
    } else {
        if ($Zone.IsInvalidTime($wall) -or $Zone.IsAmbiguousTime($wall)) { return }
        $utc = [TimeZoneInfo]::ConvertTimeToUtc($wall,$Zone)
    }
    [pscustomobject]@{ Utc = $utc; Message = $text.Trim(); Thread = $thread; Flagged = $flagged }
}

function Get-TriageTail {
    param([string]$Path, [int]$Megabytes)
    $file = [IO.File]::Open($Path,'Open','Read',([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $header = [byte[]]::new(4)
        $null = $file.Read($header,0,4)
        $enc = [Text.UTF8Encoding]::new($false)
        $width = 1
        if (($header[0] -eq 255 -and $header[1] -eq 254) -or ($header[1] -eq 0 -and $header[3] -eq 0)) {
            $enc = [Text.Encoding]::Unicode
            $width = 2
        } elseif ($header[0] -eq 254 -and $header[1] -eq 255) {
            $enc = [Text.Encoding]::BigEndianUnicode
            $width = 2
        }
        $end = $file.Length
        $offset = [math]::Max([long]0,($end - [long]$Megabytes * 1MB))
        $offset -= $offset % $width
        $file.Position = $offset
        $buffer = [byte[]]::new([int]($end - $offset))
        $total = 0
        while ($total -lt $buffer.Length) {
            $n = $file.Read($buffer,$total,$buffer.Length - $total)
            if ($n -le 0) { break }
            $total += $n
        }
        $data = $enc.GetString($buffer,0,$total).TrimStart([char]0xfeff)
        $reader = [IO.StringReader]::new($data)
        if ($offset) { $null = $reader.ReadLine() }
        [pscustomobject]@{ Reader = $reader; Partial = ($offset -gt 0 -or $total -lt $buffer.Length); Bytes = $total }
    } finally { $file.Dispose() }
}

function Read-TriageLog {
    param($Context, [string]$Path, [string]$Source, [TimeZoneInfo]$Zone)
    $bucket = New-TriageBucket $Source $Context.Config.MatchLimit
    $tail = $null
    $lastPlain = ''
    try {
        $tail = Get-TriageTail $Path $Context.Config.TailMB
        $bucket.Partial = $tail.Partial
        Write-TriageLog $Context Debug "Reading $Source | $($tail.Bytes) bytes | time zone $($Zone.Id)"
        while ($null -ne ($line = $tail.Reader.ReadLine())) {
            $bucket.Read++
            if ($line.Length -gt 32768) { $bucket.Partial = $true; continue }
            # Parse boundary timestamps too so an empty search outside retention is visible.
            $selected = $Context.DistributionScope -and $Context.Config.ContentId -and $line.IndexOf($Context.Config.ContentId,[StringComparison]::OrdinalIgnoreCase) -ge 0
            if ($bucket.First -and !$selected -and $line -notmatch '(?i)error|fail|retry|denied|unavailable|refused|fatal|SQL|TLS|SSL|SSPI|0x[89a-f]|18456|type="[23]"|exit code|mismatch|invalid|timeout|timed out|no (?:matching|valid|content|distribution)|completed configuration|rollback|starting up database|availability group|disk is full|certificate|handshake|target principal|kerberos|successfully read site information|GetCurrentSiteInfo|CreateDirectory|adminconsole patch|failover|connection reset|cannot open database|not accessible|offline|suspect|restoring|untrusted domain|no such host|successfully|succeeded|0x[0-9a-f]{8}|promot|passive|demot|post[ -]?install|ODBC|Native Client|corrupt|not responding|VMware|IM00[23]|SQL\s+(?:Server\s+)?(?:query|command|connection|response|execution|operation|request|call)') {
                $lastPlain = $line
                continue
            }
            $row = ConvertFrom-TriageLogLine $line $Zone
            if (!$row) {
                if ($line -match 'error|fail|type="[23]"|denied|0x[89a-f]') { $bucket.Undated++ }
                continue
            }
            if (!$bucket.First) { $bucket.First = $row.Utc }
            $bucket.Last = $row.Utc
            $lastPlain = ''
            if ($row.Utc -lt $Context.Window.Start -or $row.Utc -gt $Context.Window.End) { continue }
            if ($row.Message -match '\bSQL\s') {
                $slowMs = Read-TriageSqlDuration $Context $Source $row.Message $row.Utc
                if ($slowMs) {
                    Add-TriageRecord $Context $bucket $row.Utc 'SQL latency' "Site log reported $slowMs ms for a SQL operation. Review threshold $($Context.Config.SqlSlowMs) ms." ("sample line " + $bucket.Read)
                }
            }
            if ($Context.DistributionScope -and $Context.Config.ContentId -and $Source -match '^DP/|/(?:DistMgr|PkgXferMgr)\.') {
                # Tag matches without hiding nearby lines lacking the package ID.
                if ($row.Message.IndexOf($Context.Config.ContentId,[StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    $Context.ContentHits++
                    $ref = 'sample line ' + $bucket.Read
                    if ($row.Thread) { $ref += ' / thread ' + $row.Thread }
                    $ref += ' / selected content'
                    $signal = Get-TriageSignal $row.Message $Source $row.Flagged
                    if (!$signal) { $signal = 'Content match' }
                    Add-TriageRecord $Context $bucket $row.Utc $signal $row.Message $ref
                    continue
                }
            }
            $signal = Get-TriageSignal $row.Message $Source $row.Flagged
            if ($signal) {
                $ref = 'sample line ' + $bucket.Read
                if ($row.Thread) { $ref += ' / thread ' + $row.Thread }
                Add-TriageRecord $Context $bucket $row.Utc $signal $row.Message $ref
            }
        }
        if ($lastPlain) {
            $last = ConvertFrom-TriageLogLine $lastPlain $Zone
            if ($last) { $bucket.Last = $last.Utc }
        }
        Complete-TriageBucket $Context $bucket $Path
    } catch {
        Add-TriageCheck $Context "Source.$Source" $Source Unknown $_.Exception.Message 'Check file permissions, encoding and availability. Try a local copy.' Coverage
    } finally { if ($tail) { $tail.Reader.Dispose() } }
}

function Read-TriageFolder {
    param($Context, [string]$Folder, [string[]]$Names, [string]$Label, [switch]$Sql)
    if (!$Folder) {
        Add-TriageCheck $Context "Folder.$Label" $Label Skipped 'No folder selected.' 'Select a folder in Settings to read copied or local logs.' Coverage
        return
    }
    if (![IO.Directory]::Exists($Folder)) {
        Add-TriageCheck $Context "Folder.$Label" $Label Unknown "Unavailable or inaccessible folder $Folder" 'Use the correct folder on this machine, an authorized UNC path or an exported copy.' Coverage
        return
    }
    $missing = @()
    $zone = $Context.SiteZone
    if ($Sql) { $zone = $Context.SqlZone }
    foreach ($entry in ($Names | Select-Object -Unique)) {
        if (!$entry) { continue }
        $namesToCheck = @("$entry.log","$entry.lo_")
        if ($Sql) {
            $namesToCheck = @('ERRORLOG')
            for ($i = 1; $i -le $Context.Config.Archives; $i++) { $namesToCheck += "ERRORLOG.$i" }
        }
        $found = $false
        foreach ($name in $namesToCheck) {
            $filePath = [IO.Path]::Combine($Folder,$name)
            if (![IO.File]::Exists($filePath)) {
                if ($Sql) { $missing += $name }
                continue
            }
            $found = $true
            Read-TriageLog $Context $filePath "$Label/$name" $zone
        }
        if (!$Sql -and !$found) { $missing += $entry }
    }
    if ($missing.Count) {
        Add-TriageCheck $Context "Folder.$Label" "$Label / unavailable" Skipped ("Missing or unreadable: " + ($missing -join ', ')) 'Check paths and roles. Some files exist only on specific site systems.' Coverage
    }
}

function Read-TriageFiles {
    param($Context)
    $cfg = $Context.Config
    $profiles = @(Get-TriageProfiles $cfg.Focus)
    $siteFiles = ($profiles.Site -join ' ').Split(' ') | Where-Object { $_ }
    $clientFiles = ($profiles.Client -join ' ').Split(' ') | Where-Object { $_ }
    if ($siteFiles) { Read-TriageFolder $Context $cfg.SiteLogs $siteFiles 'Site' }
    if ($profiles.Name -contains 'Setup and servicing' -or $Context.HaScope) {
        Read-TriageFolder $Context $cfg.SetupLogs @('ConfigMgrSetup','ConfigMgrPrereq','ConfigMgrSetupWizard') 'Setup'
    }
    if ($clientFiles) { Read-TriageFolder $Context $cfg.ClientLogs $clientFiles 'Client' }
    if ($profiles.Name -contains 'Client health and policy') { Read-TriageFolder $Context $cfg.ClientSetup @('ccmsetup') 'Bootstrap' }
    if ($profiles.Name -contains 'OS deployment') { Read-TriageFolder $Context $cfg.TaskLogs @('smsts') 'Task' }
    if ($Context.DistributionScope) {
        Read-TriageFolder $Context $cfg.DpLogs @('smsdpprov','SMSdpmon','smsdpusage','PullDP','DataTransferService','SMSPXE') 'DP'
        if ($cfg.ContentId) {
            Add-TriageCheck $Context ContentFilter 'Selected content' Info "$($Context.ContentHits) lines mention the selected ID in the DP and distribution logs. Use the timeline filter: selected content." 'Compare the version and job ID in the original source. Neighboring events are retained even if the ID is absent.' Distribution
        }
    }
    if ($Context.SqlScope -and ($cfg.SqlLogs -or $Context.Mode -eq 'Files')) {
        Read-TriageFolder $Context $cfg.SqlLogs @('ERRORLOG') 'SQL file' -Sql
    }
}
