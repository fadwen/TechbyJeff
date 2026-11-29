#requires -Version 7.0
<#
.SYNOPSIS
    Emails a newly published post to the opted-in contacts on the SES contact list.

.DESCRIPTION
    Runs from .github/workflows/deploy.yml after a push that publishes a post for the
    first time, and from newsletter-test.yml by hand. The subscriber list, the
    unsubscribe link and the one-click unsubscribe headers all belong to SES: this
    script sends with ListManagementOptions, which is what makes SES add them.

    Every SES call goes through the AWS CLI, so the script needs no modules, the same
    as the other scripts here. AWS credentials and Region come from the environment the caller
    sets up (aws-actions/configure-aws-credentials in CI, a CLI profile locally).

    Idempotency lives on each contact, as a map of recent posts to their state in its
    AttributesData: "posts": {"slug-a":"sent","slug-b":"sending"}. A map, not a single
    last post, because one push can publish two posts and a re-run must find both.

    SES refuses AttributesData over 1,000 characters, so the map is trimmed by size,
    oldest post first, to stay well under that. It holds roughly the last ten posts,
    fewer when slugs are long. That is the window in which a post cannot be sent to
    the same contact twice; sending an older post again by hand can reach people who
    already had it.

    Before sending, the script records the post as 'sending'; after SES accepts it,
    'sent'. Only a definite SES error response records 'failed', the one state a later
    run retries. Anything uncertain -- no response, a timeout, or a send that worked
    but could not be recorded -- stays at 'sending', which is reported and never
    retried: one missed email is better than a duplicate.

    The script exits 1 when anything it meant to send did not go out: a refusal, an
    unknown outcome, a contact it could not read, a post that never came up on the
    site. Posts it skips on purpose (too old, email: false) are warnings and exit 0.
    The deploy's email job fails on exit 1, and the next run's search for new posts
    starts from the last run that succeeded, so it picks the post up again.

    It sends every slug it is given. The bulk-push guard is not here but in the
    deploy's search for new posts (newly_published_by_push in lib/published.sh),
    because it has to count each push on its own and only git can tell them apart.

.PARAMETER Slug
    Post slugs, the filenames under content/posts without .md.

.PARAMETER Mode
    off: send nothing. self: send only to NEWSLETTER_TEST_ADDRESS, which must itself be
    an opted-in contact. live: send to every opted-in contact.

.PARAMETER SkipAgeCheck
    Allow a post older than MaxAgeDays. For newsletter-test.yml in self mode, which
    re-sends an already-live post to yourself; the deploy path and a live send by
    hand never set it.

.EXAMPLE
    # Dry run against the real list: every read, no send, no marker write.
    $env:AWS_PROFILE = 'example-blog'
    pwsh scripts/Send-PostEmail.ps1 -Slug some-post -Mode self -SkipAgeCheck -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string[]] $Slug,
    [ValidateSet('off', 'self', 'live')] [string] $Mode = 'off',
    [string] $Site = 'https://www.example.com',
    [string] $Region = 'us-west-2',
    [string] $List = 'blog',
    [string] $Topic = 'new-posts',
    [int] $MaxAgeDays = 14,
    [switch] $SkipAgeCheck,
    # Pause after each send. The SES sandbox allows one a second.
    [int] $PaceMs = 1100,
    # How long to wait for a post to answer 200 on the site before giving up on it.
    [int] $WaitSeconds = 300,
    # Write <slug>.html and <slug>.txt here instead of sending, to see what readers get.
    # Needs no AWS access. The unsubscribe placeholder is left unfilled, as SES fills it.
    [string] $PreviewDir
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib' 'FrontMatter.ps1')
. (Join-Path $PSScriptRoot 'lib' 'Ses.ps1')

$RepoRoot = Split-Path -Parent $PSScriptRoot
$PostsDir = Join-Path $RepoRoot 'content' 'posts'
$From = 'Example Blog <news@example.com>'
# How many recent posts each contact remembers, at most. The deploy only sends posts
# from the last 14 days, so this only has to outlast a re-run.
$KeepPosts = 20
# SES refuses AttributesData over 1,000 characters ("Attributes must be valid JSON and
# it can contain up to 1000 characters", measured on the live list, 29 November 2026).
# A refused write is a contact the script can no longer record a send for, so it would
# stop mailing them. Everything this script writes is cut to fit this budget instead.
# The gap up to 1,000 is room for what the signup Functions add to the same contact
# (source, confirmNonce, confirmSentAt, confirmedAt: about 150 characters).
$AttributeBudget = 850
# When trimming for size, posts go oldest first down to this many before lastError is
# given up, and only then the rest, down to the post being recorded.
$KeepPostsOverError = 5
# lastError is a note for whoever reads the contact. The full sentence is in the log.
$MaxErrorChars = 150
$ConfigurationSet = 'blog-posts'
$InActions = [bool]$env:GITHUB_ACTIONS

