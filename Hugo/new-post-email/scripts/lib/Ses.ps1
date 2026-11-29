#requires -Version 7.0
<#
.SYNOPSIS
    The SES calls shared by Send-PostEmail.ps1 and Remove-PendingContact.ps1.

.DESCRIPTION
    Dot-source it: . "$PSScriptRoot/lib/Ses.ps1"

    Every call goes through the AWS CLI, so neither script needs a module. The caller
    sets $Region and $List before using these; they are read from its scope.
#>

function Invoke-Ses {
    param(
        [string] $Command,
        [hashtable] $Request,
        # One attempt only. The CLI retries a timed-out or dropped call by itself, and for
        # send-email that can deliver a message SES had already taken a second time.
        [switch] $NoRetry
    )
    # Inline JSON rather than a file:// path keeps quoting out of the shell's hands and
    # matches what the AWS MCP server accepts, so the calls read the same either way.
    $json = $Request | ConvertTo-Json -Depth 10 -Compress
    $priorAttempts = $env:AWS_MAX_ATTEMPTS
    if ($NoRetry) { $env:AWS_MAX_ATTEMPTS = '1' }
    try {
        $out = & aws sesv2 $Command --cli-input-json $json --region $Region --output json 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        if ($NoRetry) {
            if ($null -eq $priorAttempts) { Remove-Item Env:AWS_MAX_ATTEMPTS -ErrorAction SilentlyContinue }
            else { $env:AWS_MAX_ATTEMPTS = $priorAttempts }
        }
    }
    # A stderr line arrives as an ErrorRecord. Take its message: a blank line stringifies
    # as the exception's type name, which then leads every error this script reports.
    $text = ($out | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" } }) -join "`n"
    if ($code -ne 0) { throw "aws sesv2 $Command failed: $text" }
    $stdout = ($out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n"
    if ([string]::IsNullOrWhiteSpace($stdout)) { return $null }
    return $stdout | ConvertFrom-Json
}

# Every contact on the list that matches the filter, or every contact with no filter.
# The CLI does NOT follow NextToken for list-contacts (botocore defines no paginator for
# it), so this does. A page can come back short, or empty, and still carry a token, so
# the token alone decides whether there is more.
function Get-SesContactList {
    param([hashtable] $Filter)
    $all = [System.Collections.Generic.List[object]]::new()
    $token = $null
    $pages = 0
    do {
        $request = @{ ContactListName = $List }
        if ($Filter) { $request['Filter'] = $Filter }
        if ($token) { $request['NextToken'] = $token }
        $page = Invoke-Ses 'list-contacts' $request
        if ($page -and $page.PSObject.Properties['Contacts'] -and $page.Contacts) {
            foreach ($contact in @($page.Contacts)) { $all.Add($contact) }
        }
        $token = if ($page -and $page.PSObject.Properties['NextToken']) { [string]$page.NextToken } else { $null }
        $pages++
        if ($pages -ge 1000) { throw "list-contacts was still returning a NextToken after $pages pages; stopping." }
    } while ($token)
    return $all.ToArray()
}

# A contact's AttributesData as a dictionary. Anything that is not a JSON object reads
# as empty, the same as the signup Functions treat it, so one hand-edited contact
# cannot stop a run.
function ConvertFrom-SesAttribute {
    param([string] $Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) { return [ordered]@{} }
    try { $parsed = $Raw | ConvertFrom-Json -AsHashtable } catch { $parsed = $null }
    if ($parsed -is [System.Collections.IDictionary]) { return $parsed }
    return [ordered]@{}
}

# The CLI's failure arrives as "aws sesv2 <cmd> failed: \naws: [ERROR]: An error occurred
# (...) ...". Keep only SES's own sentence, on one line. The part that explains a refusal,
# such as which identity or resource was denied, sits at the end of it, so the whole
# sentence is kept up to $Max. $Hide is the recipient's address: SES sometimes quotes it
# back, and a subscriber's address does not belong in a build log.
function Get-SesErrorText {
    param([string] $Message, [int] $Max = 500, [string] $Hide)
    $t = ($Message -replace '^\s*aws sesv2 \S+ failed:\s*', '' -replace 'aws: \[ERROR\]:\s*', '' -replace '\s+', ' ').Trim()
    if ($Hide) { $t = $t -ireplace [regex]::Escape($Hide), '<recipient>' }
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max) + '...' }
    return $t
}
