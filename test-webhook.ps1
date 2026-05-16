# =============================================================================
# AI Meeting Notes Generator - Webhook Test Script
# =============================================================================
# Sends a sample meeting transcript to the n8n webhook and prints the response.
#
# NOTE: This uses the TEST URL (/webhook-test/...).
# The test URL only works while the n8n editor is open AND you have clicked
# "Listen for Test Event" on the webhook node. Each click captures ONE request.
#
# For 24/7 production use, swap the URL to:
#   https://fahad012.app.n8n.cloud/webhook/meeting-notes
# (note: /webhook/ instead of /webhook-test/)
# =============================================================================

param(
    [string]$WebhookUrl = "https://fahad012.app.n8n.cloud/webhook-test/meeting-notes",
    [string]$Transcript = $null,
    [string]$TranscriptFile = $null,
    [string]$Email = $null,
    [string]$Subject = $null,
    [string]$OutDir = (Join-Path $PSScriptRoot "output")
)

# --- Sample transcript (used if no -Transcript or -TranscriptFile is given) ---
$defaultTranscript = @"
Meeting started at 10:00 AM. Attendees: John, Sarah, Mike, and Priya.

John opened by saying the UI redesign must be completed by Friday because the
demo with the client is scheduled for next Monday. Sarah confirmed she will
prepare the database migration script and have it ready for review by Wednesday.

Mike raised a concern about API rate limits on the third-party payment provider.
The team decided to move to the enterprise plan starting next quarter.

Priya will draft the release notes by Thursday. Sarah will run the migration on
staging Friday evening. John agreed to coordinate with the client and send the
final demo schedule by end of day.

Decisions:
- Move to enterprise plan for payment provider next quarter
- Migration runs on staging Friday, production the following Monday
- Demo is locked in for next Monday at 2 PM
"@

# --- Decide which transcript to send ---
if ($TranscriptFile) {
    if (-not (Test-Path $TranscriptFile)) {
        Write-Host "ERROR: Transcript file not found: $TranscriptFile" -ForegroundColor Red
        exit 1
    }
    $transcriptText = Get-Content -Path $TranscriptFile -Raw
    Write-Host "Using transcript from file: $TranscriptFile" -ForegroundColor Cyan
}
elseif ($Transcript) {
    $transcriptText = $Transcript
    Write-Host "Using transcript from -Transcript argument" -ForegroundColor Cyan
}
else {
    $transcriptText = $defaultTranscript
    Write-Host "Using built-in sample transcript" -ForegroundColor Cyan
}

# --- Build request body ---
$bodyObject = @{ transcript = $transcriptText }
if ($Email)   { $bodyObject.email   = $Email }
if ($Subject) { $bodyObject.subject = $Subject }
$bodyJson = $bodyObject | ConvertTo-Json -Depth 5 -Compress

Write-Host ""
Write-Host "==> POST $WebhookUrl" -ForegroundColor Yellow
Write-Host "    Transcript length: $($transcriptText.Length) characters"
if ($Email)   { Write-Host "    Email recipient:   $Email" }
if ($Subject) { Write-Host "    Email subject:     $Subject" }
Write-Host ""

# --- Send the request ---
$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$response  = $null
$errorInfo = $null

try {
    $response = Invoke-RestMethod `
        -Uri $WebhookUrl `
        -Method Post `
        -ContentType "application/json; charset=utf-8" `
        -Body $bodyJson `
        -TimeoutSec 120 `
        -ErrorAction Stop
}
catch {
    $errorInfo = $_
}

$stopwatch.Stop()
$elapsed = [math]::Round($stopwatch.Elapsed.TotalSeconds, 2)

# --- Handle errors ---
if ($errorInfo) {
    Write-Host "REQUEST FAILED after $elapsed s" -ForegroundColor Red
    Write-Host ""
    Write-Host "Error: $($errorInfo.Exception.Message)" -ForegroundColor Red

    if ($errorInfo.Exception.Response) {
        $statusCode = [int]$errorInfo.Exception.Response.StatusCode
        Write-Host "Status code: $statusCode" -ForegroundColor Red

        try {
            $stream  = $errorInfo.Exception.Response.GetResponseStream()
            $reader  = New-Object System.IO.StreamReader($stream)
            $errBody = $reader.ReadToEnd()
            if ($errBody) {
                Write-Host ""
                Write-Host "Response body:" -ForegroundColor Red
                Write-Host $errBody
            }
        } catch { }
    }

    Write-Host ""
    Write-Host "Common causes:" -ForegroundColor Yellow
    Write-Host "  - 404: workflow not Active, OR you are using /webhook-test/ without"
    Write-Host "         clicking 'Listen for Test Event' in the n8n editor first."
    Write-Host "  - 401: Groq credential is missing or the Bearer key is wrong."
    Write-Host "  - 500: AI call failed; open Executions tab in n8n to inspect."
    exit 1
}