# ---- output -------------------------------------------------------------------------

function Write-Note {
    param([ValidateSet('notice', 'warning', 'error')] [string] $Level, [string] $Message)
    if ($InActions) { Write-Output "::${Level}::$Message" }
    else { Write-Host "[$Level] $Message" -ForegroundColor @{ notice = 'Cyan'; warning = 'Yellow'; error = 'Red' }[$Level] }
}

$Summary = [System.Collections.Generic.List[string]]::new()
function Add-Summary([string] $Line) { $Summary.Add($Line); Write-Host $Line }

# ---- SES through the AWS CLI (Invoke-Ses and friends are in lib/Ses.ps1) ------------

function Get-Recipient {
    $filter = @{ FilteredStatus = 'OPT_IN'; TopicFilter = @{ TopicName = $Topic; UseDefaultIfPreferenceUnavailable = $false } }
    $all = @(Get-SesContactList -Filter $filter |
            Where-Object { -not ($_.PSObject.Properties['UnsubscribeAll'] -and $_.UnsubscribeAll) } |
            ForEach-Object { $_.EmailAddress })
    if ($Mode -ne 'self') { return $all }
    $test = [string]$env:NEWSLETTER_TEST_ADDRESS
    if ([string]::IsNullOrWhiteSpace($test)) { throw 'Mode self needs NEWSLETTER_TEST_ADDRESS.' }
    return @($all | Where-Object { $_ -ieq $test })
}

function Get-ContactAttribute([string] $Email) {
    $c = Invoke-Ses 'get-contact' @{ ContactListName = $List; EmailAddress = $Email }
    $raw = if ($c -and $c.PSObject.Properties['AttributesData']) { [string]$c.AttributesData } else { '' }
    return ConvertFrom-SesAttribute $raw
}

function Get-PostState([System.Collections.IDictionary] $Attributes, [string] $PostSlug) {
    if ($Attributes.Contains('posts') -and $Attributes['posts'] -is [System.Collections.IDictionary] -and $Attributes['posts'].Contains($PostSlug)) {
        return [string]$Attributes['posts'][$PostSlug]
    }
    return $null
}

function Set-PostState([string] $Email, [System.Collections.IDictionary] $Attributes, [string] $PostSlug, [string] $State, [string] $ErrorText) {
    # Rebuild the map with this post moved to the end, so the oldest entries are the
    # ones trimmed. Every other post's state is carried over untouched.
    $posts = [ordered]@{}
    if ($Attributes.Contains('posts') -and $Attributes['posts'] -is [System.Collections.IDictionary]) {
        foreach ($k in @($Attributes['posts'].Keys)) { if ($k -ne $PostSlug) { $posts[$k] = $Attributes['posts'][$k] } }
    }
    $posts[$PostSlug] = $State
    while ($posts.Count -gt $KeepPosts) { $posts.RemoveAt(0) }
    $Attributes['posts'] = $posts
    $Attributes['postsUpdatedAt'] = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    if ($ErrorText) {
        # The start of SES's sentence names the error and the end says what was denied,
        # so when it is too long the middle is what goes.
        $note = Get-SesErrorText $ErrorText 2000 $Email
        if ($note.Length -gt $MaxErrorChars) {
            $head = [int]($MaxErrorChars * 0.4); $tail = $MaxErrorChars - $head - 3
            $note = $note.Substring(0, $head) + '...' + $note.Substring($note.Length - $tail)
        }
        $Attributes['lastError'] = "${PostSlug}: $note"
    }
    elseif ($State -eq 'sent' -and $Attributes.Contains('lastError') -and ([string]$Attributes['lastError']).StartsWith("${PostSlug}: ")) {
        $Attributes.Remove('lastError')
    }
    # Fit the budget. $posts is the same object as $Attributes['posts'], and the post
    # being recorded is its last entry, so it is never the one removed.
    $json = $Attributes | ConvertTo-Json -Compress -Depth 4
    while ($json.Length -gt $AttributeBudget) {
        if ($posts.Count -gt $KeepPostsOverError) { $posts.RemoveAt(0) }
        elseif ($Attributes.Contains('lastError')) { $Attributes.Remove('lastError') }
        elseif ($posts.Count -gt 1) { $posts.RemoveAt(0) }
        else { break }   # what is left is not this script's to remove; SES decides
        $json = $Attributes | ConvertTo-Json -Compress -Depth 4
    }

    # No TopicPreferences in this call, on purpose. UpdateContact leaves the subscription
    # as it is when they are left out, so recording a send cannot undo an unsubscribe
    # that landed mid-run. AWS's note on UpdateContact reads the other way; this was
    # checked on the live list on 29 November 2026 (an update with only AttributesData
    # left the contact OPT_IN). If sends ever stop reaching people, check it again:
    # get-contact on the test address after a self send must still show OPT_IN.
    Invoke-Ses 'update-contact' @{
        ContactListName = $List
        EmailAddress    = $Email
        AttributesData  = $json
    } | Out-Null
}

