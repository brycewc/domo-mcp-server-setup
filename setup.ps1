<#
.SYNOPSIS
Adds a Domo instance's MCP servers (basic, admin, automation, content, data) to your AI client config, on Windows.

.DESCRIPTION
Signs in to the Domo instance once, finds its live MCP toolkits, offers the grouped servers that have any of them
in a checklist, and adds the chosen ones to the chosen clients. Existing entries are never changed, except that a
new group server replaces this tool's single-toolkit servers for its toolkits. Each edited file is backed up first.
Runs on Windows PowerShell 5.1 and PowerShell 7.

.PARAMETER Instance
acme, acme.domo.com, or https://acme.domo.com. Asked for if omitted.

.PARAMETER Basic
Add only the basic Domo MCP server, skipping sign-in and toolkit discovery.

.PARAMETER Client
copilot (VS Code, GitHub Copilot CLI, and GitHub Copilot desktop app), vscode, copilot-cli, claude-code, antigravity. Several allowed.
Asked for if omitted; pressing Enter picks copilot.

.PARAMETER Toolkits
Set up only these, without showing the checklist. Each value is a group (basic, admin, automation, content, data)
or a toolkit ID, built-in or custom (UUID); a toolkit ID gets a server of its own. Several allowed, comma-separated.

.EXAMPLE
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/brycewc/domo-mcp-server-setup/main/setup.ps1))) -Instance acme -Client claude-code
#>
[CmdletBinding()]
param(
	[Parameter(Position = 0)][string]$Instance,
	[string[]]$Client,
	[string[]]$Toolkits,
	[switch]$All,
	[switch]$Basic,
	[switch]$IncludeCustom,
	[switch]$Remove,
	[switch]$DryRun
)

$DomoMcpRepoRaw = 'https://raw.githubusercontent.com/brycewc/domo-mcp-server-setup/' + $(if ($env:DOMO_MCP_SETUP_REF) { $env:DOMO_MCP_SETUP_REF } else { 'main' })
$DomoMcpLoginTimeout = 300
$script:SignIn = $null

# --- JSON: an order-preserving parser and a writer that formats like JavaScript's JSON.stringify(v, null, indent),
# so a rewritten config matches what setup.sh produces. ConvertFrom-Json is avoided for config files: it reorders
# keys on some versions and turns date-like strings into DateTime on PowerShell 7.

$script:JsonToken = [regex]'\G\s*(?:("(?:[^"\\]|\\.)*")|(-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)|([{}\[\]:,])|(true|false|null))'
$script:JsonObjectEnd = [regex]'\G\s*\}'
$script:JsonArrayEnd = [regex]'\G\s*\]'
$script:StringPattern = '("(?:[^"\\]|\\.)*")'

function ConvertFrom-JsonStringToken([string]$Token) {
	$inner = $Token.Substring(1, $Token.Length - 2)
	if ($inner.IndexOf([char]92) -lt 0) { return $inner }
	[regex]::Replace($inner, '\\(?:u([0-9a-fA-F]{4})|(.))', {
			param($m)
			if ($m.Groups[1].Success) { return [string][char][Convert]::ToInt32($m.Groups[1].Value, 16) }
			switch -CaseSensitive ($m.Groups[2].Value) {
				'n' { "`n" } 'r' { "`r" } 't' { "`t" } 'b' { [string][char]8 } 'f' { [string][char]12 }
				default { $m.Groups[2].Value }
			}
		})
}

function New-JsonNumber([string]$Raw) {
	$n = New-Object psobject -Property @{ Raw = $Raw }
	$n.PSObject.TypeNames.Insert(0, 'DomoMcp.JsonNumber')
	$n
}

function Read-JsonToken($State) {
	$m = $script:JsonToken.Match($State.Text, $State.Pos)
	if (-not $m.Success) { throw "Unexpected character at position $($State.Pos)" }
	$State.Pos = $m.Index + $m.Length
	$m
}

function Read-JsonNode($State) {
	$m = Read-JsonToken $State
	if ($m.Groups[1].Success) { return (ConvertFrom-JsonStringToken $m.Groups[1].Value) }
	if ($m.Groups[2].Success) { return (New-JsonNumber $m.Groups[2].Value) }
	if ($m.Groups[4].Success) {
		switch ($m.Groups[4].Value) { 'true' { return $true } 'false' { return $false } default { return $null } }
	}
	$p = $m.Groups[3].Value
	if ($p -eq '{') {
		$obj = New-Object System.Collections.Specialized.OrderedDictionary
		$peek = $script:JsonObjectEnd.Match($State.Text, $State.Pos)
		if ($peek.Success) { $State.Pos += $peek.Length; return $obj }
		while ($true) {
			$k = Read-JsonToken $State
			if (-not $k.Groups[1].Success) { throw "Expected a property name at position $($k.Index)" }
			$key = [string](ConvertFrom-JsonStringToken $k.Groups[1].Value)
			if ((Read-JsonToken $State).Groups[3].Value -ne ':') { throw "Expected ':' at position $($State.Pos)" }
			$obj[$key] = Read-JsonNode $State
			$sep = (Read-JsonToken $State).Groups[3].Value
			if ($sep -eq '}') { return $obj }
			if ($sep -ne ',') { throw "Expected ',' or '}' at position $($State.Pos)" }
		}
	}
	if ($p -eq '[') {
		$list = New-Object System.Collections.ArrayList
		$peek = $script:JsonArrayEnd.Match($State.Text, $State.Pos)
		if ($peek.Success) { $State.Pos += $peek.Length; return , $list }
		while ($true) {
			[void]$list.Add((Read-JsonNode $State))
			$sep = (Read-JsonToken $State).Groups[3].Value
			if ($sep -eq ']') { return , $list }
			if ($sep -ne ',') { throw "Expected ',' or ']' at position $($State.Pos)" }
		}
	}
	throw "Unexpected '$p' at position $($m.Index)"
}

function ConvertFrom-JsonText([string]$Text) {
	$state = @{ Text = $Text; Pos = 0 }
	$value = Read-JsonNode $state
	if ($Text.Substring($state.Pos).Trim()) { throw "Unexpected text after the JSON at position $($state.Pos)" }
	, $value
}

function ConvertTo-JsonStringToken([string]$Value) {
	$escaped = [regex]::Replace($Value, '["\\\x00-\x1f]', {
			param($m)
			switch ([int][char]$m.Value) {
				34 { '\"' } 92 { '\\' } 8 { '\b' } 12 { '\f' } 10 { '\n' } 13 { '\r' } 9 { '\t' }
				default { '\u{0:x4}' -f [int][char]$m.Value }
			}
		})
	'"' + $escaped + '"'
}

