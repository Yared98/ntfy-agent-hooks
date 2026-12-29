$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$hookScript = Join-Path $repoRoot 'ntfy-hook.ps1'
$fixturesDir = Join-Path $PSScriptRoot 'fixtures'

$testTemp = Join-Path ([System.IO.Path]::GetTempPath()) ("ntfy-test-ps-" + [System.Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testTemp -Force | Out-Null

$origTmp = $env:TMP
$origTemp = $env:TEMP
$origTmpDir = $env:TMPDIR
$origConfig = $env:NTFY_AGENT_CONFIG
$origDryrun = $env:NTFY_AGENT_DRYRUN
$origIdle = $env:NTFY_AGENT_IDLE_SECONDS
$origServer = $env:NTFY_AGENT_SERVER
$origTopic = $env:NTFY_AGENT_TOPIC
$origToken = $env:NTFY_AGENT_TOKEN
$origIdleEnv = $env:NTFY_AGENT_IDLE

$env:TMP = $testTemp
$env:TEMP = $testTemp
$env:TMPDIR = $testTemp
$env:NTFY_AGENT_SERVER = ''
$env:NTFY_AGENT_TOPIC = ''
$env:NTFY_AGENT_TOKEN = ''
$env:NTFY_AGENT_IDLE = ''
$env:NTFY_AGENT_INCLUDE_TITLE = ''

$dryrunFile = Join-Path $testTemp 'dryrun.jsonl'
$cfgDefault = Join-Path $testTemp 'config-default.json'
$cfgNoTopic = Join-Path $testTemp 'config-no-topic.json'
$cfgIdleZero = Join-Path $testTemp 'config-idle-zero.json'
$cfgTokenFile = Join-Path $testTemp 'config-token-file.json'
$cfgAgentsFilter = Join-Path $testTemp 'config-agents-filter.json'
$tokenSecretFile = Join-Path $testTemp 'secret.token'

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

[System.IO.File]::WriteAllText($cfgDefault, '{"server":"https://ntfy.sh","topic":"my-agents","idle_seconds":120}', $utf8NoBom)
[System.IO.File]::WriteAllText($cfgNoTopic, '{"server":"https://ntfy.sh"}', $utf8NoBom)
[System.IO.File]::WriteAllText($cfgIdleZero, '{"server":"https://ntfy.sh","topic":"my-agents","idle_seconds":0}', $utf8NoBom)
[System.IO.File]::WriteAllText($tokenSecretFile, "  tk_example  `n", $utf8NoBom)
$escapedTokenPath = $tokenSecretFile.Replace('\', '\\')
[System.IO.File]::WriteAllText($cfgTokenFile, "{`"server`":`"https://ntfy.sh`",`"topic`":`"my-agents`",`"token`":`"file:$escapedTokenPath`",`"idle_seconds`":120}", $utf8NoBom)
[System.IO.File]::WriteAllText($cfgAgentsFilter, '{"server":"https://ntfy.sh","topic":"my-agents","idle_seconds":120,"agents":["claude"]}', $utf8NoBom)

$env:NTFY_AGENT_DRYRUN = $dryrunFile
$env:NTFY_AGENT_CONFIG = $cfgDefault
$env:NTFY_AGENT_IDLE_SECONDS = '200'

$script:passed = 0
$script:failed = 0

function Invoke-HookTest {
    param(
        [string]$Name,
        [string]$Agent,
        [string]$FixturePath,
        [string[]]$ExtraArgs = @(),
        [bool]$ExpectSend = $true,
        [string]$ExpectedTitle = '',
        [int]$ExpectedPriority = 0,
        [string]$ExpectedTags = '',
        [string]$ExpectedBody = '',
        [bool]$ExpectedAuth = $false
    )

    $beforeCount = 0
    if (Test-Path -LiteralPath $dryrunFile) {
        $beforeCount = ([System.IO.File]::ReadAllLines($dryrunFile)).Count
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Process -Id $PID).Path
    $argList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$hookScript`"", $Agent) + $ExtraArgs
    $psi.Arguments = ($argList -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8

    $proc = [System.Diagnostics.Process]::Start($psi)
    if (-not [string]::IsNullOrEmpty($FixturePath)) {
        $fixtureContent = [System.IO.File]::ReadAllText($FixturePath, [System.Text.Encoding]::UTF8)
        $proc.StandardInput.Write($fixtureContent)
    }
    $proc.StandardInput.Close()
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()

    if ($proc.ExitCode -ne 0) {
        Write-Host "FAIL [$Name]: exit code $($proc.ExitCode) (expected 0). stderr: $stderr"
        $script:failed++
        return
    }
    if (-not [string]::IsNullOrEmpty($stdout)) {
        Write-Host "FAIL [$Name]: stdout was not empty: '$stdout'"
        $script:failed++
        return
    }

    $lines = @()
    if (Test-Path -LiteralPath $dryrunFile) {
        $lines = [System.IO.File]::ReadAllLines($dryrunFile)
    }
    $afterCount = $lines.Count

    if (-not $ExpectSend) {
        if ($afterCount -ne $beforeCount) {
            Write-Host "FAIL [$Name]: expected skip, but dryrun got new line: $($lines[-1])"
            $script:failed++
            return
        }
        $script:passed++
        return
    }

    if ($afterCount -ne ($beforeCount + 1)) {
        Write-Host "FAIL [$Name]: expected 1 new dryrun line, got $($afterCount - $beforeCount)"
        $script:failed++
        return
    }

    $entry = $lines[-1] | ConvertFrom-Json
    if ($entry.url -ne 'https://ntfy.sh/my-agents') {
        Write-Host "FAIL [$Name]: unexpected url '$($entry.url)'"
        $script:failed++
        return
    }
    if ($entry.title -ne $ExpectedTitle) {
        Write-Host "FAIL [$Name]: expected title '$ExpectedTitle', got '$($entry.title)'"
        $script:failed++
        return
    }
    if ([int]$entry.priority -ne $ExpectedPriority) {
        Write-Host "FAIL [$Name]: expected priority $ExpectedPriority, got $($entry.priority)"
        $script:failed++
        return
    }
    if ($entry.tags -ne $ExpectedTags) {
        Write-Host "FAIL [$Name]: expected tags '$ExpectedTags', got '$($entry.tags)'"
        $script:failed++
        return
    }
    if ($entry.body -ne $ExpectedBody) {
        Write-Host "FAIL [$Name]: expected body '$ExpectedBody', got '$($entry.body)'"
        $script:failed++
        return
    }
    if ([bool]$entry.auth -ne $ExpectedAuth) {
        Write-Host "FAIL [$Name]: expected auth $ExpectedAuth, got $($entry.auth)"
        $script:failed++
        return
    }

    $script:passed++
}

try {
    # Mapping rows
    Invoke-HookTest -Name 'claude Stop' -Agent 'claude' -FixturePath (Join-Path $fixturesDir 'claude-stop.json') -ExpectedTitle 'Claude Code: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody 'demo-claude'
    Invoke-HookTest -Name 'claude Notification permission_prompt' -Agent 'claude' -FixturePath (Join-Path $fixturesDir 'claude-notification-permission.json') -ExpectedTitle 'Claude Code: Needs you' -ExpectedPriority 4 -ExpectedTags 'raising_hand' -ExpectedBody 'demo-claude'
    Invoke-HookTest -Name 'claude Notification agent_needs_input' -Agent 'claude' -FixturePath (Join-Path $fixturesDir 'claude-notification-input.json') -ExpectedTitle 'Claude Code: Needs you' -ExpectedPriority 4 -ExpectedTags 'raising_hand' -ExpectedBody 'demo-claude'
    Invoke-HookTest -Name 'claude Notification elicitation_dialog' -Agent 'claude' -FixturePath (Join-Path $fixturesDir 'claude-notification-dialog.json') -ExpectedTitle 'Claude Code: Needs you' -ExpectedPriority 4 -ExpectedTags 'raising_hand' -ExpectedBody 'demo-claude'
    Invoke-HookTest -Name 'claude Notification idle_prompt skip' -Agent 'claude' -FixturePath (Join-Path $fixturesDir 'claude-notification-idle.json') -ExpectSend $false
    Invoke-HookTest -Name 'claude unknown event skip' -Agent 'claude' -FixturePath (Join-Path $fixturesDir 'claude-unknown.json') -ExpectSend $false

    Invoke-HookTest -Name 'cursor stop completed' -Agent 'cursor' -FixturePath (Join-Path $fixturesDir 'cursor-stop-completed.json') -ExpectedTitle 'Cursor: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody 'demo-cursor'
    Invoke-HookTest -Name 'cursor stop error' -Agent 'cursor' -FixturePath (Join-Path $fixturesDir 'cursor-stop-error.json') -ExpectedTitle 'Cursor: Error' -ExpectedPriority 4 -ExpectedTags 'x' -ExpectedBody 'win-cursor'
    Invoke-HookTest -Name 'cursor stop aborted skip' -Agent 'cursor' -FixturePath (Join-Path $fixturesDir 'cursor-stop-aborted.json') -ExpectSend $false

    Invoke-HookTest -Name 'grok Stop' -Agent 'grok' -FixturePath (Join-Path $fixturesDir 'grok-stop.json') -ExpectedTitle 'Grok Build: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody 'demo-grok'
    Invoke-HookTest -Name 'grok StopFailure' -Agent 'grok' -FixturePath (Join-Path $fixturesDir 'grok-stop-failure.json') -ExpectedTitle 'Grok Build: Error' -ExpectedPriority 4 -ExpectedTags 'x' -ExpectedBody 'win-grok'
    Invoke-HookTest -Name 'grok Notification' -Agent 'grok' -FixturePath (Join-Path $fixturesDir 'grok-notification.json') -ExpectedTitle 'Grok Build: Needs you' -ExpectedPriority 4 -ExpectedTags 'raising_hand' -ExpectedBody 'demo-grok'

    Invoke-HookTest -Name 'agy Stop done' -Agent 'agy' -FixturePath (Join-Path $fixturesDir 'agy-stop-done.json') -ExpectedTitle 'Antigravity: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody 'win-agy'
    Invoke-HookTest -Name 'agy Stop ERROR' -Agent 'agy' -FixturePath (Join-Path $fixturesDir 'agy-stop-error.json') -ExpectedTitle 'Antigravity: Error' -ExpectedPriority 4 -ExpectedTags 'x' -ExpectedBody 'demo-agy'
    Invoke-HookTest -Name 'agy Stop MAX_INVOCATIONS' -Agent 'agy' -FixturePath (Join-Path $fixturesDir 'agy-stop-max-invocations.json') -ExpectedTitle 'Antigravity: Error' -ExpectedPriority 4 -ExpectedTags 'x' -ExpectedBody 'demo-agy-max'
    Invoke-HookTest -Name 'agy Stop MAX_FORCED_INVOCATIONS' -Agent 'agy' -FixturePath (Join-Path $fixturesDir 'agy-stop-max-forced.json') -ExpectedTitle 'Antigravity: Error' -ExpectedPriority 4 -ExpectedTags 'x' -ExpectedBody 'demo-agy-forced'
    Invoke-HookTest -Name 'agy Stop MAX_TOKEN_BUDGET_EXCEEDED' -Agent 'agy' -FixturePath (Join-Path $fixturesDir 'agy-stop-token-budget.json') -ExpectedTitle 'Antigravity: Error' -ExpectedPriority 4 -ExpectedTags 'x' -ExpectedBody 'demo-agy-budget'

    Invoke-HookTest -Name 'gemini AfterAgent' -Agent 'gemini' -FixturePath (Join-Path $fixturesDir 'gemini-after-agent.json') -ExpectedTitle 'Gemini CLI: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody 'demo-gemini'
    Invoke-HookTest -Name 'gemini Notification' -Agent 'gemini' -FixturePath (Join-Path $fixturesDir 'gemini-notification.json') -ExpectedTitle 'Gemini CLI: Needs you' -ExpectedPriority 4 -ExpectedTags 'raising_hand' -ExpectedBody 'demo-gemini'

    Invoke-HookTest -Name 'codex Stop' -Agent 'codex' -FixturePath (Join-Path $fixturesDir 'codex-stop.json') -ExpectedTitle 'Codex: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody 'demo-codex'
    Invoke-HookTest -Name 'codex PermissionRequest' -Agent 'codex' -FixturePath (Join-Path $fixturesDir 'codex-permission.json') -ExpectedTitle 'Codex: Needs you' -ExpectedPriority 4 -ExpectedTags 'raising_hand' -ExpectedBody 'demo-codex'

    # Unknown agent
    Invoke-HookTest -Name 'unknown agent skip' -Agent 'unknown-bot' -FixturePath (Join-Path $fixturesDir 'claude-stop.json') -ExpectSend $false

    # NTFY_AGENT_SKIP opt-out
    $env:NTFY_AGENT_SKIP = '1'
    Invoke-HookTest -Name 'NTFY_AGENT_SKIP=1 skip' -Agent 'claude' -FixturePath (Join-Path $fixturesDir 'claude-stop.json') -ExpectSend $false
    Remove-Item Env:NTFY_AGENT_SKIP

    # Missing topic
    $env:NTFY_AGENT_CONFIG = $cfgNoTopic
    Invoke-HookTest -Name 'missing topic skip' -Agent 'claude' -FixturePath (Join-Path $fixturesDir 'claude-stop.json') -ExpectSend $false
    $env:NTFY_AGENT_CONFIG = $cfgDefault

    # Idle gate
    $env:NTFY_AGENT_IDLE_SECONDS = '10'
    Invoke-HookTest -Name 'idle below threshold skip' -Agent 'claude' -ExtraArgs @('-Kind', 'done', '-Text', 'idle-test') -ExpectSend $false
    $env:NTFY_AGENT_CONFIG = $cfgIdleZero
    Invoke-HookTest -Name 'idle_seconds 0 sends' -Agent 'claude' -ExtraArgs @('-Kind', 'done', '-Text', 'idle-zero') -ExpectedTitle 'Claude Code: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody 'idle-zero'
    $env:NTFY_AGENT_CONFIG = $cfgDefault
    $env:NTFY_AGENT_IDLE_SECONDS = '200'

    # De-dup: send, then immediately repeat (skipped), then different kind on same session (sent)
    Invoke-HookTest -Name 'dedup initial event sent' -Agent 'agy' -FixturePath (Join-Path $fixturesDir 'dedup-done.json') -ExpectedTitle 'Antigravity: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody 'demo-dedup'
    Invoke-HookTest -Name 'dedup identical event skip' -Agent 'agy' -FixturePath (Join-Path $fixturesDir 'dedup-done.json') -ExpectSend $false
    Invoke-HookTest -Name 'dedup different kind sent' -Agent 'agy' -FixturePath (Join-Path $fixturesDir 'dedup-error.json') -ExpectedTitle 'Antigravity: Error' -ExpectedPriority 4 -ExpectedTags 'x' -ExpectedBody 'demo-dedup'

    # Manual mode with and without text, plus 200-char truncation
    Invoke-HookTest -Name 'manual with text' -Agent 'gemini' -ExtraArgs @('-Kind', 'attention', '-Text', '"hello world"') -ExpectedTitle 'Gemini CLI: Needs you' -ExpectedPriority 4 -ExpectedTags 'raising_hand' -ExpectedBody 'hello world'
    Invoke-HookTest -Name 'manual without text' -Agent 'gemini' -ExtraArgs @('-Kind', 'error') -ExpectedTitle 'Gemini CLI: Error' -ExpectedPriority 4 -ExpectedTags 'x' -ExpectedBody '(no project)'
    $longText = 'a' * 250
    $expected200 = 'a' * 200
    Invoke-HookTest -Name 'manual text truncation 200' -Agent 'agy' -ExtraArgs @('-Kind', 'done', '-Text', $longText) -ExpectedTitle 'Antigravity: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody $expected200

    # token: "file:..."
    $env:NTFY_AGENT_CONFIG = $cfgTokenFile
    Invoke-HookTest -Name 'token file reference' -Agent 'cursor' -ExtraArgs @('-Kind', 'done', '-Text', 'with-auth') -ExpectedTitle 'Cursor: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody 'with-auth' -ExpectedAuth $true
    $env:NTFY_AGENT_CONFIG = $cfgDefault

    # agents filter
    $env:NTFY_AGENT_CONFIG = $cfgAgentsFilter
    Invoke-HookTest -Name 'agents filter skip' -Agent 'cursor' -ExtraArgs @('-Kind', 'done', '-Text', 'filtered') -ExpectSend $false
    Invoke-HookTest -Name 'agents filter allow' -Agent 'claude' -ExtraArgs @('-Kind', 'done', '-Text', 'allowed') -ExpectedTitle 'Claude Code: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody 'allowed'

    # include_title: conversation title appended to the body (opt-in)
    $cfgTitle = Join-Path $testTemp 'config-title.json'
    [System.IO.File]::WriteAllText($cfgTitle, '{"server":"https://ntfy.sh","topic":"my-agents","idle_seconds":120,"include_title":true}', $utf8NoBom)
    $transcript = Join-Path $fixturesDir 'claude-transcript.jsonl'
    $payloadTitle = Join-Path $testTemp 'payload-title.json'
    function Write-ClaudePayload([string]$Session, [string]$Transcript) {
        $obj = [ordered]@{ hook_event_name = 'Stop'; cwd = '/home/user/demo-claude'; session_id = $Session; transcript_path = $Transcript }
        [System.IO.File]::WriteAllText($payloadTitle, ($obj | ConvertTo-Json -Compress), $utf8NoBom)
    }
    # Expected body is "demo-claude <middle dot> Acao no ntfy" with accents, built from char codes so this file stays ASCII
    $expTitleBody = 'demo-claude ' + [char]0x00B7 + ' A' + [char]0x00E7 + [char]0x00E3 + 'o no ntfy'

    $env:NTFY_AGENT_CONFIG = $cfgTitle
    Write-ClaudePayload 'title-1' $transcript
    Invoke-HookTest -Name 'title from transcript' -Agent 'claude' -FixturePath $payloadTitle -ExpectedTitle 'Claude Code: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody $expTitleBody
    Write-ClaudePayload 'title-2' (Join-Path $testTemp 'missing.jsonl')
    Invoke-HookTest -Name 'title missing transcript' -Agent 'claude' -FixturePath $payloadTitle -ExpectedTitle 'Claude Code: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody 'demo-claude'
    $cursorObj = [ordered]@{ hook_event_name = 'stop'; status = 'completed'; workspace_roots = @('/home/user/demo-cursor'); conversation_id = 'title-3'; conversation_title = ('Fix   login ' + ('b' * 100)) }
    [System.IO.File]::WriteAllText($payloadTitle, ($cursorObj | ConvertTo-Json -Compress), $utf8NoBom)
    Invoke-HookTest -Name 'title from payload truncated 80' -Agent 'cursor' -FixturePath $payloadTitle -ExpectedTitle 'Cursor: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody ('demo-cursor ' + [char]0x00B7 + ' Fix login ' + ('b' * 70))
    $env:NTFY_AGENT_INCLUDE_TITLE = '0'
    Write-ClaudePayload 'title-4' $transcript
    Invoke-HookTest -Name 'title env 0 overrides config' -Agent 'claude' -FixturePath $payloadTitle -ExpectedTitle 'Claude Code: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody 'demo-claude'
    $env:NTFY_AGENT_INCLUDE_TITLE = ''
    $env:NTFY_AGENT_CONFIG = $cfgDefault
    Write-ClaudePayload 'title-5' $transcript
    Invoke-HookTest -Name 'title off by default' -Agent 'claude' -FixturePath $payloadTitle -ExpectedTitle 'Claude Code: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody 'demo-claude'
    $env:NTFY_AGENT_INCLUDE_TITLE = '1'
    Write-ClaudePayload 'title-6' $transcript
    Invoke-HookTest -Name 'title env 1 enables' -Agent 'claude' -FixturePath $payloadTitle -ExpectedTitle 'Claude Code: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody $expTitleBody
    Invoke-HookTest -Name 'title not used in manual mode' -Agent 'claude' -ExtraArgs @('-Kind', 'done', '-Text', 'manual-text') -ExpectedTitle 'Claude Code: Done' -ExpectedPriority 3 -ExpectedTags 'white_check_mark' -ExpectedBody 'manual-text'
    $env:NTFY_AGENT_INCLUDE_TITLE = ''
} finally {
    $env:TMP = $origTmp
    $env:TEMP = $origTemp
    $env:TMPDIR = $origTmpDir
    $env:NTFY_AGENT_CONFIG = $origConfig
    $env:NTFY_AGENT_DRYRUN = $origDryrun
    $env:NTFY_AGENT_IDLE_SECONDS = $origIdle
    $env:NTFY_AGENT_SERVER = $origServer
    $env:NTFY_AGENT_TOPIC = $origTopic
    $env:NTFY_AGENT_TOKEN = $origToken
    $env:NTFY_AGENT_IDLE = $origIdleEnv
    if (Test-Path -LiteralPath $testTemp) {
        Remove-Item -LiteralPath $testTemp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "PowerShell tests: $($script:passed) passed, $($script:failed) failed"
if ($script:failed -gt 0) {
    exit 1
}
exit 0