# True only when SES itself answered with an error, which means it did not take the
# message, so a later run may safely retry. Server-side failures are left out: SES may
# have taken the message before failing. A timeout or a dropped connection has no
# "An error occurred (...)" at all, and is treated the same way: outcome unknown.
function Test-SesRejected([string] $Message) {
    if ($Message -notmatch 'An error occurred \((?<code>[A-Za-z]+)\)') { return $false }
    return $Matches['code'] -notmatch '^(Internal|ServiceUnavailable)'
}

# ---- the email ----------------------------------------------------------------------

function Format-PostText($Post) {
    @"
$($Post.Title)

$($Post.Summary)

Read it: $($Post.Url)

--
You get this because you asked for an email when Example Blog publishes.
Unsubscribe: {{amazonSESUnsubscribeUrl}}
"@
}

function Format-PostHtml($Post) {
    $e = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $title = & $e $Post.Title
    $summary = & $e $Post.Summary
    $url = & $e $Post.Url
    $cover = if ($Post.CoverUrl) {
        "<a href=`"$url`"><img src=`"$(& $e $Post.CoverUrl)`" width=`"600`" alt=`"$(& $e $Post.CoverAlt)`" style=`"display:block;width:100%;max-width:600px;height:auto;border:0;border-radius:6px;`"></a>"
    } else { '' }
    @"
<!DOCTYPE html>
<html lang="en">
<head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>$title</title></head>
<body style="margin:0;padding:0;background:#f4f4f5;">
<span style="display:none;max-height:0;overflow:hidden;opacity:0;">$summary</span>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f4f4f5;">
<tr><td align="center" style="padding:24px 12px;">
<table role="presentation" width="600" cellpadding="0" cellspacing="0" style="max-width:600px;width:100%;background:#ffffff;border-radius:8px;font-family:-apple-system,Segoe UI,Roboto,Helvetica,Arial,sans-serif;color:#1f2328;">
<tr><td style="padding:24px 24px 0;">$cover</td></tr>
<tr><td style="padding:20px 24px 0;font-size:22px;line-height:1.3;font-weight:600;"><a href="$url" style="color:#1f2328;text-decoration:none;">$title</a></td></tr>
<tr><td style="padding:12px 24px 0;font-size:16px;line-height:1.55;">$summary</td></tr>
<tr><td style="padding:20px 24px 28px;"><a href="$url" style="display:inline-block;padding:10px 18px;background:#846d8f;color:#ffffff;text-decoration:none;border-radius:6px;font-size:15px;font-weight:600;">Read the post</a></td></tr>
</table>
<p style="max-width:600px;margin:16px auto 0;font-family:-apple-system,Segoe UI,Roboto,Helvetica,Arial,sans-serif;font-size:12px;line-height:1.5;color:#6e7781;">
You get this because you asked for an email when Example Blog publishes.
<a href="{{amazonSESUnsubscribeUrl}}" style="color:#6e7781;">Unsubscribe</a>
</p>
</td></tr>
</table>
</body>
</html>
"@
}

function Send-PostMail([string] $To, $Post) {
    # -NoRetry: the CLI must not send this twice on its own. See Invoke-Ses.
    $result = Invoke-Ses 'send-email' -NoRetry -Request @{
        FromEmailAddress      = $From
        Destination           = @{ ToAddresses = @($To) }
        ConfigurationSetName  = $ConfigurationSet
        # This is what makes SES add List-Unsubscribe and List-Unsubscribe-Post and fill
        # {{amazonSESUnsubscribeUrl}}. It only does so for a single-recipient send.
        ListManagementOptions = @{ ContactListName = $List; TopicName = $Topic }
        Content               = @{ Simple = @{
                Subject = @{ Data = $Post.Title; Charset = 'UTF-8' }
                Body    = @{
                    Text = @{ Data = (Format-PostText $Post); Charset = 'UTF-8' }
                    Html = @{ Data = (Format-PostHtml $Post); Charset = 'UTF-8' }
                }
            }
        }
    }
    return $result.MessageId
}