# --- Success: print result ---
Write-Host "SUCCESS in $elapsed s" -ForegroundColor Green
Write-Host ""

# --- Save response to disk ---
if (-not (Test-Path $OutDir)) {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
}
$timestamp = Get-Date -Format "yyyy-MM-dd_HHmmss"
$jsonPath  = Join-Path $OutDir "meeting-notes_$timestamp.json"
$txtPath   = Join-Path $OutDir "meeting-notes_$timestamp.txt"

$response | ConvertTo-Json -Depth 10 | Out-File -FilePath $jsonPath -Encoding utf8
Write-Host "Saved JSON   -> $jsonPath" -ForegroundColor Green

Write-Host ""
Write-Host "----- Raw JSON response -----" -ForegroundColor DarkGray
$response | ConvertTo-Json -Depth 10
Write-Host "----- End raw JSON -----" -ForegroundColor DarkGray
Write-Host ""

# --- Pretty summary ---
if ($response.success -and $response.data) {
    $d = $response.data
    $s = $response.stats

    Write-Host ("=" * 70) -ForegroundColor DarkCyan
    Write-Host (" " + $d.meeting_title) -ForegroundColor White
    if ($d.meeting_date) { Write-Host (" " + $d.meeting_date) -ForegroundColor DarkGray }
    Write-Host ("=" * 70) -ForegroundColor DarkCyan
    Write-Host ""

    if ($s) {
        Write-Host ("Attendees: {0}  |  Topics: {1}  |  Decisions: {2}  |  Actions: {3}  |  High-Pri: {4}" -f `
            $s.attendee_count, $s.topic_count, $s.decision_count, $s.action_item_count, $s.high_priority) `
            -ForegroundColor DarkGray
        Write-Host ""
    }

    if ($d.attendees -and $d.attendees.Count -gt 0) {
        Write-Host "ATTENDEES" -ForegroundColor Cyan
        Write-Host ("  " + ($d.attendees -join ", "))
        Write-Host ""
    }

    if ($d.executive_summary) {
        Write-Host "EXECUTIVE SUMMARY" -ForegroundColor Cyan
        Write-Host ("  " + $d.executive_summary)
        Write-Host ""
    }

    if ($d.key_topics -and $d.key_topics.Count -gt 0) {
        Write-Host "KEY DISCUSSION TOPICS" -ForegroundColor Cyan
        $i = 1
        foreach ($t in $d.key_topics) {
            Write-Host ("  {0}. {1}" -f $i, $t.topic) -ForegroundColor White
            if ($t.details)  { Write-Host ("     " + $t.details) }
            if ($t.speakers -and $t.speakers.Count -gt 0) {
                Write-Host ("     Speakers: " + ($t.speakers -join ", ")) -ForegroundColor DarkGray
            }
            Write-Host ""
            $i++
        }
    }

    if ($d.decisions -and $d.decisions.Count -gt 0) {
        Write-Host "DECISIONS" -ForegroundColor Cyan
        foreach ($x in $d.decisions) {
            Write-Host ("  - " + $x.decision) -ForegroundColor White
            if ($x.rationale) { Write-Host ("    Rationale: " + $x.rationale) -ForegroundColor DarkGray }
            if ($x.owner)     { Write-Host ("    Owner: " + $x.owner) -ForegroundColor DarkGray }
        }
        Write-Host ""
    }

    if ($d.action_items -and $d.action_items.Count -gt 0) {
        Write-Host "ACTION ITEMS (sorted by priority)" -ForegroundColor Cyan
        foreach ($a in $d.action_items) {
            $owner    = if ($a.owner)    { $a.owner }    else { "unassigned" }
            $deadline = if ($a.deadline) { $a.deadline } else { "no deadline" }
            $color    = switch ($a.priority) { "high" { "Red" } "low" { "Green" } default { "Yellow" } }
            Write-Host ("  [{0}] " -f $a.priority.ToUpper()) -ForegroundColor $color -NoNewline
            Write-Host ("{0}" -f $a.task)
            Write-Host ("        Owner: $owner   |   Deadline: $deadline") -ForegroundColor DarkGray
        }
        Write-Host ""
    }

    if ($d.risks_and_blockers -and $d.risks_and_blockers.Count -gt 0) {
        Write-Host "RISKS & BLOCKERS" -ForegroundColor Red
        foreach ($r in $d.risks_and_blockers) { Write-Host "  ! $r" -ForegroundColor Red }
        Write-Host ""
    }

    if ($d.open_questions -and $d.open_questions.Count -gt 0) {
        Write-Host "OPEN QUESTIONS" -ForegroundColor Yellow
        foreach ($q in $d.open_questions) { Write-Host "  ? $q" }
        Write-Host ""
    }

    if ($d.next_steps) {
        Write-Host "NEXT STEPS" -ForegroundColor Cyan
        Write-Host ("  " + $d.next_steps)
        Write-Host ""
    }

    if ($d.next_meeting) {
        Write-Host "NEXT MEETING" -ForegroundColor Cyan
        Write-Host ("  " + $d.next_meeting)
        Write-Host ""
    }

    if ($response.email_sent) {
        Write-Host ("Email sent to: " + $response.email_to) -ForegroundColor Green
    }

    if ($response.generated_at) {
        Write-Host ("Generated at: " + $response.generated_at) -ForegroundColor DarkGray
    }

    # --- Save a human-readable .txt version too ---
    $lines = @()
    $lines += ("=" * 70)
    $lines += " " + $d.meeting_title
    if ($d.meeting_date) { $lines += " " + $d.meeting_date }
    $lines += ("=" * 70)
    $lines += ""

    if ($d.attendees -and $d.attendees.Count -gt 0) {
        $lines += "ATTENDEES"
        $lines += "---------"
        $lines += "  " + ($d.attendees -join ", ")
        $lines += ""
    }

    if ($d.executive_summary) {
        $lines += "EXECUTIVE SUMMARY"
        $lines += "-----------------"
        $lines += $d.executive_summary
        $lines += ""
    }

    if ($d.key_topics -and $d.key_topics.Count -gt 0) {
        $lines += "KEY DISCUSSION TOPICS"
        $lines += "---------------------"
        $i = 1
        foreach ($t in $d.key_topics) {
            $lines += "  $i. $($t.topic)"
            if ($t.details)  { $lines += "     $($t.details)" }
            if ($t.speakers -and $t.speakers.Count -gt 0) {
                $lines += "     Speakers: " + ($t.speakers -join ", ")
            }
            $lines += ""
            $i++
        }
    }

    if ($d.decisions -and $d.decisions.Count -gt 0) {
        $lines += "DECISIONS"
        $lines += "---------"
        foreach ($x in $d.decisions) {
            $lines += "  - $($x.decision)"
            if ($x.rationale) { $lines += "    Rationale: $($x.rationale)" }
            if ($x.owner)     { $lines += "    Owner: $($x.owner)" }
        }
        $lines += ""
    }

    if ($d.action_items -and $d.action_items.Count -gt 0) {
        $lines += "ACTION ITEMS"
        $lines += "------------"
        foreach ($a in $d.action_items) {
            $owner    = if ($a.owner)    { $a.owner }    else { "unassigned" }
            $deadline = if ($a.deadline) { $a.deadline } else { "no deadline" }
            $lines += ("  [{0}] {1}" -f $a.priority.ToUpper().PadRight(6), $a.task)
            $lines += "         Owner: $owner   |   Deadline: $deadline"
        }
        $lines += ""
    }

    if ($d.risks_and_blockers -and $d.risks_and_blockers.Count -gt 0) {
        $lines += "RISKS & BLOCKERS"
        $lines += "----------------"
        foreach ($r in $d.risks_and_blockers) { $lines += "  ! $r" }
        $lines += ""
    }

    if ($d.open_questions -and $d.open_questions.Count -gt 0) {
        $lines += "OPEN QUESTIONS"
        $lines += "--------------"
        foreach ($q in $d.open_questions) { $lines += "  ? $q" }
        $lines += ""
    }

    if ($d.next_steps) {
        $lines += "NEXT STEPS"
        $lines += "----------"
        $lines += $d.next_steps
        $lines += ""
    }

    if ($d.next_meeting) {
        $lines += "NEXT MEETING"
        $lines += "------------"
        $lines += $d.next_meeting
        $lines += ""
    }

    $lines += ("=" * 70)
    $lines += "Generated: $($response.generated_at)"
    if ($response.email_sent) { $lines += "Email sent to: $($response.email_to)" }

    $lines -join "`r`n" | Out-File -FilePath $txtPath -Encoding utf8
    Write-Host "Saved Text   -> $txtPath" -ForegroundColor Green
}
elseif (-not $response.success) {
    Write-Host "Workflow returned an error response:" -ForegroundColor Yellow
    Write-Host "  message: $($response.message)"
    Write-Host "  code:    $($response.code)"
}
