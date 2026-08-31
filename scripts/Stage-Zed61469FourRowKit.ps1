[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $AWorktree,
    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-fA-F]{40}$')]
    [string] $AProductionSha,

    [Parameter(Mandatory)]
    [string] $CWorktree,
    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-fA-F]{40}$')]
    [string] $CProductionSha,

    [Parameter(Mandatory)]
    [string] $DWorktree,
    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-fA-F]{40}$')]
    [string] $DProductionSha,

    [Parameter(Mandatory)]
    [string] $CandidateWorktree,
    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-fA-F]{40}$')]
    [string] $CandidateProductionSha,

    [ValidatePattern('^[A-Za-z][A-Za-z0-9_-]{0,15}$')]
    [string] $CandidateName = 'I',

    [Parameter(Mandatory)]
    [string] $OutputRoot,

    [string] $BuildRoot,

    [switch] $ValidateInputsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# This script builds and stages the fixture. It never starts a staged executable.
$frozenBaseSha = '399258feeaf90ad8a3a208c99221ee87b6452f38'
$fixtureRelativePath = 'crates/gpui/examples/present_starvation.rs'
$eventsRelativePath = 'crates/gpui_windows/src/events.rs'
$platformRelativePath = 'crates/gpui_windows/src/platform.rs'
$cargoLockRelativePath = 'Cargo.lock'
$manifestFileName = 'build-manifest.json'

$requestedRows = @(
    [ordered]@{
        name = 'a'
        description = 'frozen-main control'
        worktree = $AWorktree
        production_sha = $AProductionSha.ToLowerInvariant()
        production_relation = 'frozen-base'
        is_candidate = $false
    },
    [ordered]@{
        name = 'c'
        description = 'post-key request-frame fix'
        worktree = $CWorktree
        production_sha = $CProductionSha.ToLowerInvariant()
        production_relation = 'linear-descendant-of-frozen-base'
        is_candidate = $false
    },
    [ordered]@{
        name = 'd'
        description = 'rebased-pr-61632'
        worktree = $DWorktree
        production_sha = $DProductionSha.ToLowerInvariant()
        production_relation = 'linear-descendant-of-frozen-base'
        is_candidate = $false
    },
    [ordered]@{
        name = $CandidateName.ToLowerInvariant()
        description = 'general-message-fairness-candidate'
        worktree = $CandidateWorktree
        production_sha = $CandidateProductionSha.ToLowerInvariant()
        production_relation = 'linear-descendant-of-frozen-base'
        is_candidate = $true
    }
)

function Resolve-ExistingDirectory {
    param(
        [Parameter(Mandatory)]
        [string] $Path,
        [Parameter(Mandatory)]
        [string] $Description
    )

    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    if (-not $item.PSIsContainer) {
        throw "$Description is not a directory: $Path"
    }
    $item.FullName
}