# ---- one post -----------------------------------------------------------------------

function Get-Post([string] $PostSlug) {
    if ($PostSlug -notmatch '^[a-z0-9-]+$') { Write-Note warning "Skipping '$PostSlug': not a post slug."; return $null }
    $path = Join-Path $PostsDir "$PostSlug.md"
    if (-not (Test-Path -LiteralPath $path)) { Write-Note warning "Skipping '$PostSlug': content/posts/$PostSlug.md does not exist."; return $null }
    $fm = Read-PostFrontMatter -Path $path
    if (-not $fm) { Write-Note warning "Skipping '$PostSlug': its front matter could not be read."; return $null }

    $get = { param($k) if ($fm.Contains($k)) { $fm[$k] } else { $null } }
    if ([string](& $get 'draft') -ne 'false') { Write-Note warning "Skipping '$PostSlug': it is not published (draft is not false)."; return $null }
    if ([string](& $get 'email') -eq 'false') { Write-Note notice "Skipping '$PostSlug': its front matter sets email: false."; return $null }

    $title = [string](& $get 'title'); $summary = [string](& $get 'summary')
    if ([string]::IsNullOrWhiteSpace($title) -or [string]::IsNullOrWhiteSpace($summary)) {
        Write-Note warning "Skipping '$PostSlug': it has no title or summary to put in the email."; return $null
    }

    $date = [datetimeoffset]::MinValue
    if (-not [datetimeoffset]::TryParse([string](& $get 'date'), [ref] $date)) { Write-Note warning "Skipping '$PostSlug': its date does not parse."; return $null }
    $age = [datetimeoffset]::UtcNow - $date
    if (-not $SkipAgeCheck -and $age.TotalDays -gt $MaxAgeDays) {
        # A renamed slug looks like a brand-new file to the deploy's git diff, and a
        # backdated post is not news. Either way, mailing it would surprise people.
        Write-Note warning "Skipping '$PostSlug': it is dated $($date.ToString('yyyy-MM-dd')), more than $MaxAgeDays days ago. A renamed or backdated post is not a new one."
        return $null
    }

    $cover = & $get 'cover'
    $coverUrl = $null; $coverAlt = ''
    if ($cover -is [System.Collections.IDictionary] -and $cover.Contains('image') -and $cover['image']) {
        $img = [string]$cover['image']
        $coverUrl = if ($img -match '^https?://') { $img } else { $Site.TrimEnd('/') + '/' + $img.TrimStart('/') }
        if ($cover.Contains('alt')) { $coverAlt = [string]$cover['alt'] }
    }

    return [pscustomobject]@{
        Slug     = $PostSlug
        Title    = $title
        Summary  = $summary
        Url      = "$($Site.TrimEnd('/'))/$PostSlug/"
        CoverUrl = $coverUrl
        CoverAlt = $coverAlt
    }
}

function Wait-PostLive($Post) {
    # SWA has usually finished by the time this step runs, but a reader clicking into a
    # 404 is the worst first impression, so check rather than assume.
    $deadline = [datetime]::UtcNow.AddSeconds($WaitSeconds)
    do {
        try {
            $r = Invoke-WebRequest -Uri $Post.Url -Method Head -SkipHttpErrorCheck -MaximumRedirection 3 -TimeoutSec 20
            if ($r.StatusCode -eq 200) { return $true }
            Write-Host "  $($Post.Url) answered $($r.StatusCode); waiting."
        }
        catch { Write-Host "  $($Post.Url) not reachable yet: $($_.Exception.Message)" }
        Start-Sleep -Seconds 15
    } while ([datetime]::UtcNow -lt $deadline)
    return $false
}

# ---- run ----------------------------------------------------------------------------

$slugs = @($Slug | ForEach-Object { $_ -split '\s+' } | Where-Object { $_ })
if ($PreviewDir) {
    $null = New-Item -ItemType Directory -Force -Path $PreviewDir
    foreach ($s in $slugs) {
        $post = Get-Post $s
        if (-not $post) { continue }
        Format-PostHtml $post | Set-Content -LiteralPath (Join-Path $PreviewDir "$s.html") -Encoding utf8
        Format-PostText $post | Set-Content -LiteralPath (Join-Path $PreviewDir "$s.txt") -Encoding utf8
        Write-Host "Preview of '$s' written to $PreviewDir (subject: $($post.Title))"
    }
    exit 0
}
if ($Mode -eq 'off') { Write-Note notice "NEWSLETTER_MODE is off; not sending $($slugs -join ', ')."; exit 0 }
if ($slugs.Count -eq 0) { Write-Note notice 'No posts to send.'; exit 0 }

