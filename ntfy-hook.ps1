param(
    [Parameter(Position = 0)]
    [string]$Agent,
    [string]$Kind,
    [string]$Text
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-DebugLog {
    param([string]$Message)
    if ($env:NTFY_AGENT_DEBUG -eq '1') {
        [Console]::Error.WriteLine("ntfy-hook: $Message")
    }
}

function Get-FirstNonEmpty {
    param([object[]]$Values)
    foreach ($v in $Values) {
        if ($null -ne $v) {
            $s = [string]$v
            if (-not [string]::IsNullOrWhiteSpace($s)) {
                return $s
            }
        }
    }
    return ''
}

function Get-BaseFolderName {
    param([string]$PathStr)
    if ([string]::IsNullOrWhiteSpace($PathStr)) {
        return ''
    }
    $trimmed = $PathStr.Trim().TrimEnd('\', '/')
    if ([string]::IsNullOrEmpty($trimmed)) {
        return ''
    }
    $idx = $trimmed.LastIndexOfAny(@('\', '/'))
    if ($idx -ge 0) {
        return $trimmed.Substring($idx + 1)
    }
    return $trimmed
}

function Get-IdleSeconds {
    if (-not [string]::IsNullOrWhiteSpace($env:NTFY_AGENT_IDLE_SECONDS)) {
        $parsed = 0.0
        if ([double]::TryParse($env:NTFY_AGENT_IDLE_SECONDS, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) {
            return $parsed
        }
    }

    if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
        if ($IsMacOS) {
            try {
                $out = & ioreg -c IOHIDSystem 2>$null
                foreach ($line in $out) {
                    if ($line -match '"HIDIdleTime"\s*=\s*(\d+)') {
                        return ([double]$Matches[1]) / 1000000000.0
                    }
                }
            } catch {
                return $null
            }
        } elseif ($IsLinux) {
            try {
                $cmd = Get-Command xprintidle -ErrorAction SilentlyContinue
                if ($cmd) {
                    $ms = & xprintidle 2>$null
                    $parsedMs = 0.0
                    if ([double]::TryParse(($ms | Out-String).Trim(), [ref]$parsedMs)) {
                        return $parsedMs / 1000.0
                    }
                }
            } catch {
                return $null
            }
        }
        return $null
    }

    try {
        if (-not ('NtfyAgentHooks.IdleTimeHelper' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace NtfyAgentHooks {
    public static class IdleTimeHelper {
        [StructLayout(LayoutKind.Sequential)]
        private struct LASTINPUTINFO {
            public uint cbSize;
            public uint dwTime;
        }

        [DllImport("user32.dll")]
        private static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);

        public static double GetIdleSeconds() {
            LASTINPUTINFO lii = new LASTINPUTINFO();
            lii.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
            if (!GetLastInputInfo(ref lii)) {
                return -1.0;
            }
            uint tickCount = unchecked((uint)Environment.TickCount);
            uint elapsedMs = unchecked(tickCount - lii.dwTime);
            return elapsedMs / 1000.0;
        }
    }
}
'@ -ErrorAction Stop | Out-Null
        }
        $secs = [NtfyAgentHooks.IdleTimeHelper]::GetIdleSeconds()
        if ($secs -ge 0) {
            return $secs
        }
    } catch {
        Write-DebugLog "Idle time unavailable: $($_.Exception.Message)"
    }
    return $null
}

function Encode-Rfc2047IfNeeded {
    param([string]$Value)
    $isAscii = $true
    foreach ($ch in $Value.ToCharArray()) {
        if ([int]$ch -gt 127) {
            $isAscii = $false
            break
        }
    }
    if ($isAscii) {
        return $Value
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Value)
    $b64 = [Convert]::ToBase64String($bytes)
    return "=?UTF-8?B?$b64?="
}

function Get-Sha256Hex {
    param([string]$InputText)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($InputText)
        $hash = $sha.ComputeHash($bytes)
        return ([BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Get-CleanTitle {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) {
        return ''
    }
    $t = ([regex]::Replace($Value, '[\s\x00-\x1f\x7f]+', ' ')).Trim()
    if ($t.Length -gt 80) {
        $t = $t.Substring(0, 80)
        if ([char]::IsHighSurrogate($t[$t.Length - 1])) {
            $t = $t.Substring(0, $t.Length - 1)
        }
        $t = $t.TrimEnd()
    }
    return $t
}

function Get-TranscriptTitle {
    # Claude Code appends {"type":"custom-title","customTitle":...} records to the
    # session transcript; the last one is the current title. Transcripts can reach
    # hundreds of MB, so only the last 1 MB is read.
    param([string]$PathStr)
    if ([string]::IsNullOrWhiteSpace($PathStr) -or -not (Test-Path -LiteralPath $PathStr -PathType Leaf)) {
        return ''
    }
    $tailBytes = 1048576
    $fs = New-Object System.IO.FileStream($PathStr, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $start = [Math]::Max([int64]0, $fs.Length - $tailBytes)
        $null = $fs.Seek($start, [System.IO.SeekOrigin]::Begin)
        $buf = New-Object byte[] ($fs.Length - $start)
        $read = 0
        while ($read -lt $buf.Length) {
            $n = $fs.Read($buf, $read, $buf.Length - $read)
            if ($n -le 0) { break }
            $read += $n
        }
    } finally {
        $fs.Dispose()
    }
    $text = (New-Object System.Text.UTF8Encoding($false)).GetString($buf, 0, $read)
    $last = $null
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -match '^\{"type": ?"custom-title"') {
            $last = $line
        }
    }
    if ($null -eq $last) {
        return ''
    }
    try {
        return [string](($last | ConvertFrom-Json).customTitle)
    } catch {
        return ''
    }
}

function Get-TempDirectory {
    $candidates = @($env:TMPDIR, $env:TMP, $env:TEMP, [System.IO.Path]::GetTempPath())
    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and (Test-Path -LiteralPath $c -PathType Container)) {
            return $c
        }
    }
    return [System.IO.Path]::GetTempPath()
}

try {
    # Opt-out for scripted runs (e.g. `claude -p` launched by other tools).
    if ($env:NTFY_AGENT_SKIP -eq '1') {
        exit 0
    }
    if ([string]::IsNullOrWhiteSpace($Agent)) {
        exit 0
    }
    $agentKey = $Agent.Trim().ToLowerInvariant()

    $displayNames = @{
        'claude' = 'Claude Code'
        'cursor' = 'Cursor'
        'grok'   = 'Grok Build'
        'agy'    = 'Antigravity'
        'gemini' = 'Gemini CLI'
        'codex'  = 'Codex'
    }
    if (-not $displayNames.ContainsKey($agentKey)) {
        exit 0
    }

    $isManual = -not [string]::IsNullOrWhiteSpace($Kind)
    $resolvedKind = ''
    $folderName = ''
    $sessionId = ''
    $directTitle = ''
    $transcriptPath = ''

    if ($isManual) {
        $k = $Kind.Trim().ToLowerInvariant()
        if ($k -notin @('done', 'attention', 'error')) {
            exit 0
        }
        $resolvedKind = $k
    } else {
        $rawInput = ''
        if ([Console]::IsInputRedirected) {
            # Hook payloads are UTF-8; Windows PowerShell 5.1 would read them in the OEM code page.
            $stdinReader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), (New-Object System.Text.UTF8Encoding($false)))
            $rawInput = $stdinReader.ReadToEnd()
        }
        if ([string]::IsNullOrWhiteSpace($rawInput)) {
            exit 0
        }
        $payload = $rawInput | ConvertFrom-Json

        $wsRoot0 = if ($payload.workspace_roots -and $payload.workspace_roots.Count -gt 0) { $payload.workspace_roots[0] } else { $null }
        $wsPath0 = if ($payload.workspacePaths -and $payload.workspacePaths.Count -gt 0) { $payload.workspacePaths[0] } else { $null }
        $wsRoots0 = if ($payload.workspaceRoots -and $payload.workspaceRoots.Count -gt 0) { $payload.workspaceRoots[0] } else { $null }

        $rawFolder = Get-FirstNonEmpty @($payload.cwd, $wsRoot0, $wsPath0, $wsRoots0)
        $folderName = Get-BaseFolderName $rawFolder

        $sessionId = Get-FirstNonEmpty @(
            $payload.session_id,
            $payload.sessionId,
            $payload.conversation_id,
            $payload.conversationId,
            $payload.rootConversationId
        )
        $directTitle = Get-FirstNonEmpty @(
            $payload.conversation_title,
            $payload.conversationTitle,
            $payload.session_title,
            $payload.sessionTitle
        )
        $transcriptPath = Get-FirstNonEmpty @($payload.transcript_path, $payload.transcriptPath)

        switch ($agentKey) {
            'claude' {
                $ev = (Get-FirstNonEmpty @($payload.hook_event_name)).ToLowerInvariant()
                if ($ev -eq 'stop') {
                    $resolvedKind = 'done'
                } elseif ($ev -eq 'notification') {
                    $nt = (Get-FirstNonEmpty @($payload.notification_type)).ToLowerInvariant()
                    if ($nt -in @('permission_prompt', 'agent_needs_input', 'elicitation_dialog')) {
                        $resolvedKind = 'attention'
                    }
                }
            }
            'cursor' {
                $ev = (Get-FirstNonEmpty @($payload.hook_event_name)).ToLowerInvariant()
                if ($ev -eq 'stop') {
                    $st = (Get-FirstNonEmpty @($payload.status)).ToLowerInvariant()
                    if ($st -eq 'completed') {
                        $resolvedKind = 'done'
                    } elseif ($st -eq 'error') {
                        $resolvedKind = 'error'
                    }
                }
            }
            'grok' {
                $ev = (Get-FirstNonEmpty @($payload.hook_event_name, $payload.hookEventName)).ToLowerInvariant()
                if ($ev -eq 'stop') {
                    $resolvedKind = 'done'
                } elseif ($ev -eq 'stopfailure') {
                    $resolvedKind = 'error'
                } elseif ($ev -eq 'notification') {
                    $resolvedKind = 'attention'
                }
            }
            'agy' {
                $ev = (Get-FirstNonEmpty @($payload.hookEventName)).ToLowerInvariant()
                if ($ev -eq 'stop') {
                    $tr = (Get-FirstNonEmpty @($payload.terminationReason)).ToUpperInvariant()
                    if ($tr -in @('ERROR', 'MAX_INVOCATIONS', 'MAX_FORCED_INVOCATIONS', 'MAX_TOKEN_BUDGET_EXCEEDED')) {
                        $resolvedKind = 'error'
                    } else {
                        $resolvedKind = 'done'
                    }
                }
            }
            'gemini' {
                $ev = (Get-FirstNonEmpty @($payload.hook_event_name)).ToLowerInvariant()
                if ($ev -eq 'afteragent') {
                    $resolvedKind = 'done'
                } elseif ($ev -eq 'notification') {
                    $resolvedKind = 'attention'
                }
            }
            'codex' {
                $ev = (Get-FirstNonEmpty @($payload.hook_event_name)).ToLowerInvariant()
                if ($ev -eq 'stop') {
                    $resolvedKind = 'done'
                } elseif ($ev -eq 'permissionrequest') {
                    $resolvedKind = 'attention'
                }
            }
        }

        if ([string]::IsNullOrEmpty($resolvedKind)) {
            exit 0
        }
    }

    # Load configuration
    $configPath = if (-not [string]::IsNullOrWhiteSpace($env:NTFY_AGENT_CONFIG)) {
        $env:NTFY_AGENT_CONFIG
    } else {
        $homeDir = if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) { $env:USERPROFILE } else { $HOME }
        Join-Path $homeDir '.ntfy-agent-hooks.json'
    }

    $cfg = $null
    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        try {
            $cfgRaw = [System.IO.File]::ReadAllText($configPath, [System.Text.Encoding]::UTF8)
            if (-not [string]::IsNullOrWhiteSpace($cfgRaw)) {
                $cfg = $cfgRaw | ConvertFrom-Json
            }
        } catch {
            Write-DebugLog "Failed to parse config: $($_.Exception.Message)"
        }
    }

    $server = 'https://ntfy.sh'
    $topic = ''
    $token = ''
    $idleThreshold = 120
    $priorities = @{ 'done' = 3; 'attention' = 4; 'error' = 4 }
    $allowedAgents = @('claude', 'cursor', 'grok', 'agy', 'gemini', 'codex')
    $includeTitle = $false

    if ($null -ne $cfg) {
        if ($null -ne $cfg.include_title) {
            $includeTitle = ([string]$cfg.include_title) -in @('true', '1')
        }
        if (-not [string]::IsNullOrWhiteSpace($cfg.server)) { $server = [string]$cfg.server }
        if (-not [string]::IsNullOrWhiteSpace($cfg.topic)) { $topic = [string]$cfg.topic }
        if (-not [string]::IsNullOrWhiteSpace($cfg.token)) { $token = [string]$cfg.token }
        if ($null -ne $cfg.idle_seconds) {
            $idleParsed = 0
            if ([int]::TryParse([string]$cfg.idle_seconds, [ref]$idleParsed)) {
                $idleThreshold = $idleParsed
            }
        }
        if ($null -ne $cfg.priority) {
            foreach ($pk in @('done', 'attention', 'error')) {
                if ($null -ne $cfg.priority.$pk) {
                    $pVal = 0
                    if ([int]::TryParse([string]$cfg.priority.$pk, [ref]$pVal)) {
                        $priorities[$pk] = $pVal
                    }
                }
            }
        }
        if ($null -ne $cfg.agents) {
            $allowedAgents = @()
            foreach ($a in $cfg.agents) {
                if (-not [string]::IsNullOrWhiteSpace($a)) {
                    $allowedAgents += ([string]$a).Trim().ToLowerInvariant()
                }
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($env:NTFY_AGENT_SERVER)) { $server = $env:NTFY_AGENT_SERVER }
    if (-not [string]::IsNullOrWhiteSpace($env:NTFY_AGENT_TOPIC)) { $topic = $env:NTFY_AGENT_TOPIC }
    if (-not [string]::IsNullOrWhiteSpace($env:NTFY_AGENT_TOKEN)) { $token = $env:NTFY_AGENT_TOKEN }
    if (-not [string]::IsNullOrWhiteSpace($env:NTFY_AGENT_IDLE)) {
        $idleEnv = 0
        if ([int]::TryParse($env:NTFY_AGENT_IDLE, [ref]$idleEnv)) {
            $idleThreshold = $idleEnv
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($env:NTFY_AGENT_INCLUDE_TITLE)) {
        $includeTitle = $env:NTFY_AGENT_INCLUDE_TITLE.Trim() -in @('true', '1')
    }

    $server = $server.Trim().TrimEnd('/')
    $topic = $topic.Trim()

    if ([string]::IsNullOrEmpty($server) -or [string]::IsNullOrEmpty($topic)) {
        exit 0
    }
    if ($agentKey -notin $allowedAgents) {
        exit 0
    }

    # Resolve token file: reference
    if (-not [string]::IsNullOrWhiteSpace($token)) {
        $token = $token.Trim()
        if ($token.StartsWith('file:')) {
            $tokenPath = $token.Substring(5).Trim()
            if ($tokenPath.StartsWith('~/') -or $tokenPath.StartsWith('~\')) {
                $homeDir = if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) { $env:USERPROFILE } else { $HOME }
                $tokenPath = Join-Path $homeDir $tokenPath.Substring(2)
            }
            if (Test-Path -LiteralPath $tokenPath -PathType Leaf) {
                $token = ([System.IO.File]::ReadAllText($tokenPath, [System.Text.Encoding]::UTF8)).Trim()
            } else {
                Write-DebugLog "Token file not found"
                $token = ''
            }
        }
    }

    # Idle gate
    if ($idleThreshold -gt 0) {
        $measuredIdle = Get-IdleSeconds
        if ($null -ne $measuredIdle -and $measuredIdle -lt $idleThreshold) {
            exit 0
        }
    }

    # De-duplication
    $nowEpoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $stateFile = $null
    $dedupHash = $null
    $keptLines = New-Object System.Collections.Generic.List[string]

    if (-not [string]::IsNullOrEmpty($sessionId)) {
        $dedupHash = Get-Sha256Hex "$agentKey|$sessionId|$resolvedKind"
        $stateFile = Join-Path (Get-TempDirectory) 'ntfy-agent-hooks.state'
        if (Test-Path -LiteralPath $stateFile -PathType Leaf) {
            $lines = [System.IO.File]::ReadAllLines($stateFile, [System.Text.Encoding]::UTF8)
            foreach ($line in $lines) {
                if ($line -match '^(\d+)\s+([0-9a-fA-F]{64})$') {
                    $ts = [int64]$Matches[1]
                    $h = $Matches[2].ToLowerInvariant()
                    if (($nowEpoch - $ts) -le 3600) {
                        if ($h -eq $dedupHash -and ($nowEpoch - $ts) -lt 15) {
                            exit 0
                        }
                        $keptLines.Add("$ts $h")
                    }
                }
            }
        }
    }

    # Build notification
    $kindLabels = @{
        'done'      = 'Done'
        'attention' = 'Needs you'
        'error'     = 'Error'
    }
    $kindTags = @{
        'done'      = 'white_check_mark'
        'attention' = 'raising_hand'
        'error'     = 'x'
    }

    $titlePlain = "$($displayNames[$agentKey]): $($kindLabels[$resolvedKind])"
    $titleHeader = Encode-Rfc2047IfNeeded $titlePlain
    $priorityVal = [int]$priorities[$resolvedKind]
    $tagsVal = $kindTags[$resolvedKind]

    $body = ''
    if ($isManual -and -not [string]::IsNullOrEmpty($Text)) {
        $body = $Text
        if ($body.Length -gt 200) {
            $body = $body.Substring(0, 200)
        }
    } elseif (-not [string]::IsNullOrEmpty($folderName)) {
        $body = $folderName
    } else {
        $body = '(no project)'
    }

    # Opt-in: append the conversation title (from the payload, else the transcript).
    if ($includeTitle -and -not $isManual) {
        $convTitle = $directTitle
        if ([string]::IsNullOrWhiteSpace($convTitle)) {
            try {
                $convTitle = Get-TranscriptTitle $transcriptPath
            } catch {
                Write-DebugLog "Transcript title unavailable: $($_.Exception.Message)"
                $convTitle = ''
            }
        }
        $convTitle = Get-CleanTitle $convTitle
        if (-not [string]::IsNullOrEmpty($convTitle)) {
            if ([string]::IsNullOrEmpty($folderName)) {
                $body = $convTitle
            } else {
                $body = "$folderName $([char]0x00B7) $convTitle"
            }
        }
    }

    $url = "$server/$topic"
    $hasAuth = -not [string]::IsNullOrEmpty($token)

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    if (-not [string]::IsNullOrWhiteSpace($env:NTFY_AGENT_DRYRUN)) {
        $dryObj = [ordered]@{
            url      = $url
            title    = $titleHeader
            priority = $priorityVal
            tags     = $tagsVal
            body     = $body
            auth     = $hasAuth
        }
        $dryJson = ($dryObj | ConvertTo-Json -Compress)
        [System.IO.File]::AppendAllText($env:NTFY_AGENT_DRYRUN, $dryJson + "`n", $utf8NoBom)
    } else {
        $headers = @{
            'Title'    = $titleHeader
            'Priority' = [string]$priorityVal
            'Tags'     = $tagsVal
        }
        if ($hasAuth) {
            $headers['Authorization'] = "Bearer $token"
        }
        # Windows PowerShell 5.1 on older .NET may not offer TLS 1.2 by default.
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
        $bodyBytes = $utf8NoBom.GetBytes($body)
        $null = Invoke-WebRequest -UseBasicParsing -Method Post -Uri $url -Headers $headers -Body $bodyBytes -TimeoutSec 3
    }

    # Update dedup state after successful send/dry-run
    if ($null -ne $stateFile -and $null -ne $dedupHash) {
        $keptLines.Add("$nowEpoch $dedupHash")
        [System.IO.File]::WriteAllLines($stateFile, $keptLines, $utf8NoBom)
    }
} catch {
    Write-DebugLog $_.Exception.Message
}

exit 0
