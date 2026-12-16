# Runs setup.ps1's helpers against the shared fixtures in test/fixtures. Works on Windows PowerShell 5.1 and PowerShell 7.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$fix = Join-Path $root 'test/fixtures'
$env:DOMO_MCP_SETUP_LIB = '1'
. (Join-Path $root 'setup.ps1')

$script:Pass = 0
$script:Fail = 0
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("domo-mcp-tests-" + [guid]::NewGuid())
[void](New-Item -ItemType Directory -Path $tmp)

function Read-Text([string]$Path) {
	if (-not (Test-Path -LiteralPath $Path)) { return '' }
	([IO.File]::ReadAllText($Path) -replace "`r`n", "`n").TrimEnd("`n")
}
function Check([string]$Name, $Got, $Want) {
	$g = (@($Got) -join "`n").TrimEnd("`n")
	$w = (@($Want) -join "`n").TrimEnd("`n")
	if ($g -ceq $w) { $script:Pass++; Write-Host "  ok    $Name" }
	else {
		$script:Fail++
		Write-Host "  FAIL  $Name" -ForegroundColor Red
		Write-Host "        want: $($w -replace "`n", "`n              ")"
		Write-Host "        got:  $($g -replace "`n", "`n              ")"
	}
}
function Get-Kinds($Lines) {
	foreach ($l in $Lines) {
		$f = $l -split "`t"
		if ($f[0] -in 'backup', 'comments') { $f[0] } else { "$($f[0]) $($f[1])" }
	}
}
function Read-ServerTsv([string]$Path) {
	foreach ($line in (Read-Text $Path) -split "`n") {
		if (-not $line) { continue }
		$f = $line -split "`t"
		[pscustomobject]@{ Name = $f[0]; Url = $f[1]; Label = $f[2]; Tools = $f[3]; Selected = $f[4] -eq '1'; Toolkits = $f[5]; Kind = $f[6] }
	}
}