$dry = $WhatIfPreference
Add-Summary "### New-post email ($Mode$(if ($dry) { ', dry run' }))"
$failed = 0

try {
    foreach ($s in $slugs) {
        $post = Get-Post $s
        if (-not $post) { continue }
        Add-Summary "**$($post.Title)** - $($post.Url)"

        if (-not $dry -and -not (Wait-PostLive $post)) {
            $failed++
            Write-Note error "Not sending '$s': $($post.Url) did not return 200 within $WaitSeconds seconds. A later run will try again."
            Add-Summary '- not sent: the post was not live'
            continue
        }

        $recipients = @(Get-Recipient)
        if ($recipients.Count -eq 0) {
            Write-Note warning "No opted-in recipients for mode '$Mode'$(if ($Mode -eq 'self') { '; is NEWSLETTER_TEST_ADDRESS an opted-in contact on the list?' })."
            Add-Summary '- no opted-in recipients'
            continue
        }

        $sent = 0; $skipped = 0; $stuck = 0; $unknown = 0; $refused = 0; $unread = 0
        foreach ($to in $recipients) {
            # Never log the address: errors go on the contact, the log gets a count, and
            # the address is cut out of any SES sentence that quotes it back.
            $short = { param($m) Get-SesErrorText ([string]$m) 500 $to }

            # Read fresh for every post, so the second post of a push sees the first's
            # state. One contact that cannot be read must not stop the rest of the list.
            try { $attrs = Get-ContactAttribute $to }
            catch {
                $unread++; $failed++
                Write-Note error "Could not read a recipient's record for '$s', so it was not sent to them; a later run will retry: $(& $short $_.Exception.Message)"
                continue
            }

            $state = Get-PostState $attrs $s
            if ($state -eq 'sent') { $skipped++; continue }
            if ($state -eq 'sending') {
                # An earlier run recorded 'sending' and never learned the outcome. SES may
                # have taken it, so leave it: a duplicate is worse than a gap.
                $stuck++; Write-Note warning "A recipient of '$s' was left at 'sending' by an earlier run and was not retried."
                continue
            }
            # No state, or 'failed' (SES refused it before): safe to send.

            if (-not $PSCmdlet.ShouldProcess("one recipient", "send '$s'")) { $sent++; continue }

            try { Set-PostState $to $attrs $s 'sending' $null }
            catch {
                $unread++; $failed++
                Write-Note error "Could not record '$s' as sending, so it was not sent; a later run will retry: $(& $short $_.Exception.Message)"
                continue
            }

            try { $id = Send-PostMail $to $post }
            catch {
                $msg = $_.Exception.Message
                if (Test-SesRejected $msg) {
                    $refused++; $failed++
                    Write-Note error "SES refused a send of '$s'; a later run will retry it: $(& $short $msg)"
                    try { Set-PostState $to $attrs $s 'failed' $msg }
                    catch { Write-Note warning "Could not record that refusal, so that recipient stays at 'sending' and will not be retried: $(& $short $_.Exception.Message)" }
                }
                else {
                    $unknown++; $failed++
                    Write-Note warning "A send of '$s' got no clear answer from SES, so it may have been delivered. Left at 'sending' and not retried: $(& $short $msg)"
                }
                Start-Sleep -Milliseconds $PaceMs
                continue
            }

            $sent++
            Write-Host "  sent ($id)"
            try { Set-PostState $to $attrs $s 'sent' $null }
            catch { Write-Note warning "Sent '$s' ($id) but could not record it. Left at 'sending', so it will not be sent again: $(& $short $_.Exception.Message)" }
            Start-Sleep -Milliseconds $PaceMs   # the sandbox allows 1 send a second; harmless after
        }
        Add-Summary "- $(if ($dry) { 'would send' } else { 'sent' }): $sent, already sent: $skipped, refused: $refused, not attempted: $unread, left at sending: $stuck, outcome unknown: $unknown, recipients: $($recipients.Count)"
    }
}
catch {
    # Anything that stops the run outright, such as the contact list not listing. The
    # contacts already handled keep their state, so a later run carries on from here.
    $failed++
    Write-Note error "The send stopped early: $(Get-SesErrorText ([string]$_.Exception.Message))"
    Add-Summary '- stopped early; see the log'
}
finally {
    # -WhatIf:$false, or a -WhatIf run would skip writing the summary it exists to show.
    if ($InActions -and $env:GITHUB_STEP_SUMMARY) { $Summary | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -WhatIf:$false }
}

if ($failed -gt 0) { exit 1 }
exit 0
