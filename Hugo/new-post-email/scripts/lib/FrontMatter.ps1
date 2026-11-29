#requires -Version 7.0
<#
.SYNOPSIS
    The small front matter reader that Send-PostEmail.ps1 uses.

.DESCRIPTION
    Dot-source it: . "$PSScriptRoot/lib/FrontMatter.ps1"

    It understands only the shapes this repo's front matter actually uses -- scalars,
    one level of nesting, block and inline lists. A real YAML parser would be a module
    dependency, and both scripts have to run on a bare CI runner.
#>

function Remove-YamlQuote {
    param([string] $Value)
    $v = $Value.Trim()
    if ($v.Length -ge 2) {
        # A single-quoted YAML scalar escapes an apostrophe by doubling it, so
        # 'Couldn''t' means Couldn't. A validator never needs the real text, but an
        # email subject line shows the doubled quote to every reader.
        if ($v[0] -eq "'" -and $v[-1] -eq "'") {
            return $v.Substring(1, $v.Length - 2).Replace("''", "'")
        }
        if ($v[0] -eq '"' -and $v[-1] -eq '"') {
            return $v.Substring(1, $v.Length - 2)
        }
    }
    return $v
}

function Split-InlineList {
    param([string] $Value)
    $inner = $Value.Trim().TrimStart('[').TrimEnd(']')
    if ([string]::IsNullOrWhiteSpace($inner)) { return @() }
    return @($inner -split ',' | ForEach-Object { Remove-YamlQuote $_ })
}

function ConvertFrom-PostFrontMatter {
    param([string[]] $Lines, [int] $Offset)

    $map = [ordered]@{}
    $lineOf = [ordered]@{}
    $currentKey = $null

    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $raw = $Lines[$i]
        if ($raw -match '^\s*(#.*)?$') { continue }
        $lineNumber = $Offset + $i

        if ($raw -match '^(?<k>[A-Za-z0-9_]+):\s*(?<v>.*?)\s*$') {
            $currentKey = $Matches['k']
            $value = $Matches['v']
            $lineOf[$currentKey] = $lineNumber
            if ($value -match '^\[.*\]$') {
                $map[$currentKey] = [string[]](Split-InlineList $value)
            }
            elseif ([string]::IsNullOrWhiteSpace($value)) {
                $map[$currentKey] = $null
            }
            else {
                $map[$currentKey] = Remove-YamlQuote $value
            }
            continue
        }

        # Block list items sit at column 0 in this repo's posts, not indented under the
        # key, so this must not require leading whitespace.
        if ($currentKey -and $raw -match '^\s*-\s+(?<v>.*?)\s*$') {
            $item = Remove-YamlQuote $Matches['v']
            if ($map[$currentKey] -isnot [System.Collections.Generic.List[string]]) {
                $map[$currentKey] = [System.Collections.Generic.List[string]]::new()
            }
            $map[$currentKey].Add($item)
            continue
        }

        if ($currentKey -and $raw -match '^\s+(?<k>[A-Za-z0-9_]+):\s*(?<v>.*?)\s*$') {
            if ($map[$currentKey] -isnot [System.Collections.IDictionary]) {
                $map[$currentKey] = [ordered]@{}
            }
            $map[$currentKey][$Matches['k']] = Remove-YamlQuote $Matches['v']
            $lineOf["$currentKey.$($Matches['k'])"] = $lineNumber
            continue
        }
    }

    return [pscustomobject]@{ Map = $map; LineOf = $lineOf }
}

# Reads a post file and returns its parsed front matter map, or $null when the file
# does not open and close a --- fence. A post validator does its own fence handling because
# it reports each failure as a finding; callers that only need the values use this.
function Read-PostFrontMatter {
    param([Parameter(Mandatory)] [string] $Path)

    $lines = [string[]](Get-Content -LiteralPath $Path)
    if ($lines.Count -eq 0 -or $lines[0].TrimEnd() -ne '---') { return $null }
    for ($i = 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i].TrimEnd() -eq '---') {
            $body = if ($i -gt 1) { [string[]]$lines[1..($i - 1)] } else { [string[]]@() }
            return (ConvertFrom-PostFrontMatter -Lines $body -Offset 2).Map
        }
    }
    return $null
}