function Resolve-NewPath {
    param([Parameter(Mandatory)] [string] $Path)

    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Test-PathInside {
    param(
        [Parameter(Mandatory)] [string] $Candidate,
        [Parameter(Mandatory)] [string] $Parent
    )

    $candidatePath = [IO.Path]::GetFullPath($Candidate).TrimEnd('\', '/')
    $parentPath = [IO.Path]::GetFullPath($Parent).TrimEnd('\', '/')
    if ($candidatePath.Equals($parentPath, [StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }
    $candidatePath.StartsWith(
        $parentPath + [IO.Path]::DirectorySeparatorChar,
        [StringComparison]::OrdinalIgnoreCase
    )
}

function Invoke-GitLines {
    param(
        [Parameter(Mandatory)] [string] $Worktree,
        [Parameter(Mandatory)] [string[]] $GitArguments
    )

    $commandOutput = @(& git -C $Worktree @GitArguments 2>&1 | ForEach-Object { $_.ToString() })
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        $detail = ($commandOutput -join [Environment]::NewLine).Trim()
        throw "git $($GitArguments -join ' ') failed in $Worktree with exit code ${exitCode}: $detail"
    }
    $commandOutput
}

function Invoke-GitScalar {
    param(
        [Parameter(Mandatory)] [string] $Worktree,
        [Parameter(Mandatory)] [string[]] $GitArguments
    )

    $commandOutput = @(Invoke-GitLines -Worktree $Worktree -GitArguments $GitArguments)
    if ($commandOutput.Count -ne 1 -or [string]::IsNullOrWhiteSpace($commandOutput[0])) {
        throw "git $($GitArguments -join ' ') returned $($commandOutput.Count) lines; expected one."
    }
    $commandOutput[0].Trim()
}

function Get-GitBlobSha256 {
    param(
        [Parameter(Mandatory)] [string] $Worktree,
        [Parameter(Mandatory)] [string] $Commit,
        [Parameter(Mandatory)] [string] $Path
    )

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = 'git'
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    foreach ($argument in @('-C', $Worktree, 'cat-file', 'blob', "${Commit}:$Path")) {
        [void] $startInfo.ArgumentList.Add($argument)
    }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        if (-not $process.Start()) {
            throw 'git cat-file did not start.'
        }
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $hash = $sha256.ComputeHash($process.StandardOutput.BaseStream)
        $process.WaitForExit()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) {
            throw "git cat-file failed in $Worktree with exit code $($process.ExitCode): $stderr"
        }
        ([Convert]::ToHexString($hash)).ToLowerInvariant()
    } finally {
        $sha256.Dispose()
        if (-not $process.HasExited) {
            $process.Kill($true)
            $process.WaitForExit()
        }
        $process.Dispose()
    }
}

function Get-CommitParents {
    param(
        [Parameter(Mandatory)] [string] $Worktree,
        [Parameter(Mandatory)] [string] $Commit
    )

    $commitLine = Invoke-GitScalar -Worktree $Worktree -GitArguments @(
        'rev-list', '--parents', '--max-count=1', $Commit
    )
    $parts = @($commitLine -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($parts.Count -lt 1 -or $parts[0] -ine $Commit) {
        throw "Could not parse parents for commit $Commit in $Worktree."
    }
    @($parts | Select-Object -Skip 1)
}

function Get-OptionalApplication {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [string[]] $FallbackPaths = @()
    )

    $command = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($null -ne $command) {
        return $command.Source
    }
    foreach ($fallbackPath in $FallbackPaths) {
        if (Test-Path -LiteralPath $fallbackPath -PathType Leaf) {
            return (Resolve-Path -LiteralPath $fallbackPath).Path
        }
    }
    $null
}

function Invoke-ApplicationLines {
    param(
        [Parameter(Mandatory)] [string] $Executable,
        [Parameter(Mandatory)] [string[]] $Arguments,
        [Parameter(Mandatory)] [string] $WorkingDirectory
    )

    Push-Location -LiteralPath $WorkingDirectory
    try {
        $commandOutput = @(& $Executable @Arguments 2>&1 | ForEach-Object { $_.ToString() })
        $exitCode = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    if ($exitCode -ne 0) {
        $detail = ($commandOutput -join [Environment]::NewLine).Trim()
        throw "$Executable $($Arguments -join ' ') failed with exit code ${exitCode}: $detail"
    }
    $commandOutput
}

function Get-ApplicationVersion {
    param(
        [string] $Executable,
        [string[]] $Arguments,
        [string] $WorkingDirectory
    )

    if ([string]::IsNullOrWhiteSpace($Executable)) {
        return [ordered]@{
            status = 'not-installed'
            path = $null
            version = $null
        }
    }
    try {
        $versionLines = @(Invoke-ApplicationLines `
                -Executable $Executable `
                -Arguments $Arguments `
                -WorkingDirectory $WorkingDirectory)
        [ordered]@{
            status = 'available'
            path = $Executable
            version = ($versionLines -join "`n").Trim()
        }
    } catch {
        [ordered]@{
            status = 'installed-but-version-query-failed'
            path = $Executable
            version = $null
            reason = $_.Exception.Message
        }
    }
}

function Get-SymbolIdentity {
    param(
        [Parameter(Mandatory)] [string] $ExecutablePath,
        [Parameter(Mandatory)] [string] $PdbPath,
        [string] $LlvmReadObjPath,
        [string] $LlvmPdbUtilPath,
        [Parameter(Mandatory)] [string] $WorkingDirectory
    )

    $identity = [ordered]@{
        status = 'unverified'
        verified_match = $false
        executable = [ordered]@{
            guid = $null
            age = $null
            pdb_file_name = $null
        }
        pdb = [ordered]@{
            guid = $null
            age = $null
        }
        reason = $null
    }

    $missingTools = @()
    if ([string]::IsNullOrWhiteSpace($LlvmReadObjPath)) {
        $missingTools += 'llvm-readobj'
    }
    if ([string]::IsNullOrWhiteSpace($LlvmPdbUtilPath)) {
        $missingTools += 'llvm-pdbutil'
    }
    if ($missingTools.Count -ne 0) {
        $identity.status = 'symbol-tools-unavailable'
        $identity.reason = "Cannot verify CodeView/PDB identity; missing: $($missingTools -join ', ')."
        return $identity
    }

    try {
        $readObjOutput = @(
            Invoke-ApplicationLines `
                -Executable $LlvmReadObjPath `
                -Arguments @('--coff-debug-directory', $ExecutablePath) `
                -WorkingDirectory $WorkingDirectory
        ) -join "`n"
        $pdbOutput = @(
            Invoke-ApplicationLines `
                -Executable $LlvmPdbUtilPath `
                -Arguments @('dump', '-summary', $PdbPath) `
                -WorkingDirectory $WorkingDirectory
        ) -join "`n"

        $exeGuidMatch = [regex]::Match(
            $readObjOutput,
            'PDBGUID:\s*(\{[0-9A-Fa-f-]+\})',
            [Text.RegularExpressions.RegexOptions]::IgnoreCase
        )
        $exeAgeMatch = [regex]::Match(
            $readObjOutput,
            'PDBAge:\s*(\d+)',
            [Text.RegularExpressions.RegexOptions]::IgnoreCase
        )
        $exeNameMatch = [regex]::Match(
            $readObjOutput,
            'PDBFileName:\s*([^\r\n]+)',
            [Text.RegularExpressions.RegexOptions]::IgnoreCase
        )
        $pdbGuidMatch = [regex]::Match(
            $pdbOutput,
            '(?m)^\s*GUID:\s*(\{[0-9A-Fa-f-]+\})\s*$',
            [Text.RegularExpressions.RegexOptions]::IgnoreCase
        )
        $pdbAgeMatch = [regex]::Match(
            $pdbOutput,
            '(?m)^\s*Age:\s*(\d+)\s*$',
            [Text.RegularExpressions.RegexOptions]::IgnoreCase
        )

        if (-not (
                $exeGuidMatch.Success -and
                $exeAgeMatch.Success -and
                $exeNameMatch.Success -and
                $pdbGuidMatch.Success -and
                $pdbAgeMatch.Success
            )) {
            $identity.status = 'symbol-output-unparsed'
            $identity.reason = 'LLVM tools ran, but their output did not contain every expected identity field.'
            return $identity
        }

        $exeGuid = $exeGuidMatch.Groups[1].Value.ToUpperInvariant()
        $exeAge = [int] $exeAgeMatch.Groups[1].Value
        $pdbGuid = $pdbGuidMatch.Groups[1].Value.ToUpperInvariant()
        $pdbAge = [int] $pdbAgeMatch.Groups[1].Value
        $identity.executable.guid = $exeGuid
        $identity.executable.age = $exeAge
        $identity.executable.pdb_file_name = $exeNameMatch.Groups[1].Value.Trim()
        $identity.pdb.guid = $pdbGuid
        $identity.pdb.age = $pdbAge
        $identity.verified_match = $exeGuid -eq $pdbGuid -and $exeAge -eq $pdbAge
        $identity.status = if ($identity.verified_match) { 'verified-match' } else { 'mismatch' }
        if (-not $identity.verified_match) {
            $identity.reason = 'The staged PDB GUID/age does not match the executable CodeView record.'
        }
        $identity
    } catch {
        $identity.status = 'symbol-query-failed'
        $identity.reason = $_.Exception.Message
        $identity
    }
}

function Write-Manifest {
    param(
        [Parameter(Mandatory)] $Manifest,
        [Parameter(Mandatory)] [string] $Path
    )

    $Manifest | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $Path -Encoding utf8
}

$cargoPath = Get-OptionalApplication -Name 'cargo'
$rustcPath = Get-OptionalApplication -Name 'rustc'
if ([string]::IsNullOrWhiteSpace($cargoPath)) {
    throw 'cargo was not found on PATH.'
}
if ([string]::IsNullOrWhiteSpace($rustcPath)) {
    throw 'rustc was not found on PATH.'
}

$llvmReadObjPath = Get-OptionalApplication `
    -Name 'llvm-readobj' `
    -FallbackPaths @('C:/Program Files/LLVM/bin/llvm-readobj.exe')
$llvmPdbUtilPath = Get-OptionalApplication `
    -Name 'llvm-pdbutil' `
    -FallbackPaths @('C:/Program Files/LLVM/bin/llvm-pdbutil.exe')
$visualStudioNinjaPath = 'C:/Program Files/Microsoft Visual Studio/18/Professional/Common7/IDE/CommonExtensions/Microsoft/CMake/Ninja/ninja.exe'
$effectiveCmakeGenerator = $env:CMAKE_GENERATOR
$effectiveCmakeMakeProgram = $env:CMAKE_MAKE_PROGRAM
if (
    [string]::IsNullOrWhiteSpace($effectiveCmakeGenerator) -and
    (Test-Path -LiteralPath $visualStudioNinjaPath -PathType Leaf)
) {
    $effectiveCmakeGenerator = 'Ninja'
    $effectiveCmakeMakeProgram = (Resolve-Path -LiteralPath $visualStudioNinjaPath).Path
}

$validatedRows = @(
    foreach ($requestedRow in $requestedRows) {
        $worktree = Resolve-ExistingDirectory `
            -Path $requestedRow.worktree `
            -Description "Row $($requestedRow.name.ToUpperInvariant()) evidence worktree"
        if (-not (Test-Path -LiteralPath (Join-Path $worktree 'crates/gpui/Cargo.toml') -PathType Leaf)) {
            throw "Row $($requestedRow.name.ToUpperInvariant()) is not a Zed/GPUI worktree: $worktree"
        }

        $worktreeStatus = @(Invoke-GitLines -Worktree $worktree -GitArguments @(
                'status', '--porcelain=v1', '--untracked-files=all'
            ))
        if ($worktreeStatus.Count -ne 0) {
            throw "Row $($requestedRow.name.ToUpperInvariant()) worktree is not clean:`n$($worktreeStatus -join [Environment]::NewLine)"
        }

        $resolvedBase = Invoke-GitScalar -Worktree $worktree -GitArguments @(
            'rev-parse', '--verify', "${frozenBaseSha}^{commit}"
        )
        if ($resolvedBase -ine $frozenBaseSha) {
            throw "Row $($requestedRow.name.ToUpperInvariant()) resolves the frozen base to unexpected commit $resolvedBase."
        }
        $productionSha = Invoke-GitScalar -Worktree $worktree -GitArguments @(
            'rev-parse', '--verify', "$($requestedRow.production_sha)^{commit}"
        )
        if ($productionSha -ine $requestedRow.production_sha) {
            throw "Row $($requestedRow.name.ToUpperInvariant()) production SHA did not resolve exactly."
        }
        $evidenceHead = Invoke-GitScalar -Worktree $worktree -GitArguments @('rev-parse', 'HEAD')

        $productionParents = @(Get-CommitParents -Worktree $worktree -Commit $productionSha)
        $productionCommitCount = [int] (Invoke-GitScalar -Worktree $worktree -GitArguments @(
                'rev-list', '--count', "$frozenBaseSha..$productionSha"
            ))
        $productionMergeCount = [int] (Invoke-GitScalar -Worktree $worktree -GitArguments @(
                'rev-list', '--count', '--merges', "$frozenBaseSha..$productionSha"
            ))
        if ($requestedRow.production_relation -eq 'frozen-base') {
            if ($productionSha -ine $frozenBaseSha) {
                throw "Row A production must equal frozen base $frozenBaseSha; got $productionSha."
            }
            if ($productionCommitCount -ne 0) {
                throw "Row A production unexpectedly has $productionCommitCount commits after the frozen base."
            }
        } else {
            $productionMergeBase = Invoke-GitScalar -Worktree $worktree -GitArguments @(
                'merge-base', $frozenBaseSha, $productionSha
            )
            if (
                $productionMergeBase -ine $frozenBaseSha -or
                $productionCommitCount -lt 1 -or
                $productionMergeCount -ne 0
            ) {
                throw "Row $($requestedRow.name.ToUpperInvariant()) production must be a merge-free linear descendant of frozen base $frozenBaseSha."
            }
        }

        $evidenceParents = @(Get-CommitParents -Worktree $worktree -Commit $evidenceHead)
        $evidenceCommitCount = [int] (Invoke-GitScalar -Worktree $worktree -GitArguments @(
                'rev-list', '--count', "$productionSha..$evidenceHead"
            ))
        $evidenceMergeCount = [int] (Invoke-GitScalar -Worktree $worktree -GitArguments @(
                'rev-list', '--count', '--merges', "$productionSha..$evidenceHead"
            ))
        $evidenceMergeBase = Invoke-GitScalar -Worktree $worktree -GitArguments @(
            'merge-base', $productionSha, $evidenceHead
        )
        if (
            $evidenceMergeBase -ine $productionSha -or
            $evidenceCommitCount -lt 1 -or
            $evidenceMergeCount -ne 0
        ) {
            throw "Row $($requestedRow.name.ToUpperInvariant()) evidence HEAD must be a merge-free linear descendant of production $productionSha."
        }

        $changedPaths = @(Invoke-GitLines -Worktree $worktree -GitArguments @(
                'diff', '--name-only', "$productionSha..$evidenceHead", '--'
            ))
        if ($changedPaths.Count -ne 1 -or $changedPaths[0] -cne $fixtureRelativePath) {
            throw "Row $($requestedRow.name.ToUpperInvariant()) evidence commit must change only $fixtureRelativePath; got: $($changedPaths -join ', ')"
        }

        $fixturePath = Join-Path $worktree $fixtureRelativePath
        if (-not (Test-Path -LiteralPath $fixturePath -PathType Leaf)) {
            throw "Row $($requestedRow.name.ToUpperInvariant()) fixture is missing: $fixturePath"
        }
        $fixtureBlob = Invoke-GitScalar -Worktree $worktree -GitArguments @(
            'rev-parse', "${evidenceHead}:$fixtureRelativePath"
        )
        $workingFixtureBlob = Invoke-GitScalar -Worktree $worktree -GitArguments @(
            'hash-object', '--', $fixturePath
        )
        if ($fixtureBlob -ine $workingFixtureBlob) {
            throw "Row $($requestedRow.name.ToUpperInvariant()) fixture on disk does not match evidence HEAD."
        }

        $productionEventsBlob = Invoke-GitScalar -Worktree $worktree -GitArguments @(
            'rev-parse', "${productionSha}:$eventsRelativePath"
        )
        $productionPlatformBlob = Invoke-GitScalar -Worktree $worktree -GitArguments @(
            'rev-parse', "${productionSha}:$platformRelativePath"
        )
        $evidenceEventsBlob = Invoke-GitScalar -Worktree $worktree -GitArguments @(
            'rev-parse', "${evidenceHead}:$eventsRelativePath"
        )
        $evidencePlatformBlob = Invoke-GitScalar -Worktree $worktree -GitArguments @(
            'rev-parse', "${evidenceHead}:$platformRelativePath"
        )
        if ($productionEventsBlob -ine $evidenceEventsBlob -or $productionPlatformBlob -ine $evidencePlatformBlob) {
            throw "Row $($requestedRow.name.ToUpperInvariant()) evidence commit changes production GPUI Windows code."
        }

        $branchLines = @(Invoke-GitLines -Worktree $worktree -GitArguments @('branch', '--show-current'))
        $branch = if ($branchLines.Count -eq 0) { $null } else { $branchLines[0].Trim() }
        $rustcVersion = @(
            Invoke-ApplicationLines `
                -Executable $rustcPath `
                -Arguments @('-vV') `
                -WorkingDirectory $worktree
        ) -join "`n"
        $cargoVersion = @(
            Invoke-ApplicationLines `
                -Executable $cargoPath `
                -Arguments @('--version', '--verbose') `
                -WorkingDirectory $worktree
        ) -join "`n"

        [ordered]@{
            row = $requestedRow.name
            description = $requestedRow.description
            worktree = $worktree
            branch = $branch
            frozen_base_sha = $frozenBaseSha
            production_sha = $productionSha
            production_relation = $requestedRow.production_relation
            is_candidate = [bool] $requestedRow.is_candidate
            production_parent_sha = if ($productionParents.Count -eq 0) { $null } else { $productionParents[0] }
            production_commit_count_from_base = $productionCommitCount
            production_merge_count_from_base = $productionMergeCount
            production_tree = Invoke-GitScalar -Worktree $worktree -GitArguments @(
                'rev-parse', "${productionSha}^{tree}"
            )
            evidence_head = $evidenceHead
            evidence_parent_sha = if ($evidenceParents.Count -eq 0) { $null } else { $evidenceParents[0] }
            evidence_commit_count_from_production = $evidenceCommitCount
            evidence_merge_count_from_production = $evidenceMergeCount
            evidence_tree = Invoke-GitScalar -Worktree $worktree -GitArguments @(
                'rev-parse', "${evidenceHead}^{tree}"
            )
            evidence_changed_paths = $changedPaths
            blobs = [ordered]@{
                fixture = $fixtureBlob
                fixture_sha256 = Get-GitBlobSha256 `
                    -Worktree $worktree `
                    -Commit $evidenceHead `
                    -Path $fixtureRelativePath
                cargo_lock = Invoke-GitScalar -Worktree $worktree -GitArguments @(
                    'rev-parse', "${evidenceHead}:$cargoLockRelativePath"
                )
                production_events = $productionEventsBlob
                evidence_events = $evidenceEventsBlob
                production_platform = $productionPlatformBlob
                evidence_platform = $evidencePlatformBlob
            }
            toolchain = [ordered]@{
                cargo_path = $cargoPath
                cargo_version = $cargoVersion.Trim()
                rustc_path = $rustcPath
                rustc_version_verbose = $rustcVersion.Trim()
            }
        }
    }
)

$fixtureBlobIds = @($validatedRows | ForEach-Object { $_.blobs.fixture } | Sort-Object -Unique)
$fixtureSha256s = @($validatedRows | ForEach-Object { $_.blobs.fixture_sha256 } | Sort-Object -Unique)
if ($fixtureBlobIds.Count -ne 1 -or $fixtureSha256s.Count -ne 1) {
    $fixtureDetails = $validatedRows | ForEach-Object {
        "$($_.row.ToUpperInvariant()) blob=$($_.blobs.fixture) sha256=$($_.blobs.fixture_sha256)"
    }
    throw "The four fixture sources are not byte-identical:`n$($fixtureDetails -join [Environment]::NewLine)"
}

$cargoVersions = @($validatedRows | ForEach-Object { $_.toolchain.cargo_version } | Sort-Object -Unique)
$rustcVersions = @($validatedRows | ForEach-Object { $_.toolchain.rustc_version_verbose } | Sort-Object -Unique)
if ($cargoVersions.Count -ne 1 -or $rustcVersions.Count -ne 1) {
    throw 'The evidence worktrees select different Cargo or rustc toolchains.'
}

if ($ValidateInputsOnly) {
    [ordered]@{
        result = 'four-row inputs validated; no output directory created and no build started'
        frozen_base_sha = $frozenBaseSha
        fixture_blob = $fixtureBlobIds[0]
        fixture_sha256 = $fixtureSha256s[0]
        rows = @($validatedRows | ForEach-Object {
                [ordered]@{
                    row = $_.row
                    production_sha = $_.production_sha
                    production_commit_count_from_base = $_.production_commit_count_from_base
                    evidence_head = $_.evidence_head
                    evidence_commit_count_from_production = $_.evidence_commit_count_from_production
                    is_candidate = $_.is_candidate
                }
            })
    } | ConvertTo-Json -Depth 6
    exit 0
}

$resolvedOutputRoot = Resolve-NewPath -Path $OutputRoot
if ([string]::IsNullOrWhiteSpace($BuildRoot)) {
    $BuildRoot = "$resolvedOutputRoot-targets"
}
$resolvedBuildRoot = Resolve-NewPath -Path $BuildRoot
if ($resolvedOutputRoot.Equals($resolvedBuildRoot, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'OutputRoot and BuildRoot must be different directories.'
}
if (Test-Path -LiteralPath $resolvedOutputRoot) {
    throw "OutputRoot already exists; refusing to overwrite it: $resolvedOutputRoot"
}
if (Test-Path -LiteralPath $resolvedBuildRoot) {
    throw "BuildRoot already exists; refusing to reuse it: $resolvedBuildRoot"
}
foreach ($validatedRow in $validatedRows) {
    if (
        (Test-PathInside -Candidate $resolvedOutputRoot -Parent $validatedRow.worktree) -or
        (Test-PathInside -Candidate $resolvedBuildRoot -Parent $validatedRow.worktree)
    ) {
        throw "OutputRoot and BuildRoot must not be inside row $($validatedRow.row.ToUpperInvariant()) worktree."
    }
}

New-Item -ItemType Directory -Path $resolvedOutputRoot | Out-Null
New-Item -ItemType Directory -Path $resolvedBuildRoot | Out-Null
New-Item -ItemType Directory -Path (Join-Path $resolvedOutputRoot 'rows') | Out-Null

$symbolToolWorkingDirectory = $validatedRows[0].worktree
$symbolTools = [ordered]@{
    llvm_readobj = Get-ApplicationVersion `
        -Executable $llvmReadObjPath `
        -Arguments @('--version') `
        -WorkingDirectory $symbolToolWorkingDirectory
    llvm_pdbutil = Get-ApplicationVersion `
        -Executable $llvmPdbUtilPath `
        -Arguments @('--version') `
        -WorkingDirectory $symbolToolWorkingDirectory
}

$manifestPath = Join-Path $resolvedOutputRoot $manifestFileName
$manifest = [ordered]@{
    schema = 'zed-61469-four-row-build-kit-v2'
    status = 'building'
    created_utc = (Get-Date).ToUniversalTime().ToString('o')
    staging_script_sha256 = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash.ToLowerInvariant()
    frozen_base_sha = $frozenBaseSha
    fixture = [ordered]@{
        path = $fixtureRelativePath
        blob = $fixtureBlobIds[0]
        sha256 = $fixtureSha256s[0]
        byte_identical_across_rows = $true
    }
    output_root = $resolvedOutputRoot
    build_root = $resolvedBuildRoot
    build_policy = [ordered]@{
        cargo_target_isolated_per_row = $true
        cargo_incremental = $false
        cmake_generator = $effectiveCmakeGenerator
        cmake_make_program = $effectiveCmakeMakeProgram
        staged_executable_was_launched = $false
        evidence_commit_changes_only_fixture = $true
        profiler_feature = $true
        command = @('cargo', 'build', '--locked', '-p', 'gpui', '--example', 'present_starvation', '--features', 'profiler')
    }
    inherited_build_environment = [ordered]@{
        rustflags = $env:RUSTFLAGS
        cargo_encoded_rustflags = $env:CARGO_ENCODED_RUSTFLAGS
        rustc_wrapper = $env:RUSTC_WRAPPER
    }
    symbol_tools = $symbolTools
    rows = @()
}
Write-Manifest -Manifest $manifest -Path $manifestPath

$hadCargoTargetDirectory = Test-Path Env:CARGO_TARGET_DIR
$previousCargoTargetDirectory = $env:CARGO_TARGET_DIR
$hadCargoIncremental = Test-Path Env:CARGO_INCREMENTAL
$previousCargoIncremental = $env:CARGO_INCREMENTAL
$hadCmakeGenerator = Test-Path Env:CMAKE_GENERATOR
$previousCmakeGenerator = $env:CMAKE_GENERATOR
$hadCmakeMakeProgram = Test-Path Env:CMAKE_MAKE_PROGRAM
$previousCmakeMakeProgram = $env:CMAKE_MAKE_PROGRAM

try {
    foreach ($validatedRow in $validatedRows) {
        $rowName = $validatedRow.row
        $targetDirectory = Join-Path $resolvedBuildRoot $rowName
        $stageDirectory = Join-Path (Join-Path $resolvedOutputRoot 'rows') $rowName
        New-Item -ItemType Directory -Path $targetDirectory | Out-Null
        New-Item -ItemType Directory -Path $stageDirectory | Out-Null

        $env:CARGO_TARGET_DIR = $targetDirectory
        $env:CARGO_INCREMENTAL = '0'
        if (-not [string]::IsNullOrWhiteSpace($effectiveCmakeGenerator)) {
            $env:CMAKE_GENERATOR = $effectiveCmakeGenerator
        }
        if (-not [string]::IsNullOrWhiteSpace($effectiveCmakeMakeProgram)) {
            $env:CMAKE_MAKE_PROGRAM = $effectiveCmakeMakeProgram
        }
        Push-Location -LiteralPath $validatedRow.worktree
        try {
            & $cargoPath build --locked -p gpui --example present_starvation --features profiler
            $buildExitCode = $LASTEXITCODE
        } finally {
            Pop-Location
        }
        if ($buildExitCode -ne 0) {
            throw "Row $($rowName.ToUpperInvariant()) Cargo build failed with exit code $buildExitCode."
        }

        $builtExecutable = Join-Path $targetDirectory 'debug/examples/present_starvation.exe'
        $builtPdb = Join-Path $targetDirectory 'debug/examples/present_starvation.pdb'
        if (-not (Test-Path -LiteralPath $builtExecutable -PathType Leaf)) {
            throw "Row $($rowName.ToUpperInvariant()) build did not produce $builtExecutable"
        }
        if (-not (Test-Path -LiteralPath $builtPdb -PathType Leaf)) {
            throw "Row $($rowName.ToUpperInvariant()) build did not produce $builtPdb"
        }

        $stagedExecutable = Join-Path $stageDirectory 'present_starvation.exe'
        $stagedPdb = Join-Path $stageDirectory 'present_starvation.pdb'
        Copy-Item -LiteralPath $builtExecutable -Destination $stagedExecutable
        Copy-Item -LiteralPath $builtPdb -Destination $stagedPdb

        $builtExecutableHash = (Get-FileHash -LiteralPath $builtExecutable -Algorithm SHA256).Hash.ToLowerInvariant()
        $builtPdbHash = (Get-FileHash -LiteralPath $builtPdb -Algorithm SHA256).Hash.ToLowerInvariant()
        $stagedExecutableHash = (Get-FileHash -LiteralPath $stagedExecutable -Algorithm SHA256).Hash.ToLowerInvariant()
        $stagedPdbHash = (Get-FileHash -LiteralPath $stagedPdb -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($builtExecutableHash -ine $stagedExecutableHash -or $builtPdbHash -ine $stagedPdbHash) {
            throw "Row $($rowName.ToUpperInvariant()) staged artifact hash does not match its build output."
        }

        $symbolIdentity = Get-SymbolIdentity `
            -ExecutablePath $stagedExecutable `
            -PdbPath $stagedPdb `
            -LlvmReadObjPath $llvmReadObjPath `
            -LlvmPdbUtilPath $llvmPdbUtilPath `
            -WorkingDirectory $stageDirectory

        $rowManifest = [ordered]@{}
        foreach ($entry in $validatedRow.GetEnumerator()) {
            $rowManifest[$entry.Key] = $entry.Value
        }
        $rowManifest['build'] = [ordered]@{
            target_directory = $targetDirectory
            exit_code = $buildExitCode
        }
        $rowManifest['artifacts'] = [ordered]@{
            executable = [ordered]@{
                path = [IO.Path]::GetRelativePath($resolvedOutputRoot, $stagedExecutable).Replace('\', '/')
                bytes = (Get-Item -LiteralPath $stagedExecutable).Length
                sha256 = $stagedExecutableHash
            }
            pdb = [ordered]@{
                path = [IO.Path]::GetRelativePath($resolvedOutputRoot, $stagedPdb).Replace('\', '/')
                bytes = (Get-Item -LiteralPath $stagedPdb).Length
                sha256 = $stagedPdbHash
            }
            symbol_identity = $symbolIdentity
        }
        $manifest.rows += $rowManifest
        Write-Manifest -Manifest $manifest -Path $manifestPath

        if ($symbolIdentity.status -eq 'mismatch') {
            throw "Row $($rowName.ToUpperInvariant()) executable and PDB identities do not match."
        }
    }

    $manifest.status = 'complete'
    $manifest['completed_utc'] = (Get-Date).ToUniversalTime().ToString('o')
    Write-Manifest -Manifest $manifest -Path $manifestPath
} catch {
    $manifest.status = 'failed'
    $manifest['failed_utc'] = (Get-Date).ToUniversalTime().ToString('o')
    $manifest['failure'] = $_.Exception.Message
    Write-Manifest -Manifest $manifest -Path $manifestPath
    throw
} finally {
    if ($hadCargoTargetDirectory) {
        $env:CARGO_TARGET_DIR = $previousCargoTargetDirectory
    } else {
        Remove-Item Env:CARGO_TARGET_DIR -ErrorAction SilentlyContinue
    }
    if ($hadCargoIncremental) {
        $env:CARGO_INCREMENTAL = $previousCargoIncremental
    } else {
        Remove-Item Env:CARGO_INCREMENTAL -ErrorAction SilentlyContinue
    }
    if ($hadCmakeGenerator) {
        $env:CMAKE_GENERATOR = $previousCmakeGenerator
    } else {
        Remove-Item Env:CMAKE_GENERATOR -ErrorAction SilentlyContinue
    }
    if ($hadCmakeMakeProgram) {
        $env:CMAKE_MAKE_PROGRAM = $previousCmakeMakeProgram
    } else {
        Remove-Item Env:CMAKE_MAKE_PROGRAM -ErrorAction SilentlyContinue
    }
}

[ordered]@{
    result = 'four-row fixture kit built and staged; no staged executable was launched'
    manifest = $manifestPath
    output_root = $resolvedOutputRoot
    build_root = $resolvedBuildRoot
    rows = @($manifest.rows | ForEach-Object { $_.row })
} | ConvertTo-Json -Depth 4