try {
	Write-Host 'ConvertTo-DomoHost / Get-HostSuffix'
	foreach ($pair in 'acme|acme.domo.com|acme', 'ACME.domo.com|acme.domo.com|acme', 'https://acme.domo.com/page/1?x=y|acme.domo.com|acme',
		'domo.demo.domo.com|domo.demo.domo.com|domo-demo', 'https://x.domo.com:443/|x.domo.com|x') {
		$input_, $hostName, $suffix = $pair -split '\|'
		$got = ConvertTo-DomoHost $input_
		Check "$input_ -> $hostName" $got $hostName
		Check "$hostName suffix -> $suffix" (Get-HostSuffix $got) $suffix
	}
	$rejected = $false
	try { [void](ConvertTo-DomoHost 'bad host!') } catch { $rejected = $true }
	Check "rejects 'bad host!'" $rejected $true

	Write-Host 'merge'
	$defaultServers = @(Read-ServerTsv (Join-Path $fix 'merge/servers.tsv'))
	foreach ($dir in Get-ChildItem -Directory (Join-Path $fix 'merge') | Sort-Object Name) {
		$name = $dir.Name
		$own = Join-Path $dir.FullName 'servers.tsv'
		$servers = if (Test-Path -LiteralPath $own) { @(Read-ServerTsv $own) } else { $defaultServers }
		$key, $style = (Read-Text (Join-Path $dir.FullName 'case')) -split ' '
		$caseDir = Join-Path $tmp "merge-$name"
		[void](New-Item -ItemType Directory -Path $caseDir)
		$file = Join-Path $caseDir 'config.json'
		$input_ = Join-Path $dir.FullName 'input.json'
		if (Test-Path -LiteralPath $input_) { Copy-Item -LiteralPath $input_ -Destination $file }

		[void](Invoke-McpMerge $file $key $style $false 'dry' $servers)
		if (Test-Path -LiteralPath $input_) { Check "${name}: dry run leaves the file alone" (Read-Text $file) (Read-Text $input_) }
		else { Check "${name}: dry run creates nothing" (Test-Path -LiteralPath $file) $false }

		$out = @(Invoke-McpMerge $file $key $style $true 't1' $servers)
		Check "${name}: results" (Get-Kinds $out) (Read-Text (Join-Path $dir.FullName 'expected.txt'))
		Check "${name}: file" (Read-Text $file) (Read-Text (Join-Path $dir.FullName 'expected.json'))
		if ((Read-Text (Join-Path $dir.FullName 'expected.txt')) -match '(?m)^backup$') {
			Check "${name}: backup is the original" (Read-Text "$file.bak-t1") (Read-Text $input_)
		}

		$again = @(Get-Kinds @(Invoke-McpMerge $file $key $style $true 't2' $servers))
		Check "${name}: second run adds nothing" @($again | Where-Object { $_ -like 'added*' }).Count 0
		Check "${name}: second run leaves the file alone" (Read-Text $file) (Read-Text (Join-Path $dir.FullName 'expected.json'))
	}

	Write-Host 'remove'
	foreach ($dir in Get-ChildItem -Directory (Join-Path $fix 'remove') | Sort-Object Name) {
		$name = $dir.Name
		$key, $hostName, $suffix, $only = (Read-Text (Join-Path $dir.FullName 'case')) -split ' '
		$old = $only -eq 'old'
		$caseDir = Join-Path $tmp "remove-$name"
		[void](New-Item -ItemType Directory -Path $caseDir)
		$file = Join-Path $caseDir 'config.json'
		$input_ = Join-Path $dir.FullName 'input.json'
		Copy-Item -LiteralPath $input_ -Destination $file
		$out = @(Invoke-McpRemove $file $key $hostName $suffix $true 't1' $old)
		Check "${name}: results" (Get-Kinds $out) (Read-Text (Join-Path $dir.FullName 'expected.txt'))
		Check "${name}: file" (Read-Text $file) (Read-Text (Join-Path $dir.FullName 'expected.json'))
		Check "${name}: missing file is fine" @(Invoke-McpRemove (Join-Path $tmp 'none.json') $key $hostName $suffix $true 't1' $old).Count 0
		[void](Invoke-McpMerge $file $key 'type-url' $true 't1' $defaultServers)
		Check "${name}: a second save in the same run keeps the original backup" (Read-Text "$file.bak-t1") (Read-Text $input_)
	}

	Write-Host 'discovery naming'
	$data = Get-ToolkitData (Join-Path $root 'toolkits.json')
	$pages = @(Get-ChildItem (Join-Path $fix 'naming/catalog') -Filter 'catalog-*.json' | Sort-Object Name | ForEach-Object { ConvertFrom-Json ([IO.File]::ReadAllText($_.FullName)) })
	$counts = @{}
	foreach ($f in Get-ChildItem (Join-Path $fix 'naming/probe') -Filter '*.body') { $counts[$f.BaseName] = Get-ToolCount ([IO.File]::ReadAllText($f.FullName)) }
	foreach ($c in 0, 1) {
		$cand = Get-CandidateToolkits $pages $data ([bool]$c)
		$rows = @(Get-ServerRows $cand $counts $data 'acme.domo.com' 'acme' | ForEach-Object { Format-ServerRow $_ })
		Check "include custom = $c" $rows (Read-Text (Join-Path $fix "naming/expected-custom-$c.tsv"))
	}
	$khPages = @(Get-ChildItem (Join-Path $fix 'knowhow/catalog') -Filter 'catalog-*.json' | Sort-Object Name | ForEach-Object { ConvertFrom-Json ([IO.File]::ReadAllText($_.FullName)) })
	$khCounts = @{}
	foreach ($f in Get-ChildItem (Join-Path $fix 'knowhow/probe') -Filter '*.body') { $khCounts[$f.BaseName] = Get-ToolCount ([IO.File]::ReadAllText($f.FullName)) }
	$cand = Get-CandidateToolkits $khPages $data $true
	$rows = @(Get-ServerRows $cand $khCounts $data 'acme.domo.com' 'acme' | ForEach-Object { Format-ServerRow $_ })
	Check 'include custom names know-how' $rows (Read-Text (Join-Path $fix 'knowhow/expected-custom-1.tsv'))

	Write-Host '-Toolkits'
	foreach ($dir in Get-ChildItem -Directory (Join-Path $fix 'request') | Sort-Object Name) {
		$name = $dir.Name
		$fixture, $request = (Read-Text (Join-Path $dir.FullName 'case')) -split ' ', 2
		$pages = @(Get-ChildItem (Join-Path $fix "$fixture/catalog") -Filter 'catalog-*.json' | Sort-Object Name | ForEach-Object { ConvertFrom-Json ([IO.File]::ReadAllText($_.FullName)) })
		$counts = @{}
		foreach ($f in Get-ChildItem (Join-Path $fix "$fixture/probe") -Filter '*.body') { $counts[$f.BaseName] = Get-ToolCount ([IO.File]::ReadAllText($f.FullName)) }
		$cand = Get-CandidateToolkits $pages $data $false @($request)
		Check "${name}: probes only what was asked for" @($cand | ForEach-Object { $_.Id }) (Read-Text (Join-Path $dir.FullName 'candidates.txt'))
		$rows = @(Get-ServerRows $cand $counts $data 'acme.domo.com' 'acme' @($request) | ForEach-Object { Format-ServerRow $_ })
		Check "${name}: servers and notes" $rows (Read-Text (Join-Path $dir.FullName 'expected.tsv'))
	}

	Write-Host 'know-how removal'
	$dir = Join-Path $fix 'knowhow/remove'
	$key, $hostName, $suffix = (Read-Text (Join-Path $dir 'case')) -split ' '
	$caseDir = Join-Path $tmp 'knowhow'
	[void](New-Item -ItemType Directory -Path $caseDir)
	$file = Join-Path $caseDir 'config.json'
	Copy-Item -LiteralPath (Join-Path $dir 'input.json') -Destination $file
	$want = Read-Text (Join-Path $dir 'expected.txt')
	Check 'dry run finds them' (Get-Kinds @(Invoke-McpKnowHow $file $key $hostName $suffix $data $false 't1')) (@($want -split "`n" | Where-Object { $_ -ne 'backup' }))
	Check 'dry run leaves the file alone' (Read-Text $file) (Read-Text (Join-Path $dir 'input.json'))
	Check 'results' (Get-Kinds @(Invoke-McpKnowHow $file $key $hostName $suffix $data $true 't1')) $want
	Check 'file' (Read-Text $file) (Read-Text (Join-Path $dir 'expected.json'))

	Write-Host 'http requests'
	Add-Type -AssemblyName System.Net.Http
	Check 'GET has no body' ($null -eq (New-HttpRequest GET 'https://acme.domo.com/' $null $null $null).Content) $true
	Check 'POST keeps its JSON' (New-HttpRequest POST 'https://acme.domo.com/' '{}' $null $null).Content.ReadAsStringAsync().GetAwaiter().GetResult() '{}'

	Write-Host 'sign-in callback'
	Check 'code and state' (Get-CallbackResult 'GET /callback?code=a%2Fb&state=s1 HTTP/1.1') "ok`ta/b`ts1"
	Check 'error' (Get-CallbackResult 'GET /callback?error=access_denied&error_description=User+said+no HTTP/1.1') "error`taccess_denied: User said no"

	Write-Host 'clients'
	Check 'copilot expands' ((Resolve-Clients @('copilot')) -join ' ') 'vscode copilot-cli'
	Check 'comma list, deduped' ((Resolve-Clients @('claude-code,vscode', 'copilot')) -join ' ') 'claude-code vscode copilot-cli'
	Check 'menu: Enter picks copilot' ((ConvertFrom-ClientChoice '') -join ' ') 'copilot'
	Check 'menu: numbers and names' ((ConvertFrom-ClientChoice '4, 2 Antigravity') -join ' ') 'claude-code vscode antigravity'
	$rejected = try { [void](ConvertFrom-ClientChoice '6'); 'accepted' } catch { 'rejected' }
	Check 'menu: rejects 6' $rejected 'rejected'
}
finally {
	Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
	Remove-Item Env:\DOMO_MCP_SETUP_LIB -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "$script:Pass passed, $script:Fail failed"
if ($script:Fail) { exit 1 }
