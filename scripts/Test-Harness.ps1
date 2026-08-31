[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repositoryRoot = Split-Path -Parent $PSScriptRoot
$fixturePath = Join-Path $repositoryRoot 'fixture/present_starvation.rs'
$expectedFixtureSha256 = 'f5a0efa9f8970a1e5af5152b1c14b461e7f85389a14fbebcea206d79eb899730'
$entryPoints = [ordered]@{
    'Stage-Zed61469FourRowKit.ps1' = @(
        'AWorktree', 'AProductionSha', 'CWorktree', 'CProductionSha',
        'DWorktree', 'DProductionSha', 'CandidateWorktree',
        'CandidateProductionSha', 'CandidateName', 'OutputRoot'
    )
    'Invoke-Zed61469Matrix.ps1' = @('KitRoot', 'ArtifactRoot', 'Repetitions', 'Smoke')
    'Invoke-Zed61469MatrixRow.ps1' = @(
        'BinaryPath', 'Row', 'ProductionSha', 'EvidenceSha',
        'ExpectedBinarySha256', 'PresentMonPath',
        'ExpectedPresentMonSha256', 'ArtifactRoot', 'ProfilerOracle'
    )
}

$parseFailures = [Collections.Generic.List[string]]::new()
foreach ($script in Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1' -File) {
    $tokens = $null
    $parseErrors = $null
    [void] [Management.Automation.Language.Parser]::ParseFile(
        $script.FullName,
        [ref] $tokens,
        [ref] $parseErrors
    )
    foreach ($parseError in @($parseErrors)) {
        $parseFailures.Add("$($script.Name): $($parseError.Message)")
    }
}
if ($parseFailures.Count -ne 0) {
    throw "PowerShell parse failures:`n$($parseFailures -join [Environment]::NewLine)"
}

$actualFixtureSha256 = (Get-FileHash -LiteralPath $fixturePath -Algorithm SHA256).Hash.ToLowerInvariant()
if ($actualFixtureSha256 -ine $expectedFixtureSha256) {
    throw "Fixture SHA-256 mismatch: expected $expectedFixtureSha256, got $actualFixtureSha256"
}

foreach ($entry in $entryPoints.GetEnumerator()) {
    $scriptPath = Join-Path $PSScriptRoot $entry.Key
    if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
        throw "Missing public entry point: $scriptPath"
    }
    $command = Get-Command -Name $scriptPath -ErrorAction Stop
    foreach ($parameterName in $entry.Value) {
        if (-not $command.Parameters.ContainsKey($parameterName)) {
            throw "$($entry.Key) is missing parameter $parameterName"
        }
    }
}

$sourceFiles = @(
    Get-ChildItem -LiteralPath $repositoryRoot -File -Recurse |
        Where-Object {
            $_.Extension -in @('.md', '.ps1', '.rs', '.json') -and
            $_.FullName -ine $PSCommandPath
        }
)
$forbiddenPatterns = [ordered]@{
    'private machine path' = '(?i)[A-Z]:\\(?:Users|dev|vaults|chatter)\\'
    'email address' = '(?i)\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b'
    'agent command marker' = '(?i)\b[A-Z0-9_-]+\.exe\s+(exec|resume|-p)\b'
    'secret assignment' = '(?i)(password|secret|token|api[_-]?key)\s*[:=]\s*["''][^"'']+["'']'
}
foreach ($file in $sourceFiles) {
    $content = Get-Content -LiteralPath $file.FullName -Raw
    foreach ($pattern in $forbiddenPatterns.GetEnumerator()) {
        if ($content -match $pattern.Value) {
            throw "$($pattern.Key) found in $([IO.Path]::GetRelativePath($repositoryRoot, $file.FullName))"
        }
    }
}

[ordered]@{
    result = 'pass'
    powershell_files_parsed = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1' -File).Count
    fixture_sha256 = $actualFixtureSha256
    public_entry_points = @($entryPoints.Keys)
    source_files_scanned = $sourceFiles.Count
} | ConvertTo-Json -Depth 3