function ConvertTo-JsonText($Value, [string]$Indent, [string]$Pad = '') {
	if ($null -eq $Value) { return 'null' }
	if ($Value -is [string]) { return (ConvertTo-JsonStringToken $Value) }
	if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
	if ($Value.PSObject.TypeNames[0] -eq 'DomoMcp.JsonNumber') { return $Value.Raw }
	if ($Value -is [System.Collections.IDictionary]) {
		if ($Value.Count -eq 0) { return '{}' }
		$inner = $Pad + $Indent
		$parts = foreach ($k in @($Value.Keys)) { $inner + (ConvertTo-JsonStringToken ([string]$k)) + ': ' + (ConvertTo-JsonText $Value[$k] $Indent $inner) }
		return "{`n" + ($parts -join ",`n") + "`n" + $Pad + '}'
	}
	if ($Value -is [System.Collections.IList]) {
		if ($Value.Count -eq 0) { return '[]' }
		$inner = $Pad + $Indent
		$parts = foreach ($v in $Value) { $inner + (ConvertTo-JsonText $v $Indent $inner) }
		return "[`n" + ($parts -join ",`n") + "`n" + $Pad + ']'
	}
	if ($Value -is [ValueType]) { return [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0}', $Value) }
	throw "Cannot write a $($Value.GetType().Name) as JSON"
}

# JSONC: drop comments, then trailing commas, leaving strings alone. setup.sh uses the same two patterns.
function Remove-JsoncExtras([string]$Text) {
	if ($Text.Length -and [int]$Text[0] -eq 0xFEFF) { $Text = $Text.Substring(1) }
	$state = @{ Comments = $false }
	$Text = [regex]::Replace($Text, $script:StringPattern + '|//[^\n]*|/\*[\s\S]*?\*/', {
			param($m)
			if ($m.Groups[1].Success) { return $m.Value }
			$state.Comments = $true
			''
		})
	$Text = [regex]::Replace($Text, $script:StringPattern + '|,(?=\s*[}\]])', { param($m) if ($m.Groups[1].Success) { $m.Value } else { '' } })
	@{ Text = $Text; Comments = $state.Comments }
}

function Get-JsonIndent([string]$Raw) {
	$m = [regex]::Match([string]$Raw, '\n([ \t]+)"')
	if ($m.Success) { $m.Groups[1].Value } else { '  ' }
}

# --- Config files

function Read-McpConfig([string]$File, [string]$Key) {
	$raw = $null
	if (Test-Path -LiteralPath $File) { $raw = [IO.File]::ReadAllText($File) }
	$cfg = New-Object System.Collections.Specialized.OrderedDictionary
	$comments = $false
	if ($null -ne $raw -and $raw.Trim()) {
		$clean = Remove-JsoncExtras $raw
		$comments = $clean.Comments
		try { $cfg = ConvertFrom-JsonText $clean.Text }
		catch { throw "$File is not valid JSON ($($_.Exception.Message)). Fix it, then run again." }
	}
	if ($cfg -isnot [System.Collections.IDictionary]) { throw "$File does not hold a JSON object." }
	$servers = $null
	if ($cfg.Contains($Key)) { $servers = $cfg[$Key] } else { $servers = New-Object System.Collections.Specialized.OrderedDictionary }
	if ($servers -isnot [System.Collections.IDictionary]) { throw "${File}: `"$Key`" is not an object." }
	@{ Raw = $raw; Cfg = $cfg; Servers = $servers; Comments = $comments }
}

function Write-TextFileAtomic([string]$File, [string]$Text) {
	$dir = Split-Path -Parent $File
	if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
	$tmp = "$File.tmp-$PID"
	[IO.File]::WriteAllText($tmp, $Text, (New-Object Text.UTF8Encoding $false))
	if (Test-Path -LiteralPath $File) { [IO.File]::Replace($tmp, $File, [NullString]::Value) } else { [IO.File]::Move($tmp, $File) }
}

function Save-McpConfig([string]$File, [string]$Key, $Config, [string]$Stamp) {
	$lines = @()
	$backup = "$File.bak-$Stamp"
	# A file saved twice in one run keeps its first backup, which holds the original.
	if ($null -ne $Config.Raw -and -not (Test-Path -LiteralPath $backup)) {
		Copy-Item -LiteralPath $File -Destination $backup
		$lines += "backup`t$backup"
	}
	if ($Config.Comments) { $lines += "comments`t$File" }
	$Config.Cfg[$Key] = $Config.Servers
	$eol = if ([string]$Config.Raw -match "`r`n") { "`r`n" } else { "`n" }
	$text = (ConvertTo-JsonText $Config.Cfg (Get-JsonIndent $Config.Raw)) + "`n"
	Write-TextFileAtomic $File ($text -replace "`n", $eol)
	$lines
}

function Get-EntryUrl($Entry) {
	if ($Entry -isnot [System.Collections.IDictionary]) { return '' }
	foreach ($k in 'url', 'serverUrl', 'httpUrl') { if ($Entry.Contains($k) -and $Entry[$k]) { return [string]$Entry[$k] } }
	''
}

function Test-SameUrl([string]$A, [string]$B) {
	if (-not $A) { return $false }
	$A.Trim().TrimEnd('/').ToLowerInvariant() -eq $B.Trim().TrimEnd('/').ToLowerInvariant()
}

function New-McpEntry([string]$Style, [string]$Url) {
	$e = New-Object System.Collections.Specialized.OrderedDictionary
	if ($Style -ne 'url') { $e['type'] = 'http' }
	$e['url'] = $Url
	if ($Style -eq 'copilot') { $tools = New-Object System.Collections.ArrayList; [void]$tools.Add('*'); $e['tools'] = $tools }
	$e
}

function Test-OwnName([string]$Name, [string]$Suffix) { $Name -cmatch ('^domo-.+-' + [regex]::Escape($Suffix) + '$') }

# Lower-cased toolkit IDs a server URL on the host serves, or $null when it points elsewhere.
function Get-UrlToolkits([string]$Url, [string]$HostName) {
	$prefix = "https://$HostName/mcp".ToLowerInvariant()
	$u = $Url.Trim().ToLowerInvariant().TrimEnd('/')
	if ($u -eq $prefix) { return @{ Form = 'basic'; Ids = @() } }
	if (-not $u.StartsWith("$prefix/")) { return $null }
	$rest = $u.Substring($prefix.Length)
	$m = [regex]::Match($rest, '^/toolkits/([^/?#]+)$')
	if ($m.Success) { return @{ Form = 'path'; Ids = @($m.Groups[1].Value) } }
	$m = [regex]::Match($rest, '^/toolkits\?toolkitids=([^&#]*)$')
	if ($m.Success) { return @{ Form = 'query'; Ids = @($m.Groups[1].Value -split ',' | Where-Object { $_ }) } }
	$null
}

# Adds servers whose name and URL are both new to $Existing. A single toolkit (Kind single) another server already
# has is skipped. An added group replaces the single-toolkit servers this tool added for its toolkits, and reports
# other servers that repeat some of its toolkits. Returns result lines: kind<TAB>name[<TAB>detail].
function Add-McpServers($Existing, $Servers, [string]$Style) {
	$fresh = @{}
	foreach ($s in $Servers) {
		if ($Existing.Contains($s.Name)) {
			$cur = Get-EntryUrl $Existing[$s.Name]
			if (Test-SameUrl $cur $s.Url) { "present`t$($s.Name)" }
			else { "conflict`t$($s.Name)`t$(if ($cur) { $cur } else { '(no url)' })" }
			continue
		}
		$dup = $null
		foreach ($n in @($Existing.Keys)) { if (Test-SameUrl (Get-EntryUrl $Existing[$n]) $s.Url) { $dup = $n; break } }
		if ($dup) { "duplicate`t$($s.Name)`t$dup"; continue }
		$hostName = [regex]::Match($s.Url, '^https://([^/]+)/', 'IgnoreCase').Groups[1].Value
		$own = Get-UrlToolkits $s.Url $hostName
		$others = @(foreach ($n in @($Existing.Keys)) {
				if ($fresh.ContainsKey($n)) { continue }
				$t = Get-UrlToolkits (Get-EntryUrl $Existing[$n]) $hostName
				if ($t) { [pscustomobject]@{ Name = [string]$n; Toolkits = $t } }
			})
		if ($s.Kind -eq 'single' -and $own) {
			$by = @($others | Where-Object { $_.Toolkits.Ids -contains $own.Ids[0] })
			if ($by.Count) { "covered`t$($s.Name)`t$($by[0].Name)`t$($own.Ids[0])"; continue }
		}
		$Existing[$s.Name] = New-McpEntry $Style $s.Url
		$fresh[$s.Name] = $true
		"added`t$($s.Name)`t$($s.Url)"
		if ($s.Kind -ne 'group' -or -not $own) { continue }
		foreach ($o in $others) {
			if ($o.Toolkits.Form -ne 'query') { continue }
			$shared = @($o.Toolkits.Ids | Where-Object { $own.Ids -contains $_ }).Count
			if (-not $shared) { continue }
			if ($shared -lt @($o.Toolkits.Ids).Count) { "partial`t$($o.Name)`t$($s.Name)" }
			elseif (Test-OwnName $o.Name (Get-HostSuffix $hostName)) {
				"replaced`t$($o.Name)`t$($s.Name)`t$(Get-EntryUrl $Existing[$o.Name])"
				$Existing.Remove($o.Name)
			}
			else { "overlap`t$($o.Name)`t$($s.Name)" }
		}
	}
}

function Invoke-McpMerge([string]$File, [string]$Key, [string]$Style, [bool]$Write, [string]$Stamp, $Servers) {
	$c = Read-McpConfig $File $Key
	$out = @(Add-McpServers $c.Servers $Servers $Style)
	if (@($out | Where-Object { $_ -like "added`t*" }).Count -and $Write) { $out += Save-McpConfig $File $Key $c $Stamp }
	$out
}

function Get-KnowHowIds($ToolkitData) {
	$ids = @{}
	foreach ($id in $ToolkitData.default) { $ids[([string]$id).ToLowerInvariant()] = $true }
	foreach ($g in $ToolkitData.groups) {
		if ($script:KnowHow.Groups -ccontains $g.Name) { foreach ($id in $g.Toolkits) { $ids[([string]$id).ToLowerInvariant()] = $true } }
	}
	$ids
}

# Servers this tool added for the host whose toolkits are all in Domo Build Know-How (All Tools).
function Get-KnowHowDuplicates($Servers, [string]$HostName, [string]$Suffix, $ToolkitData) {
	$ids = Get-KnowHowIds $ToolkitData
	foreach ($n in @($Servers.Keys)) {
		$t = Get-UrlToolkits (Get-EntryUrl $Servers[$n]) $HostName
		if (-not $t -or -not (Test-OwnName $n $Suffix)) { continue }
		if ($t.Form -eq 'basic' -or ($t.Ids.Count -and -not @($t.Ids | Where-Object { -not $ids.ContainsKey($_) }).Count)) { [string]$n }
	}
}

function Invoke-McpKnowHow([string]$File, [string]$Key, [string]$HostName, [string]$Suffix, $ToolkitData, [bool]$Write, [string]$Stamp) {
	if (-not (Test-Path -LiteralPath $File)) { return @() }
	$c = Read-McpConfig $File $Key
	$names = @(Get-KnowHowDuplicates $c.Servers $HostName $Suffix $ToolkitData)
	$out = @(foreach ($n in $names) { $c.Servers.Remove($n); "removed`t$n" })
	if ($out.Count -and $Write) { $out += Save-McpConfig $File $Key $c $Stamp }
	$out
}

# True for server names and URLs this tool would have added for the instance. With $OnlyOld, only the
# one-server-per-toolkit entries earlier versions added for Domo-provided toolkits.
function Test-OwnServer([string]$Name, $Entry, [string]$HostName, [string]$Suffix, [bool]$OnlyOld) {
	$prefix = "https://$HostName/mcp".ToLowerInvariant()
	$u = (Get-EntryUrl $Entry).ToLowerInvariant().TrimEnd('/')
	if ($Name -cnotmatch ('^domo-.+-' + [regex]::Escape($Suffix) + '$') -or -not ($u -eq $prefix -or $u.StartsWith("$prefix/"))) { return $false }
	# Custom toolkit IDs are UUIDs, and custom toolkits still get one server each.
	-not $OnlyOld -or $u.Substring($prefix.Length) -cmatch '^/toolkits/(?![0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$)[^/?#]+$'
}

function Invoke-McpRemove([string]$File, [string]$Key, [string]$HostName, [string]$Suffix, [bool]$Write, [string]$Stamp, [bool]$OnlyOld = $false) {
	if (-not (Test-Path -LiteralPath $File)) { return @() }
	$c = Read-McpConfig $File $Key
	$out = @()
	foreach ($n in @($c.Servers.Keys)) {
		if (Test-OwnServer $n $c.Servers[$n] $HostName $Suffix $OnlyOld) {
			$c.Servers.Remove($n)
			$out += "removed`t$n"
		}
	}
	if ($out.Count -and $Write) { $out += Save-McpConfig $File $Key $c $Stamp }
	$out
}

# Read-only view of a large file (Claude Code's .claude.json can be several MB), so use the built-in parser.
function Read-JsonFast([string]$File) {
	if (-not (Test-Path -LiteralPath $File)) { return $null }
	$text = [IO.File]::ReadAllText($File)
	if ($PSVersionTable.PSVersion.Major -ge 6) { return (ConvertFrom-Json $text -AsHashtable) }
	Add-Type -AssemblyName System.Web.Extensions
	$ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
	$ser.MaxJsonLength = [int]::MaxValue
	$ser.DeserializeObject($text)
}

# --- Instance names and discovery

function ConvertTo-DomoHost([string]$Value) {
	$h = $Value.Trim().ToLowerInvariant() -replace '^[a-z]+://', '' -replace '[/?#].*$', '' -replace ':[0-9]+$', ''
	if ($h -notmatch '\.') { $h = "$h.domo.com" }
	if ($h -notmatch '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$') { throw "`"$Value`" is not a Domo instance name." }
	$h
}

function Get-HostSuffix([string]$HostName) {
	($HostName -replace '\.domo\.com$', '') -replace '\.', '-'
}

function Get-ToolkitData([string]$Path) {
	$d = ConvertFrom-JsonText ([IO.File]::ReadAllText($Path))
	$groups = foreach ($g in $(if ($d.Contains('groups')) { @($d['groups']) } else { @() })) {
		[pscustomobject]@{
			Name     = [string]$g['name']
			Label    = $(if ($g['label']) { [string]$g['label'] } else { [string]$g['name'] })
			Selected = $g['selected'] -ne $false
			Toolkits = @($(if ($g.Contains('toolkits')) { $g['toolkits'] }))
		}
	}
	@{
		default = $(if ($d.Contains('default')) { @($d['default']) } else { @() })
		groups  = @($groups)
	}
}

# Deliberately undocumented: an all-in-one custom toolkit that holds the basic, automation, content, and data tools.
$script:KnowHow = @{
	Name    = 'Domo Build Know-How (All Tools)'
	Aliases = @('domo-build-know-how-all-tools', 'build-know-how-all-tools', 'build-know-how', 'domo-build', 'build')
	Short   = 'build'
	Groups  = @('automation', 'content', 'data')
}

function Test-KnowHowName([string]$Type, [string]$Name) {
	$Type -ceq 'CUSTOM' -and ($Name -replace '\s+', ' ').Trim().ToLowerInvariant() -ceq $script:KnowHow.Name.ToLowerInvariant()
}

# The -Toolkits values, split on commas and spaces, without repeats.
function Get-RequestTokens([string[]]$Request) {
	$seen = @{}
	foreach ($t in @($Request | ForEach-Object { [string]$_ -split '[\s,]+' })) {
		if ($t -and -not $seen.ContainsKey($t.ToLowerInvariant())) { $seen[$t.ToLowerInvariant()] = $true; $t }
	}
}

# Toolkits worth probing: the basic and grouped IDs (listed in the catalog or not), plus custom toolkits if asked.
# With $Request (the -Toolkits list), only what the list names.
function Get-CandidateToolkits($Pages, $ToolkitData, [bool]$IncludeCustom, [string[]]$Request) {
	$catalog = @{}
	$listed = @()
	$customs = @()
	foreach ($page in $Pages) {
		foreach ($t in @($page.toolkits)) {
			if ($null -eq $t) { continue }
			$catalog[([string]$t.toolkitId).ToLowerInvariant()] = $t
			$listed += $t
			if ($IncludeCustom -and $t.type -eq 'CUSTOM') { $customs += $t }
		}
	}
	$seen = @{}
	$out = New-Object System.Collections.ArrayList
	$add = {
		param($Id, $Name, $Type, $Status)
		$k = ([string]$Id).ToLowerInvariant()
		if ($seen.ContainsKey($k) -or ([string]$Id) -cnotmatch '^[A-Za-z0-9_.-]+$') { return }
		$seen[$k] = $true
		$label = if ($Name) { ([string]$Name -replace '\s+', ' ').Trim() } else { [string]$Id }
		[void]$out.Add([pscustomobject]@{ Id = [string]$Id; Name = $label; Type = $Type; Status = $(if ($Status) { [string]$Status } else { '-' }) })
	}
	$addProvided = {
		param($Id, $Fallback)
		$t = $catalog[([string]$Id).ToLowerInvariant()]
		if ($t) { & $add $Id $(if ($t.name) { $t.name } else { $Fallback }) 'DOMO_PROVIDED' $t.status } else { & $add $Id $Fallback 'DOMO_PROVIDED' '' }
	}
	$addListed = { param($T) & $add $T.toolkitId $T.name $(if ($T.type -eq 'CUSTOM') { 'CUSTOM' } else { 'DOMO_PROVIDED' }) $T.status }
	if ($Request) {
		$basic = @($ToolkitData.default)
		$known = $basic + @(foreach ($g in $ToolkitData.groups) { $g.Toolkits })
		foreach ($tok in @(Get-RequestTokens $Request)) {
			$k = $tok.ToLowerInvariant()
			$g = @($ToolkitData.groups | Where-Object { $_.Name.ToLowerInvariant() -ceq $k })
			if ($g.Count) { foreach ($id in $g[0].Toolkits) { & $addProvided $id $id } }
			elseif ($k -ceq 'basic' -or @($basic | Where-Object { ([string]$_).ToLowerInvariant() -ceq $k }).Count) { foreach ($id in $basic) { & $addProvided $id 'Domo' } }
			elseif ($script:KnowHow.Aliases -ccontains $k) { foreach ($t in $listed) { if (Test-KnowHowName $t.type $t.name) { & $addListed $t } } }
			elseif ($catalog.ContainsKey($k)) { & $addListed $catalog[$k] }
			else {
				$id = @($known | Where-Object { ([string]$_).ToLowerInvariant() -ceq $k })
				if ($id.Count) { & $addProvided $id[0] $id[0] }
			}
		}
		return , $out
	}
	foreach ($id in $ToolkitData.default) { & $addProvided $id 'Domo' }
	foreach ($g in $ToolkitData.groups) { foreach ($id in $g.Toolkits) { & $addProvided $id $id } }
	foreach ($t in $customs) { & $add $t.toolkitId $t.name 'CUSTOM' $t.status }
	, $out
}

# Number of tools in a tools/list response (JSON or SSE), or -1 when the toolkit is not live.
function Get-ToolCount([string]$Body) {
	foreach ($line in ([string]$Body -split "`n")) {
		$l = ($line -replace '^data:\s*', '').Trim()
		if (-not $l.StartsWith('{')) { continue }
		try { $r = ConvertFrom-Json $l } catch { continue }
		if ($r.result -and $null -ne $r.result.tools) { return @($r.result.tools).Count }
	}
	-1
}

function Get-ToolkitLabel($Toolkit) {
	if ($Toolkit.Status -in '-', '', 'GA') { $Toolkit.Name } else { "$($Toolkit.Name) ($($Toolkit.Status.ToLowerInvariant()))" }
}

# Servers to offer: Name, Url, Label, Tools, Selected, Toolkits, Kind. A group keeps only its live toolkits and is
# left out when none are live. With $Request (the -Toolkits list), objects with a Note explain what was left out.
function Get-ServerRows($Candidates, $Counts, $ToolkitData, [string]$HostName, [string]$Suffix, [string[]]$Request) {
	$all = @{}
	$live = @{}
	$customs = @()
	foreach ($c in $Candidates) {
		$all[$c.Id.ToLowerInvariant()] = $c
		if (-not ($Counts[$c.Id] -gt 0)) { continue }
		$live[$c.Id.ToLowerInvariant()] = $c
		if ($c.Type -eq 'CUSTOM') { $customs += $c }
	}
	$provided = { param($Ids) @(foreach ($id in $Ids) { $c = $live[([string]$id).ToLowerInvariant()]; if ($c -and $c.Type -ne 'CUSTOM') { $c } }) }
	$used = @{}
	$new = {
		param($Short, $Url, $Label, $Toolkits, $Selected, $Detail, $Kind)
		$name = "domo-$Short-$Suffix"
		$n = 2
		while ($used.ContainsKey($name)) { $name = "domo-$Short-$n-$Suffix"; $n++ }
		$used[$name] = $true
		$tools = 0
		foreach ($t in $Toolkits) { $tools += $Counts[$t.Id] }
		if (-not $Detail) { $Detail = (@($Toolkits | ForEach-Object { Get-ToolkitLabel $_ }) -join ', ') }
		[pscustomobject]@{ Name = $name; Url = $Url; Label = $Label; Tools = $tools; Selected = $Selected; Toolkits = $Detail; Kind = $Kind }
	}
	$basicUrl = "https://$HostName/mcp"
	$groupUrl = { param($Toolkits) "https://$HostName/mcp/toolkits?toolkitIds=$(@($Toolkits | ForEach-Object { $_.Id }) -join ',')" }
	$customUrl = { param($C) "https://$HostName/mcp/toolkits/$($C.Id)" }
	$customShort = { param($C) $s = ($C.Name.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-'); if ($s) { $s } else { 'custom' } }
	$customDetail = { param($C) 'Custom toolkit' + (Get-ToolkitLabel $C).Substring($C.Name.Length) }
	if (-not $Request) {
		$basic = @(& $provided $ToolkitData.default)
		if ($basic.Count) { & $new 'basic' $basicUrl 'Basic' @($basic[0]) $true $null 'basic' }
		foreach ($g in $ToolkitData.groups) {
			$toolkits = @(& $provided $g.Toolkits)
			if ($toolkits.Count) { & $new $g.Name (& $groupUrl $toolkits) $g.Label $toolkits $g.Selected $null 'group' }
		}
		foreach ($c in @($customs | Sort-Object Name)) {
			if (Test-KnowHowName $c.Type $c.Name) { & $new $script:KnowHow.Short (& $customUrl $c) $c.Name @($c) $false (& $customDetail $c) 'knowhow' }
			else { & $new (& $customShort $c) (& $customUrl $c) $c.Name @($c) $false (& $customDetail $c) 'custom' }
		}
		return
	}

	$kh = $script:KnowHow
	$note = { param($Message) [pscustomobject]@{ Note = $Message } }
	$groupOf = { param($K) @($ToolkitData.groups | Where-Object { $_.Name.ToLowerInvariant() -ceq $K })[0] }
	$isBasic = { param($K) $K -ceq 'basic' -or @($ToolkitData.default | Where-Object { ([string]$_).ToLowerInvariant() -ceq $K }).Count -gt 0 }
	$isKnowHow = { param($C) [bool]$C -and (Test-KnowHowName $C.Type $C.Name) }
	$tokens = @(Get-RequestTokens $Request)
	$chosen = $null
	if (@($tokens | Where-Object { $kh.Aliases -ccontains $_.ToLowerInvariant() -or (& $isKnowHow $all[$_.ToLowerInvariant()]) }).Count) {
		$found = @($Candidates | Where-Object { Test-KnowHowName $_.Type $_.Name })
		if (-not $found.Count) { & $note "The all-in-one custom toolkit $($kh.Name) has not been created in this instance" }
		else {
			if ($found.Count -gt 1) { & $note "Found $($found.Count) custom toolkits named $($kh.Name) ($(@($found | ForEach-Object { $_.Id }) -join ', ')); using $($found[0].Id)." }
			if ($Counts[$found[0].Id] -gt 0) { $chosen = $found[0] }
			else { & $note "$($kh.Name) ($($found[0].Id)) returned no tools for your user, so it was left out." }
		}
	}
	$khIds = if ($chosen) { Get-KnowHowIds $ToolkitData } else { @{} }
	$khGroup = { param($G) [bool]$chosen -and $kh.Groups -ccontains $G.Name }
	$inGroup = @{}
	foreach ($t in $tokens) {
		$g = & $groupOf $t.ToLowerInvariant()
		if ($g -and -not (& $khGroup $g)) { foreach ($c in @(& $provided $g.Toolkits)) { $inGroup[$c.Id.ToLowerInvariant()] = $g.Label } }
	}
	$seen = @{}
	$skipped = { param($What) & $note "Skipped ${What}: $($kh.Name) in this list already has its tools." }
	foreach ($t in $tokens) {
		$k = $t.ToLowerInvariant()
		$g = & $groupOf $k
		$c = $all[$k]
		if ($g) {
			if ($seen.ContainsKey("group:$($g.Name)")) { continue }
			$seen["group:$($g.Name)"] = $true
			$toolkits = @(& $provided $g.Toolkits)
			if (& $khGroup $g) { & $skipped "the $($g.Label) group" }
			elseif (-not $toolkits.Count) { & $note "None of the $($g.Label) group's toolkits returned tools for your user, so it was left out." }
			else { & $new $g.Name (& $groupUrl $toolkits) $g.Label $toolkits $true $null 'group' }
		}
		elseif (& $isBasic $k) {
			if ($seen.ContainsKey('basic')) { continue }
			$seen['basic'] = $true
			$basic = @(& $provided $ToolkitData.default)
			if ($chosen) { & $skipped 'the Basic server' }
			elseif (-not $basic.Count) { & $note 'The Basic server returned no tools for your user, so it was left out.' }
			else { & $new 'basic' $basicUrl 'Basic' @($basic[0]) $true $null 'basic' }
		}
		elseif ($kh.Aliases -ccontains $k -or (& $isKnowHow $c)) {
			if ($chosen -and -not $seen.ContainsKey('knowhow')) {
				$seen['knowhow'] = $true
				& $new $kh.Short (& $customUrl $chosen) $chosen.Name @($chosen) $true (& $customDetail $chosen) 'knowhow'
			}
		}
		elseif (-not $c) { & $note "$t is not a toolkit in the AI Library on $HostName, so it was left out." }
		elseif (-not $seen.ContainsKey("id:$k")) {
			$seen["id:$k"] = $true
			if (-not ($Counts[$c.Id] -gt 0)) { & $note "$($c.Id) returned no tools for your user, so it was left out." }
			elseif ($khIds.ContainsKey($k)) { & $skipped $c.Id }
			elseif ($inGroup.ContainsKey($k)) { & $note "Skipped $($c.Id): the $($inGroup[$k]) group in this list already has it." }
			elseif ($c.Type -eq 'CUSTOM') { & $new (& $customShort $c) (& $customUrl $c) $c.Name @($c) $true (& $customDetail $c) 'custom' }
			else {
				$short = ($k -replace '_toolkit$', '' -replace '[^a-z0-9]+', '-').Trim('-')
				if (-not $short) { $short = 'toolkit' }
				& $new $short (& $groupUrl @($c)) $c.Name @($c) $true $null 'single'
			}
		}
	}
}

function Format-ServerRow($Row) {
	if ($Row.PSObject.Properties['Note']) { return "note`t$($Row.Note)" }
	@($Row.Name, $Row.Url, $Row.Label, $Row.Tools, $(if ($Row.Selected) { 1 } else { 0 }), $Row.Toolkits, $Row.Kind) -join "`t"
}

# Parses the loopback request line: ok<TAB>code<TAB>state, or error<TAB>message.
function Get-CallbackResult([string]$RequestLine) {
	$m = [regex]::Match($RequestLine, '^GET /callback\?(\S*) HTTP')
	if (-not $m.Success) { return "error`tThe sign-in redirect could not be read." }
	$p = @{}
	foreach ($kv in $m.Groups[1].Value -split '&') {
		$i = $kv.IndexOf('=')
		if ($i -gt 0) { $p[[Uri]::UnescapeDataString($kv.Substring(0, $i))] = [Uri]::UnescapeDataString($kv.Substring($i + 1).Replace('+', ' ')) }
	}
	if ($p['error']) { return "error`t$($p['error'])$(if ($p['error_description']) { ': ' + $p['error_description'] })" }
	"ok`t$($p['code'])`t$($p['state'])"
}

# --- HTTP

function Get-HttpClient {
	if (-not $script:Http) {
		Add-Type -AssemblyName System.Net.Http
		$script:Http = New-Object System.Net.Http.HttpClient
		$script:Http.Timeout = [TimeSpan]::FromSeconds(60)
	}
	$script:Http
}

function New-HttpRequest([string]$Method, [string]$Url, [string]$Json, $Form, [hashtable]$Headers) {
	$req = New-Object System.Net.Http.HttpRequestMessage ([System.Net.Http.HttpMethod]::new($Method)), $Url
	# [string] turns $null into '', and Windows PowerShell fails any GET that carries a body, even an empty one.
	if ($Json) { $req.Content = New-Object System.Net.Http.StringContent $Json, ([Text.Encoding]::UTF8), 'application/json' }
	if ($null -ne $Form) {
		$pairs = New-Object 'System.Collections.Generic.Dictionary[string,string]'
		foreach ($k in $Form.Keys) { $pairs[$k] = [string]$Form[$k] }
		$req.Content = New-Object System.Net.Http.FormUrlEncodedContent (, $pairs)
	}
	if ($Headers) { foreach ($k in $Headers.Keys) { [void]$req.Headers.TryAddWithoutValidation($k, [string]$Headers[$k]) } }
	$req
}

function Read-HttpResponse($Task) {
	try { $resp = $Task.GetAwaiter().GetResult() } catch { return [pscustomobject]@{ Status = 0; Body = ''; Headers = $null; Error = $_.Exception.GetBaseException().Message } }
	$bytes = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
	[pscustomobject]@{ Status = [int]$resp.StatusCode; Body = [Text.Encoding]::UTF8.GetString($bytes); Headers = $resp.Headers; Error = $null }
}

function Invoke-Http([string]$Method, [string]$Url, [string]$Json = $null, $Form = $null, [hashtable]$Headers = $null) {
	$http = Get-HttpClient
	Read-HttpResponse ($http.SendAsync((New-HttpRequest $Method $Url $Json $Form $Headers)))
}

function ConvertFrom-JsonOrNull([string]$Text) {
	if (-not $Text -or -not $Text.Trim()) { return $null }
	try { ConvertFrom-Json $Text } catch { $null }
}

# --- Sign-in

function New-RandomBase64Url([int]$Bytes) {
	$b = New-Object byte[] $Bytes
	$rng = [Security.Cryptography.RandomNumberGenerator]::Create()
	$rng.GetBytes($b)
	ConvertTo-Base64Url $b
}

function ConvertTo-Base64Url([byte[]]$Bytes) {
	[Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Get-AuthorizeUrl([string]$Base, [string]$ClientId, [string]$Redirect, [string]$Challenge, [string]$State) {
	$q = [ordered]@{
		response_type = 'code'; client_id = $ClientId; redirect_uri = $Redirect; code_challenge = $Challenge
		code_challenge_method = 'S256'; state = $State; scope = 'ai:read ai:execute'; resource = "$Base/mcp"
	}
	"$Base/oauth2/authorize?" + (($q.Keys | ForEach-Object { $_ + '=' + [Uri]::EscapeDataString($q[$_]) }) -join '&')
}

function Wait-OAuthCallback($Listener, [int]$TimeoutSeconds) {
	$deadline = (Get-Date).AddSeconds($TimeoutSeconds)
	$page = '<!doctype html><title>Domo MCP Setup</title><body style="font-family:system-ui;margin:3em"><h2>Sign-in finished</h2><p>You can close this tab and go back to the terminal.</p></body>'
	$response = [Text.Encoding]::UTF8.GetBytes("HTTP/1.1 200 OK`r`nContent-Type: text/html; charset=utf-8`r`nConnection: close`r`nContent-Length: $([Text.Encoding]::UTF8.GetByteCount($page))`r`n`r`n$page")
	while ((Get-Date) -lt $deadline) {
		if (-not $Listener.Pending()) { Start-Sleep -Milliseconds 200; continue }
		$conn = $Listener.AcceptTcpClient()
		try {
			$conn.ReceiveTimeout = 5000
			$stream = $conn.GetStream()
			$line = (New-Object IO.StreamReader $stream).ReadLine()
			$stream.Write($response, 0, $response.Length)
			$stream.Flush()
		}
		catch { $line = $null }
		finally { $conn.Close() }
		# Browsers can open speculative connections, so keep accepting until the real callback arrives.
		if ($line -and $line.StartsWith('GET /callback?')) { return $line }
	}
	throw 'Timed out waiting for the Domo sign-in.'
}

function Connect-Domo([string]$Base, [string]$HostName) {
	$listener = New-Object System.Net.Sockets.TcpListener ([Net.IPAddress]::Loopback), 0
	$listener.Start()
	try {
		$redirect = "http://127.0.0.1:$($listener.LocalEndpoint.Port)/callback"
		$reg = @{ client_name = 'Domo MCP Setup'; redirect_uris = @($redirect); grant_types = @('authorization_code', 'refresh_token')
			response_types = @('code'); token_endpoint_auth_method = 'none' } | ConvertTo-Json -Compress
		$r = Invoke-Http POST "$Base/oauth2/register" $reg
		$client = ConvertFrom-JsonOrNull $r.Body
		if (-not $client -or -not $client.client_id) { throw "$HostName did not accept the sign-in registration: $($r.Error)$($r.Body)" }
		$script:SignIn = @{ Base = $Base; HostName = $HostName; Client = $client; RefreshToken = $null }

		$verifier = New-RandomBase64Url 48
		$challenge = ConvertTo-Base64Url ([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes($verifier)))
		$state = New-RandomBase64Url 16
		$authUrl = Get-AuthorizeUrl $Base $client.client_id $redirect $challenge $state

		Write-Host ''
		Write-Host "Opening your browser to sign in to $HostName."
		Write-Host 'If it does not open, go to:'
		Write-Host "  $authUrl"
		try { Start-Process $authUrl } catch { Write-Verbose "Could not open a browser: $($_.Exception.Message)" }

		$result = Get-CallbackResult (Wait-OAuthCallback $listener $DomoMcpLoginTimeout)
	}
	finally { $listener.Stop() }

	$parts = $result -split "`t"
	if ($parts[0] -eq 'error') { throw "Sign-in failed: $($parts[1])" }
	if ($parts[2] -ne $state) { throw 'Sign-in failed: the response did not match this request. Run the setup again.' }

	$form = @{ grant_type = 'authorization_code'; code = $parts[1]; redirect_uri = $redirect; client_id = $client.client_id
		code_verifier = $verifier; resource = "$Base/mcp" }
	$t = ConvertFrom-JsonOrNull (Invoke-Http POST "$Base/oauth2/token" -Form $form).Body
	if (-not $t -or -not $t.access_token) { throw "Sign-in failed: $(if ($t) { $t.error_description } else { 'no token returned' })" }
	$script:SignIn.RefreshToken = $t.refresh_token
	Write-Host 'Signed in.'
	$t.access_token
}

function Remove-SignInClient {
	$s = $script:SignIn
	$script:SignIn = $null
	if (-not $s) { return }
	$id = $s.Client.client_id
	if ($s.RefreshToken) {
		[void](Invoke-Http POST "$($s.Base)/oauth2/revoke" -Form @{ token = $s.RefreshToken; token_type_hint = 'refresh_token'; client_id = $id })
	}
	$status = 0
	if ($s.Client.registration_client_uri -and $s.Client.registration_access_token) {
		$status = (Invoke-Http DELETE $s.Client.registration_client_uri -Headers @{ Authorization = "Bearer $($s.Client.registration_access_token)" }).Status
	}
	if ($status -ne 204 -and $status -ne 404) { Write-Host "Note: could not delete the temporary sign-in client $id from $($s.HostName)." }
}

# --- Discovery

function Find-DomoToolkits([string]$Base, [string]$HostName, [string]$Suffix, [string]$Token, $ToolkitData, [bool]$IncludeCustom, [string[]]$Request) {
	Write-Host "Finding the MCP toolkits on $HostName..."
	$auth = @{ Authorization = "Bearer $Token" }
	$pages = @()
	$offset = 0
	while ($true) {
		$r = Invoke-Http POST "$Base/api/ai/v1/toolkits/search" "{`"offset`":$offset,`"limit`":50}" -Headers $auth
		$page = ConvertFrom-JsonOrNull $r.Body
		if (-not $page -or $null -eq $page.toolkits) { throw "Could not read the AI Library on $HostName. Your user needs the Use AI Services, Use AI Chat, and Use MCP grants." }
		$pages += $page
		$count = @($page.toolkits).Count
		$offset += $count
		$total = if ($page.pageContext) { $page.pageContext.totalCount } else { $null }
		if ($count -lt 50 -or ($null -ne $total -and $offset -ge $total)) { break }
	}
	$candidates = Get-CandidateToolkits $pages $ToolkitData $IncludeCustom $Request

	# Probe every toolkit at once: initialize, then initialized, then tools/list.
	$http = Get-HttpClient
	$accept = @{ Authorization = "Bearer $Token"; Accept = 'application/json, text/event-stream' }
	$init = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"domo-mcp-setup","version":"1"}}}'
	$probes = foreach ($c in $candidates) {
		[pscustomobject]@{ Id = $c.Id; Url = "$Base/mcp/toolkits/$($c.Id)"; Headers = $null; Task = $http.SendAsync((New-HttpRequest POST "$Base/mcp/toolkits/$($c.Id)" $init $null $accept)) }
	}
	foreach ($p in $probes) {
		$r = Read-HttpResponse $p.Task
		$h = $accept.Clone()
		if ($r.Headers) {
			$sid = $null
			if ($r.Headers.TryGetValues('mcp-session-id', [ref]$sid)) { $h['mcp-session-id'] = @($sid)[0] }
		}
		$p.Headers = $h
		$p.Task = $http.SendAsync((New-HttpRequest POST $p.Url '{"jsonrpc":"2.0","method":"notifications/initialized"}' $null $h))
	}
	foreach ($p in $probes) {
		[void](Read-HttpResponse $p.Task)
		$p.Task = $http.SendAsync((New-HttpRequest POST $p.Url '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' $null $p.Headers))
	}
	$counts = @{}
	foreach ($p in $probes) { $counts[$p.Id] = Get-ToolCount (Read-HttpResponse $p.Task).Body }

	$out = @(Get-ServerRows $candidates $counts $ToolkitData $HostName $Suffix $Request)
	foreach ($o in $out) { if ($o.PSObject.Properties['Note']) { Write-Host "Note: $($o.Note)" } }
	$rows = @($out | Where-Object { -not $_.PSObject.Properties['Note'] })
	if (-not $rows.Count -and $Request) { throw "None of the toolkits given can be set up on $HostName." }
	if (-not $rows.Count) { throw "No MCP toolkits on $HostName answered. Your user needs the Use AI Services, Use AI Chat, and Use MCP grants; ask a Domo admin." }
	$rows
}

function Select-Servers($Rows, [string]$HostName, [bool]$All) {
	$selected = @($Rows | ForEach-Object { $All -or $_.Selected })
	if ($All) { return $selected }
	while ($true) {
		Write-Host ''
		Write-Host "MCP servers for ${HostName}:"
		Write-Host ''
		for ($i = 0; $i -lt $Rows.Count; $i++) {
			$r = $Rows[$i]
			$mark = if ($selected[$i]) { 'x' } else { ' ' }
			Write-Host ('  [{0}] {1,2}  {2,-24} {3,4} tools  {4}' -f $mark, ($i + 1), $r.Label, $r.Tools, $r.Name)
			Write-Host "          $($r.Toolkits)"
		}
		Write-Host ''
		$answer = Read-Host 'Type numbers to toggle (e.g. 2 5), a = all, n = none, Enter = continue'
		if (-not $answer -or -not $answer.Trim()) { return $selected }
		foreach ($tok in ($answer -split '[\s,]+' | Where-Object { $_ })) {
			if ($tok -eq 'a') { for ($i = 0; $i -lt $selected.Count; $i++) { $selected[$i] = $true } }
			elseif ($tok -eq 'n') { for ($i = 0; $i -lt $selected.Count; $i++) { $selected[$i] = $false } }
			elseif ($tok -match '^[0-9]+$' -and [int]$tok -ge 1 -and [int]$tok -le $Rows.Count) { $selected[[int]$tok - 1] = -not $selected[[int]$tok - 1] }
			else { Write-Host "  Ignored `"$tok`"." }
		}
	}
}

# --- Clients

function Get-ClientFile([string]$Name) {
	switch ($Name) {
		'vscode' { Join-Path $env:APPDATA 'Code\User\mcp.json' }
		'copilot-cli' { Join-Path $(if ($env:COPILOT_HOME) { $env:COPILOT_HOME } else { Join-Path $HOME '.copilot' }) 'mcp-config.json' }
		'claude-code' { Join-Path $(if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { $HOME }) '.claude.json' }
		'antigravity' { Join-Path $HOME '.gemini\config\mcp_config.json' }
	}
}
function Get-ClientKey([string]$Name) { if ($Name -eq 'vscode') { 'servers' } else { 'mcpServers' } }
function Get-ClientStyle([string]$Name) { switch ($Name) { 'antigravity' { 'url' } 'copilot-cli' { 'copilot' } default { 'type-url' } } }
function Get-ClientLabel([string]$Name) {
	switch ($Name) { 'vscode' { 'VS Code (GitHub Copilot)' } 'copilot-cli' { 'GitHub Copilot CLI and GitHub Copilot desktop app' } 'claude-code' { 'Claude Code' } 'antigravity' { 'Antigravity' } }
}

function Resolve-Clients([string[]]$Names) {
	$out = New-Object System.Collections.ArrayList
	foreach ($n in ($Names -join ',') -split '[,\s]+' | Where-Object { $_ }) {
		$expanded = switch ($n.ToLowerInvariant()) {
			'copilot' { 'vscode', 'copilot-cli' }
			{ $_ -in 'vscode', 'copilot-cli', 'claude-code', 'antigravity' } { $_ }
			default { throw "Unknown client `"$n`". Choose from: copilot, vscode, copilot-cli, claude-code, antigravity." }
		}
		foreach ($e in $expanded) { if (-not $out.Contains($e)) { [void]$out.Add($e) } }
	}
	if (-not $out.Count) { [void]$out.Add('vscode'); [void]$out.Add('copilot-cli') }
	, $out
}

$script:ClientMenu = @(
	[pscustomobject]@{ Name = 'copilot'; Label = 'GitHub Copilot: VS Code, GitHub Copilot CLI, and GitHub Copilot desktop app (default)' }
	[pscustomobject]@{ Name = 'vscode'; Label = 'VS Code (GitHub Copilot) only' }
	[pscustomobject]@{ Name = 'copilot-cli'; Label = 'GitHub Copilot CLI and GitHub Copilot desktop app only' }
	[pscustomobject]@{ Name = 'claude-code'; Label = 'Claude Code' }
	[pscustomobject]@{ Name = 'antigravity'; Label = 'Antigravity' }
)

function ConvertFrom-ClientChoice([string]$Answer) {
	if (-not $Answer -or -not $Answer.Trim()) { return , @($script:ClientMenu[0].Name) }
	$names = @($script:ClientMenu | ForEach-Object { $_.Name })
	$out = @()
	foreach ($tok in ($Answer.ToLowerInvariant() -split '[\s,]+' | Where-Object { $_ })) {
		if ($tok -match '^[0-9]+$' -and [int]$tok -ge 1 -and [int]$tok -le $names.Count) { $out += $names[[int]$tok - 1] }
		elseif ($names -contains $tok) { $out += $tok }
		else { throw "No client `"$tok`"." }
	}
	, $out
}

function Select-Clients {
	if ([Console]::IsInputRedirected) { return , @($script:ClientMenu[0].Name) }
	Write-Host ''
	Write-Host 'Which AI client should get the Domo servers?'
	Write-Host ''
	for ($i = 0; $i -lt $script:ClientMenu.Count; $i++) { Write-Host ('  {0}  {1}' -f ($i + 1), $script:ClientMenu[$i].Label) }
	Write-Host ''
	while ($true) {
		$answer = Read-Host 'Type one or more numbers (e.g. 1 4), Enter = 1'
		try { return (ConvertFrom-ClientChoice $answer) } catch { Write-Host "  $($_.Exception.Message)" }
	}
}

function Write-ClientReport([string]$Name, [string]$Where, $Lines, [bool]$Removing = $Remove) {
	Write-Host ''
	Write-Host "$(Get-ClientLabel $Name): $Where"
	if ($Removing) { Write-Host $(if ($DryRun) { '  Would remove:' } else { '  Removed:' }) }
	else { Write-Host $(if ($DryRun) { '  Would add (= already there):' } else { '  Added (= already there):' }) }
	foreach ($line in $Lines) {
		$f = $line -split "`t"
		switch ($f[0]) {
			'added' { Write-Host "  + $($f[1])" -ForegroundColor Green }
			'removed' { Write-Host "  - $($f[1])" -ForegroundColor Yellow }
			'present' { Write-Host "  = $($f[1]) (already there)" }
			'conflict' { Write-Host "  ! $($f[1]): skipped, that name already points at $($f[2])" -ForegroundColor Yellow }
			'duplicate' { Write-Host "  ! $($f[1]): skipped, `"$($f[2])`" already uses the same URL" -ForegroundColor Yellow }
			'covered' { Write-Host "  ! $($f[1]): skipped, `"$($f[2])`" already has $($f[3])" -ForegroundColor Yellow }
			'replaced' {
				Write-Host "  - $($f[1]): removed, `"$($f[2])`" now has its toolkits" -ForegroundColor Yellow
				if ($Name -eq 'claude-code') { Write-Host "    To add it back: claude mcp add --transport http --scope user $($f[1]) $($f[3])" }
			}
			'overlap' { Write-Host "  ! $($f[1]): kept, but `"$($f[2])`" has all of its toolkits, so those tools load twice" -ForegroundColor Yellow }
			'partial' { Write-Host "  ! $($f[1]): kept, but it shares toolkits with `"$($f[2])`", so those tools load twice" -ForegroundColor Yellow }
			'backup' { Write-Host "  Backup: $($f[1])" }
			'comments' { Write-Host '  Note: comments in this file were not kept; the backup above has them.' }
		}
	}
}

function Find-ClaudeCommand {
	$cmd = Get-Command claude -ErrorAction SilentlyContinue | Select-Object -First 1
	if ($cmd) { return $cmd.Source }
	foreach ($p in (Join-Path $HOME '.local\bin\claude.exe'), (Join-Path $HOME '.claude\local\claude.exe')) { if (Test-Path -LiteralPath $p) { return $p } }
	$null
}

# Claude Code owns .claude.json, so it is only read here; changes go through the claude command.
function Get-ClaudeUserServers {
	$cfg = Read-JsonFast (Get-ClientFile 'claude-code')
	$servers = New-Object System.Collections.Specialized.OrderedDictionary
	if ($cfg -isnot [System.Collections.IDictionary]) { return $servers }
	# Windows PowerShell returns a generic Dictionary here, whose indexer throws on a missing key, so walk the keys.
	$mcp = $null
	foreach ($k in $cfg.Keys) { if ($k -ceq 'mcpServers') { $mcp = $cfg[$k] } }
	if ($mcp -isnot [System.Collections.IDictionary]) { return $servers }
	foreach ($k in $mcp.Keys) {
		$e = New-Object System.Collections.Specialized.OrderedDictionary
		$v = $mcp[$k]
		if ($v -is [System.Collections.IDictionary]) { foreach ($vk in $v.Keys) { $e[[string]$vk] = $v[$vk] } }
		$servers[[string]$k] = $e
	}
	$servers
}

function Set-ClaudeCode($Servers, [bool]$DryRun) {
	$claude = Find-ClaudeCommand
	if (-not $claude) { Write-Host ''; Write-Host 'Claude Code: skipped, the claude command was not found.'; return }
	$lines = @(Add-McpServers (Get-ClaudeUserServers) $Servers 'type-url')
	$script:MergeResults['claude-code'] = $lines
	Write-ClientReport 'claude-code' $(if ($DryRun) { 'would change user-scope servers' } else { 'user-scope servers' }) $lines
	if ($DryRun) { return }
	$added = @()
	$failed = $false
	foreach ($line in $lines) {
		$f = $line -split "`t"
		if ($f[0] -ne 'added') { continue }
		$err = & $claude mcp add --transport http --scope user $f[1] $f[2] 2>&1
		if ($LASTEXITCODE -eq 0) { $added += $f[1] } else { Write-Host "  ! $($f[1]): claude mcp add failed: $(@($err)[0])" -ForegroundColor Yellow; $failed = $true }
	}
	foreach ($line in $lines) {
		$f = $line -split "`t"
		if ($f[0] -ne 'replaced' -or $added -notcontains $f[2]) { continue }
		[void](& $claude mcp remove --scope user $f[1] 2>&1)
		if ($LASTEXITCODE -ne 0) { Write-Host "  ! $($f[1]): claude mcp remove failed" -ForegroundColor Yellow }
	}
	if (-not $added.Count) { return }
	$answer = Read-Host "Sign in to the $($added.Count) new Claude Code server(s) now? Each opens a browser tab. [Y/n]"
	if ($answer -match '^[nN]') { return }
	foreach ($name in $added) {
		Write-Host "  Signing in to $name..."
		& $claude mcp login $name
		if ($LASTEXITCODE -ne 0) { Write-Host "  ! ${name}: sign-in did not finish; run: claude mcp login $name" -ForegroundColor Yellow; $failed = $true }
	}
	if (-not $failed) { $script:ClaudeSignedIn = $true }
}

function Get-ClaudeOwnServers([string]$HostName, [string]$Suffix, [bool]$OnlyOld) {
	$existing = Get-ClaudeUserServers
	@($existing.Keys | Where-Object { Test-OwnServer $_ $existing[$_] $HostName $Suffix $OnlyOld })
}

function Remove-ClaudeCode([string]$HostName, [string]$Suffix, [bool]$DryRun, [bool]$OnlyOld = $false) {
	$claude = Find-ClaudeCommand
	if (-not $claude) { Write-Host ''; Write-Host 'Claude Code: skipped, the claude command was not found.'; return }
	$names = Get-ClaudeOwnServers $HostName $Suffix $OnlyOld
	Write-ClientReport 'claude-code' 'user-scope servers' @($names | ForEach-Object { "removed`t$_" }) $true
	if ($DryRun) { return }
	foreach ($n in $names) {
		[void](& $claude mcp remove --scope user $n 2>&1)
		if ($LASTEXITCODE -ne 0) { Write-Host "  ! ${n}: claude mcp remove failed" -ForegroundColor Yellow }
	}
}

# Earlier versions added one server per Domo toolkit. Keeping those next to the grouped servers loads every tool twice.
function Invoke-OldServerRemoval($Clients, [string]$HostName, [string]$Suffix, [bool]$DryRun, [string]$Stamp) {
	$found = [ordered]@{}
	foreach ($c in $Clients) {
		if ($c -eq 'claude-code') {
			if (-not (Find-ClaudeCommand)) { continue }
			$names = @(Get-ClaudeOwnServers $HostName $Suffix $true)
		}
		else {
			$names = @(Invoke-McpRemove (Get-ClientFile $c) (Get-ClientKey $c) $HostName $Suffix $false $Stamp $true | ForEach-Object { ($_ -split "`t")[1] })
		}
		if ($names.Count) { $found[$c] = $names }
	}
	if (-not $found.Count) { return }
	$total = 0
	foreach ($names in $found.Values) { $total += $names.Count }
	Write-Host ''
	Write-Host "Found $total server(s) from an earlier version of this setup, which added one server per toolkit:"
	foreach ($c in $found.Keys) { Write-Host "  $(Get-ClientLabel $c): $($found[$c] -join ' ')" }
	Write-Host 'The new servers include the same toolkits, so keeping both would load those tools twice.'
	if ($DryRun) { Write-Host 'A real run would offer to remove them first.'; return }
	if ([Console]::IsInputRedirected) { Write-Host 'Keeping them, since there is no terminal to ask on. To remove them, run again with -Remove first.'; return }
	$answer = Read-Host 'Remove them first? [Y/n]'
	if ($answer -match '^[nN]') { return }
	foreach ($c in $found.Keys) {
		if ($c -eq 'claude-code') { Remove-ClaudeCode $HostName $Suffix $false $true; continue }
		$file = Get-ClientFile $c
		Write-ClientReport $c $file (Invoke-McpRemove $file (Get-ClientKey $c) $HostName $Suffix $true $Stamp $true) $true
	}
}

# After Domo Build Know-How (All Tools) is set up, the basic and grouped servers it covers load the same tools again.
function Invoke-KnowHowRemoval($Clients, $Selected, [string]$HostName, [string]$Suffix, $ToolkitData, [bool]$DryRun, [string]$Stamp) {
	$kh = @($Selected | Where-Object { $_.Kind -eq 'knowhow' })
	if (-not $kh.Count) { return }
	$found = [ordered]@{}
	foreach ($c in $Clients) {
		$there = @($script:MergeResults[$c] | Where-Object { $f = $_ -split "`t"; ($f[0] -in 'added', 'present', 'duplicate') -and $f[1] -eq $kh[0].Name })
		if (-not $there.Count) { continue }
		if ($c -eq 'claude-code') { $names = @(Get-KnowHowDuplicates (Get-ClaudeUserServers) $HostName $Suffix $ToolkitData) }
		else { $names = @(Invoke-McpKnowHow (Get-ClientFile $c) (Get-ClientKey $c) $HostName $Suffix $ToolkitData $false $Stamp | ForEach-Object { ($_ -split "`t")[1] }) }
		if ($names.Count) { $found[$c] = $names }
	}
	if (-not $found.Count) { return }
	Write-Host ''
	Write-Host "$($kh[0].Label) has the tools of the basic, automation, content, and data groups, so these servers load the same tools again:"
	foreach ($c in $found.Keys) { Write-Host "  $(Get-ClientLabel $c): $($found[$c] -join ' ')" }
	if ($DryRun) { Write-Host 'A real run would offer to remove them.'; return }
	if ([Console]::IsInputRedirected) { Write-Host 'Keeping them, since there is no terminal to ask on.'; return }
	$answer = Read-Host 'Remove them? [Y/n]'
	if ($answer -match '^[nN]') { return }
	foreach ($c in $found.Keys) {
		if ($c -eq 'claude-code') {
			$claude = Find-ClaudeCommand
			Write-ClientReport 'claude-code' 'user-scope servers' @($found[$c] | ForEach-Object { "removed`t$_" }) $true
			foreach ($n in $found[$c]) {
				[void](& $claude mcp remove --scope user $n 2>&1)
				if ($LASTEXITCODE -ne 0) { Write-Host "  ! ${n}: claude mcp remove failed" -ForegroundColor Yellow }
			}
			continue
		}
		$file = Get-ClientFile $c
		Write-ClientReport $c $file (Invoke-McpKnowHow $file (Get-ClientKey $c) $HostName $Suffix $ToolkitData $true $Stamp) $true
	}
}

function Write-NextSteps($Clients) {
	$pending = @($Clients | Where-Object { -not ($_ -eq 'claude-code' -and $script:ClaudeSignedIn) })
	if (-not $pending.Count) { return }
	Write-Host ''
	Write-Host 'Next: sign in to each server in your client(s). Each Domo server asks once.'
	foreach ($c in $pending) {
		switch ($c) {
			'vscode' { Write-Host '  VS Code: open Chat in the sidebar, enter /mcp, then click the Authenticate button.' }
			'copilot-cli' {
				Write-Host '  GitHub Copilot CLI: in the terminal, enter copilot to start the CLI, then enter /mcp. On each domo-* server using the arrow keys or mouse to navigate, press enter or click, then arrow to and select Authenticate or press 5.'
				Write-Host '  GitHub Copilot desktop app: open Customize > Installed in the desktop app, then click Sign In on each domo-* server.'
			}
			'claude-code' { Write-Host '  Claude Code: in the terminal, enter claude to start the CLI, then enter /mcp. On each domo-* server using the arrow keys or mouse to navigate, press enter or click, then Authenticate.' }
			'antigravity' {
				Write-Host '  Antigravity CLI: in the terminal, enter agy to start the CLI, then enter /mcp. On each domo-* server using the arrow keys to navigate, press enter, then Authenticate.'
				Write-Host '  Antigravity desktop app or IDE: open Customizations > Installed > MCP Servers and click Authenticate on each domo-* server.'
			}
		}
	}
}

function Get-LocalToolkitData {
	if ($PSCommandPath) {
		$local = Join-Path (Split-Path -Parent $PSCommandPath) 'toolkits.json'
		if (Test-Path -LiteralPath $local) { return (Get-ToolkitData $local) }
	}
	$r = Invoke-Http GET "$DomoMcpRepoRaw/toolkits.json"
	if ($r.Status -eq 200) {
		$tmp = [IO.Path]::GetTempFileName()
		try { [IO.File]::WriteAllText($tmp, $r.Body); return (Get-ToolkitData $tmp) } finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
	}
	throw "Could not download the toolkit groups from $DomoMcpRepoRaw/toolkits.json. Run again, or use -Basic."
}

function Invoke-DomoMcpSetup {
	param([string]$Instance, [string[]]$Client, [string[]]$Toolkits, [bool]$All, [bool]$Basic, [bool]$IncludeCustom, [bool]$Remove, [bool]$DryRun)
	if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) { throw 'This script is for Windows. On macOS, use setup.sh.' }
	$request = $null
	if ($null -ne $Toolkits) {
		$request = @(Get-RequestTokens $Toolkits)
		if (-not $request.Count) { throw '-Toolkits needs at least one group or toolkit ID.' }
		if ($Basic -or $All -or $Remove) { throw "-Toolkits can't be combined with -Basic, -All, or -Remove." }
		if ($IncludeCustom) { Write-Host 'Note: -IncludeCustom is ignored with -Toolkits; list custom toolkits by ID instead.'; $IncludeCustom = $false }
	}
	$script:MergeResults = @{}
	[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
	# Windows PowerShell allows only 2 connections per host by default, which would serialize the toolkit probes.
	[Net.ServicePointManager]::DefaultConnectionLimit = [Math]::Max([Net.ServicePointManager]::DefaultConnectionLimit, 16)
	$clients = if ($Client) { Resolve-Clients $Client }
	$script:ClaudeSignedIn = $false

	$asked = -not $Instance
	if ($asked) { $Instance = Read-Host 'Domo instance (for example acme.domo.com)' }
	if (-not $Instance) { throw 'No instance given.' }
	$hostName = ConvertTo-DomoHost $Instance
	if ($asked) { Write-Host $(if ($Remove) { "Removing MCP servers for https://$hostName" } else { "Setting up MCP for https://$hostName" }) }
	if (-not $clients) { $clients = Resolve-Clients (Select-Clients) }
	$base = "https://$hostName"
	$suffix = Get-HostSuffix $hostName
	$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
	if ($DryRun) { Write-Host 'Dry run: nothing will be written.' }

	if ($Remove) {
		foreach ($c in $clients) {
			if ($c -eq 'claude-code') { Remove-ClaudeCode $hostName $suffix $DryRun; continue }
			$file = Get-ClientFile $c
			Write-ClientReport $c $file (Invoke-McpRemove $file (Get-ClientKey $c) $hostName $suffix (-not $DryRun) $stamp)
		}
		Write-Host ''
		return
	}

	if ($Basic) {
		$selected = @([pscustomobject]@{ Name = "domo-basic-$suffix"; Url = "$base/mcp"; Label = 'Basic'; Tools = '-'; Selected = $true; Toolkits = 'Domo' })
	}
	else {
		$meta = Invoke-Http GET "$base/.well-known/oauth-authorization-server"
		if ($meta.Status -eq 0) { throw "Could not reach $hostName ($($meta.Error)). Check the instance name and your network connection." }
		$as = ConvertFrom-JsonOrNull $meta.Body
		if (-not $as -or -not $as.registration_endpoint) { throw "$hostName does not look like a Domo instance with MCP sign-in." }

		$toolkitData = Get-LocalToolkitData
		try {
			$token = Connect-Domo $base $hostName
			$rows = @(Find-DomoToolkits $base $hostName $suffix $token $toolkitData $IncludeCustom $request)
		}
		finally { Remove-SignInClient }
		$picked = if ($request) { @($rows | ForEach-Object { $true }) } else { @(Select-Servers $rows $hostName $All) }
		$selected = @(for ($i = 0; $i -lt $rows.Count; $i++) { if ($picked[$i]) { $rows[$i] } })
		if (-not $selected.Count) { Write-Host 'No servers selected; nothing to do.'; return }
		Invoke-OldServerRemoval $clients $hostName $suffix $DryRun $stamp
	}

	foreach ($c in $clients) {
		if ($c -eq 'claude-code') { Set-ClaudeCode $selected $DryRun; continue }
		$file = Get-ClientFile $c
		$script:MergeResults[$c] = @(Invoke-McpMerge $file (Get-ClientKey $c) (Get-ClientStyle $c) (-not $DryRun) $stamp $selected)
		Write-ClientReport $c $file $script:MergeResults[$c]
	}
	Invoke-KnowHowRemoval $clients $selected $hostName $suffix $toolkitData $DryRun $stamp
	if (-not $DryRun) { Write-NextSteps $clients }
	Write-Host ''
}

if (-not $env:DOMO_MCP_SETUP_LIB) {
	try {
		Invoke-DomoMcpSetup -Instance $Instance -Client $Client -Toolkits $Toolkits -All $All.IsPresent -Basic $Basic.IsPresent -IncludeCustom $IncludeCustom.IsPresent -Remove $Remove.IsPresent -DryRun $DryRun.IsPresent
	}
	catch {
		Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
		# exit would close the window when this runs through irm | iex, so only set an exit code for -File runs.
		if ($PSCommandPath) { exit 1 }
	}
}
