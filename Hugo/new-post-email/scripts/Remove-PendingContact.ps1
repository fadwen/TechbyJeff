#requires -Version 7.0
<#
.SYNOPSIS
    Deletes signups that were never confirmed from the SES contact list.

.DESCRIPTION
    /api/subscribe saves an address as a pending contact before its owner has agreed to
    anything, and a confirm link works for 48 hours. A pending contact older than that
    is an address nobody consented to keep, whether it was a typo, a change of mind or
    a bot. This removes them. Run by newsletter-prune.yml, or by hand.

    A contact is deleted only when every one of these holds:
      - it has no preference recorded for the topic at all. Opting in or unsubscribing
        each record one, so subscribers and people who unsubscribed are never touched;
      - UnsubscribeAll is not set;
      - its attributes have no confirmedAt and no posts, so it was never confirmed
        and never mailed;
      - its attributes say it came from the form (source is 'form', or absent);
      - SES last changed it more than OlderThanDays ago. A new signup attempt changes
        it, which restarts the clock.
    Anything the script cannot read or is unsure of is kept.

    The role needs ses:ListContacts, ses:GetContact and ses:DeleteContact. The send
    role, gh-blog-send, deliberately cannot delete, so this runs as a role of its own.

.EXAMPLE
    # Count what would go, deleting nothing.
    $env:AWS_PROFILE = 'example-blog'
    pwsh scripts/Remove-PendingContact.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [int] $OlderThanDays = 7,
    [string] $Region = 'us-west-2',
    [string] $List = 'blog',
    [string] $Topic = 'new-posts'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib' 'Ses.ps1')

if ($OlderThanDays -lt 3) { throw 'OlderThanDays must be at least 3: a confirm link works for 48 hours.' }

$InActions = [bool]$env:GITHUB_ACTIONS
function Write-Note {
    param([ValidateSet('notice', 'warning', 'error')] [string] $Level, [string] $Message)
    if ($InActions) { Write-Output "::${Level}::$Message" } else { Write-Host "[$Level] $Message" }
}

$get = { param($o, $name) if ($o -and $o.PSObject.Properties[$name]) { $o.$name } else { $null } }

# The CLI prints timestamps as ISO 8601 text or as epoch seconds, depending on its
# version and settings, and ConvertFrom-Json turns the text form into a DateTime.
function ConvertTo-Utc($Value) {
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    if ($Value -is [double] -or $Value -is [long] -or $Value -is [int] -or $Value -is [decimal]) {
        return [datetimeoffset]::FromUnixTimeMilliseconds([long]([double]$Value * 1000)).UtcDateTime
    }
    $parsed = [datetimeoffset]::MinValue
    $style = [System.Globalization.DateTimeStyles]::AssumeUniversal
    if ([datetimeoffset]::TryParse([string]$Value, [cultureinfo]::InvariantCulture, $style, [ref] $parsed)) { return $parsed.UtcDateTime }
    return $null
}

function Test-Pending($Contact, [datetime] $Cutoff) {
    if (-not $Contact) { return $false }
    if (& $get $Contact 'UnsubscribeAll') { return $false }
    foreach ($preference in @(& $get $Contact 'TopicPreferences')) {
        if ($preference -and (& $get $preference 'TopicName') -eq $Topic) { return $false }
    }
    $changed = ConvertTo-Utc (& $get $Contact 'LastUpdatedTimestamp')
    return ($null -ne $changed -and $changed -lt $Cutoff)
}

$cutoff = [datetime]::UtcNow.AddDays(-$OlderThanDays)
$contacts = @(Get-SesContactList)
$deleted = 0; $kept = 0; $failed = 0

foreach ($listed in $contacts) {
    # The listing is only a first cut. Everything is checked again on the contact as it
    # is now, because the listing has no attributes and may be minutes old.
    if (-not (Test-Pending $listed $cutoff)) { $kept++; continue }
    $email = [string](& $get $listed 'EmailAddress')
    try {
        $contact = Invoke-Ses 'get-contact' @{ ContactListName = $List; EmailAddress = $email }
        if (-not (Test-Pending $contact $cutoff)) { $kept++; continue }

        # Attributes that are not a JSON object were not written by the form. Keep it.
        $raw = [string](& $get $contact 'AttributesData')
        $attributes = ConvertFrom-SesAttribute $raw
        if ($attributes.Count -eq 0 -and $raw.Trim() -notin @('', '{}')) { $kept++; continue }
        $source = if ($attributes.Contains('source')) { [string]$attributes['source'] } else { 'form' }
        if ($attributes.Contains('confirmedAt') -or $attributes.Contains('posts') -or $source -ne 'form') { $kept++; continue }

        if ($PSCmdlet.ShouldProcess('one pending contact', 'delete')) {
            Invoke-Ses 'delete-contact' @{ ContactListName = $List; EmailAddress = $email } | Out-Null
        }
        $deleted++
    }
    catch {
        # Never log the address. A contact that fails is kept and tried again next run.
        $failed++
        Write-Note warning "Could not check or delete one contact: $(Get-SesErrorText ([string]$_.Exception.Message) 300 $email)"
    }
}

$verb = if ($WhatIfPreference) { 'would delete' } else { 'deleted' }
$line = "Pending signups older than $OlderThanDays days: $verb $deleted, kept $kept of $($contacts.Count) contacts, failed $failed."
Write-Note notice $line
# -WhatIf:$false: a dry run is the one run whose summary is read, and without this the
# script's own -WhatIf would also skip writing it (seen on the first dry run, 2026-11-29).
if ($InActions -and $env:GITHUB_STEP_SUMMARY) { "### Pending signups`n$line" | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -WhatIf:$false }
if ($failed -gt 0) { exit 1 }
exit 0
