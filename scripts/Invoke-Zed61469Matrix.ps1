[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $KitRoot,

    [Parameter(Mandatory)]
    [string] $ArtifactRoot,

    [ValidateRange(1, 50)]
    [int] $Repetitions = 5,

    [switch] $Smoke
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$frozenBaseSha = '399258feeaf90ad8a3a208c99221ee87b6452f38'
$buildManifestSchema = 'zed-61469-four-row-build-kit-v2'
$rowManifestSchema = 'zed-61469-present-matrix-row-v2'
$fixtureRelativePath = 'crates/gpui/examples/present_starvation.rs'
$rowOrder = @()
$candidateRow = $null
$phaseNames = @(
    'control',
    'key_input_60hz',
    'key_dispatch_60hz_posted_flood',
    'mouse_input_1khz_no_coalesce',
    'mouse_input_1khz_no_coalesce_posted_flood',
    'posted_only'
)
$metricNames = @(
    'present_rate_hz',
    'present_mean_gap_ms',
    'present_p99_gap_ms',
    'present_max_gap_ms',
    'average_logical_cores',
    'dispatch_rate_hz',
    'dispatch_ratio',
    'post_requested_rate_hz',
    'post_accepted_rate_hz',
    'post_quota_failure_rate_hz',
    'post_other_failure_rate_hz'
)

function Resolve-ExistingDirectory {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Description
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

function Read-JsonFile {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Description
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "$Description is missing: $Path"
    }
    try {
        Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    } catch {
        throw "$Description is not valid JSON: $($_.Exception.Message)"
    }
}

function Assert-Sha {
    param(
        [Parameter(Mandatory)] $Value,
        [Parameter(Mandatory)] [ValidateSet(40, 64)] [int] $Length,
        [Parameter(Mandatory)] [string] $Description
    )

    $text = [string] $Value
    if ($text -notmatch "^[0-9a-fA-F]{$Length}$") {
        throw "$Description is not a $Length-character hexadecimal digest."
    }
    $text.ToLowerInvariant()
}

function Get-PropertyValue {
    param(
        $Object,
        [Parameter(Mandatory)] [string] $Name
    )

    if ($null -eq $Object) {
        return $null
    }
    if ($Object -is [Collections.IDictionary] -and $Object.Contains($Name)) {
        return $Object[$Name]
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }
    $property.Value
}

function Resolve-KitArtifact {
    param(
        [Parameter(Mandatory)] [string] $RelativePath,
        [Parameter(Mandatory)] [string] $ExpectedRelativePath,
        [Parameter(Mandatory)] [string] $Description
    )

    if ($RelativePath -cne $ExpectedRelativePath) {
        throw "$Description path must be '$ExpectedRelativePath'; got '$RelativePath'."
    }
    if ([IO.Path]::IsPathRooted($RelativePath)) {
        throw "$Description path must be relative to the kit."
    }
    $candidate = [IO.Path]::GetFullPath((Join-Path $resolvedKitRoot $RelativePath))
    if (-not (Test-PathInside -Candidate $candidate -Parent $resolvedKitRoot)) {
        throw "$Description escapes the kit root: $RelativePath"
    }
    if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        throw "$Description is missing: $candidate"
    }
    $candidate
}

function Assert-ArtifactHash {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $ExpectedSha256,
        [Parameter(Mandatory)] [int64] $ExpectedBytes,
        [Parameter(Mandatory)] [string] $Description
    )

    $actualBytes = (Get-Item -LiteralPath $Path -ErrorAction Stop).Length
    if ($actualBytes -ne $ExpectedBytes) {
        throw "$Description size changed: expected $ExpectedBytes bytes, got $actualBytes."
    }
    $actualSha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualSha256 -ine $ExpectedSha256) {
        throw "$Description hash changed: expected $ExpectedSha256, got $actualSha256."
    }
}

function Assert-NoCaptureProcesses {
    $presentMonProcesses = @(Get-Process -Name 'PresentMon' -ErrorAction SilentlyContinue)
    if ($presentMonProcesses.Count -ne 0) {
        $processIds = @($presentMonProcesses | ForEach-Object Id)
        throw "PresentMon remains active (PID $($processIds -join ', '))."
    }
    $fixtureProcesses = @(Get-Process -Name 'present_starvation' -ErrorAction SilentlyContinue)
    if ($fixtureProcesses.Count -ne 0) {
        $processIds = @($fixtureProcesses | ForEach-Object Id)
        throw "A present_starvation fixture remains active (PID $($processIds -join ', '))."
    }
}

function Get-Percentile {
    param(
        [Parameter(Mandatory)] [double[]] $Values,
        [Parameter(Mandatory)] [ValidateRange(0.0, 1.0)] [double] $Percentile
    )

    if ($Values.Count -eq 0) {
        return $null
    }
    $sorted = @($Values | Sort-Object)
    if ($sorted.Count -eq 1) {
        return [double] $sorted[0]
    }
    $position = $Percentile * ($sorted.Count - 1)
    $lowerIndex = [Math]::Floor($position)
    $upperIndex = [Math]::Ceiling($position)
    if ($lowerIndex -eq $upperIndex) {
        return [double] $sorted[$lowerIndex]
    }
    $weight = $position - $lowerIndex
    ([double] $sorted[$lowerIndex] * (1.0 - $weight)) +
        ([double] $sorted[$upperIndex] * $weight)
}

function Get-Distribution {
    param([AllowEmptyCollection()] [object[]] $Values)

    $numbers = [Collections.Generic.List[double]]::new()
    foreach ($value in @($Values)) {
        if ($null -eq $value) {
            continue
        }
        $parsed = 0.0
        if (-not [double]::TryParse(
                [string] $value,
                [Globalization.NumberStyles]::Float,
                [Globalization.CultureInfo]::InvariantCulture,
                [ref] $parsed
            )) {
            continue
        }
        if (-not [double]::IsNaN($parsed) -and -not [double]::IsInfinity($parsed)) {
            $numbers.Add($parsed)
        }
    }
    if ($numbers.Count -eq 0) {
        return [ordered]@{
            sample_count = 0
            min = $null
            median = $null
            p95 = $null
            max = $null
        }
    }
    $numberArray = [double[]] $numbers.ToArray()
    [ordered]@{
        sample_count = $numberArray.Count
        min = [Math]::Round([double] ($numberArray | Measure-Object -Minimum).Minimum, 6)
        median = [Math]::Round((Get-Percentile -Values $numberArray -Percentile 0.50), 6)
        p95 = [Math]::Round((Get-Percentile -Values $numberArray -Percentile 0.95), 6)
        max = [Math]::Round([double] ($numberArray | Measure-Object -Maximum).Maximum, 6)
    }
}

function Get-PhaseMetrics {
    param(
        [Parameter(Mandatory)] $RunManifest,
        [Parameter(Mandatory)] [string] $Phase
    )

    $intervals = Get-PropertyValue -Object $RunManifest -Name 'intervals'
    if ($null -eq $intervals) {
        return $null
    }
    $intervalProperty = $intervals.PSObject.Properties[$Phase]
    if ($null -eq $intervalProperty) {
        return $null
    }
    $interval = $intervalProperty.Value
    $durationSeconds = [double] $interval.presentation.duration_ms / 1000.0
    $workload = $interval.PSObject.Properties['workload']
    $workloadValue = if ($null -ne $workload) { $workload.Value } else { $null }
    $post = if ($null -ne $workloadValue) {
        $postProperty = $workloadValue.PSObject.Properties['post']
        if ($null -ne $postProperty) { $postProperty.Value } else { $null }
    } else {
        $null
    }
    [ordered]@{
        present_rate_hz = $interval.presentation.present_rate_hz
        present_mean_gap_ms = $interval.presentation.mean_gap_ms
        present_p99_gap_ms = $interval.presentation.p99_gap_ms
        present_max_gap_ms = $interval.presentation.max_gap_ms
        average_logical_cores = $interval.process.average_logical_cores
        dispatch_rate_hz = if ($null -ne $workloadValue) { $workloadValue.dispatched_rate_hz } else { $null }
        dispatch_ratio = if ($null -ne $workloadValue) { $workloadValue.dispatch_ratio } else { $null }
        post_requested_rate_hz = if ($null -ne $post -and $durationSeconds -gt 0) {
            [Math]::Round([double] $post.requested / $durationSeconds, 6)
        } else {
            $null
        }
        post_accepted_rate_hz = if ($null -ne $post) { $post.accepted_rate_hz } else { $null }
        post_quota_failure_rate_hz = if ($null -ne $post -and $durationSeconds -gt 0) {
            [Math]::Round([double] $post.quota_failures / $durationSeconds, 6)
        } else {
            $null
        }
        post_other_failure_rate_hz = if ($null -ne $post -and $durationSeconds -gt 0) {
            [Math]::Round([double] $post.other_failures / $durationSeconds, 6)
        } else {
            $null
        }
    }
}

function Get-PhaseStrictPass {
    param(
        [Parameter(Mandatory)] $RunRecord,
        [Parameter(Mandatory)] [string] $Phase
    )

    if ($RunRecord.row -ne $candidateRow -or $Phase -eq 'control' -or $null -eq $RunRecord.manifest) {
        return $null
    }
    $gates = Get-PropertyValue -Object $RunRecord.manifest -Name 'strict_candidate_gates'
    if ($null -eq $gates) {
        return $false
    }
    foreach ($prefix in @('rate', 'mean', 'p99', 'max')) {
        $property = $gates.PSObject.Properties["${prefix}_$Phase"]
        if ($null -eq $property -or -not [bool] $property.Value) {
            return $false
        }
    }
    $true
}

function Get-MatrixAggregates {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $RunRecords)

    $rowAggregates = [ordered]@{}
    foreach ($row in $rowOrder) {
        $rowRuns = @($RunRecords | Where-Object { $_.row -eq $row })
        $rowAggregate = [ordered]@{
            run_count = $rowRuns.Count
            manifest_count = @($rowRuns | Where-Object { $null -ne $_.manifest }).Count
            integrity_pass_count = @($rowRuns | Where-Object { $_.integrity_passed }).Count
            outcome_pass_count = @($rowRuns | Where-Object { $_.outcome_passed }).Count
            outcome_failure_count = @($rowRuns | Where-Object { -not $_.outcome_passed }).Count
            phases = [ordered]@{}
        }
        foreach ($phase in $phaseNames) {
            $phaseRuns = @($rowRuns | Where-Object {
                $_.integrity_passed -and
                $null -ne $_.phase_metrics -and
                $null -ne $_.phase_metrics.PSObject.Properties[$phase]
            })
            $strictValues = @(
                foreach ($runRecord in $phaseRuns) {
                    $strictPass = Get-PhaseStrictPass -RunRecord $runRecord -Phase $phase
                    if ($null -ne $strictPass) {
                        $strictPass
                    }
                }
            )
            $phaseAggregate = [ordered]@{
                sample_count = $phaseRuns.Count
                source_outcome_pass_count = @($phaseRuns | Where-Object { $_.outcome_passed }).Count
                strict_gate_sample_count = $strictValues.Count
                strict_gate_pass_count = @($strictValues | Where-Object { $_ }).Count
                metrics = [ordered]@{}
            }
            foreach ($metric in $metricNames) {
                $values = @(
                    foreach ($runRecord in $phaseRuns) {
                        $phaseMetrics = $runRecord.phase_metrics.PSObject.Properties[$phase].Value
                        $metricProperty = $phaseMetrics.PSObject.Properties[$metric]
                        if ($null -ne $metricProperty) {
                            $metricProperty.Value
                        }
                    }
                )
                $phaseAggregate.metrics[$metric] = Get-Distribution -Values $values
            }
            $rowAggregate.phases[$phase] = $phaseAggregate
        }
        $rowAggregates[$row] = $rowAggregate
    }
    $rowAggregates
}

function Get-AggregateMedian {
    param(
        [Parameter(Mandatory)] [Collections.IDictionary] $Aggregates,
        [Parameter(Mandatory)] [string] $Row,
        [Parameter(Mandatory)] [string] $Phase,
        [Parameter(Mandatory)] [string] $Metric
    )

    $rowAggregate = Get-PropertyValue -Object $Aggregates -Name $Row
    $phaseAggregate = Get-PropertyValue -Object (Get-PropertyValue -Object $rowAggregate -Name 'phases') -Name $Phase
    $distribution = Get-PropertyValue -Object (Get-PropertyValue -Object $phaseAggregate -Name 'metrics') -Name $Metric
    Get-PropertyValue -Object $distribution -Name 'median'
}

function Get-CrossRowCandidateGates {
    param(
        [Parameter(Mandatory)] [Collections.IDictionary] $Aggregates,
        [Parameter(Mandatory)] [int] $RequiredSamples,
        [Parameter(Mandatory)] [bool] $IsSmoke
    )

    if ($IsSmoke) {
        return [ordered]@{
            evaluated = $false
            reason = "$candidateRow-only smoke does not contain an A control row."
            passed = $true
        }
    }

    $minimumThroughputRatio = 0.95
    $maximumControlCoreOverhead = 0.05
    $throughputChecks = @(
        [ordered]@{ name = 'key_input_dispatch'; phase = 'key_input_60hz'; metric = 'dispatch_rate_hz' },
        [ordered]@{ name = 'key_dispatch_under_flood'; phase = 'key_dispatch_60hz_posted_flood'; metric = 'dispatch_rate_hz' },
        [ordered]@{ name = 'mouse_input_dispatch'; phase = 'mouse_input_1khz_no_coalesce'; metric = 'dispatch_rate_hz' },
        [ordered]@{ name = 'mouse_dispatch_under_flood'; phase = 'mouse_input_1khz_no_coalesce_posted_flood'; metric = 'dispatch_rate_hz' }
    )
    $comparisons = [ordered]@{}
    $gates = [ordered]@{}
    foreach ($check in $throughputChecks) {
        $aMedian = Get-AggregateMedian -Aggregates $Aggregates -Row 'A' -Phase $check.phase -Metric $check.metric
        $candidateMedian = Get-AggregateMedian -Aggregates $Aggregates -Row $candidateRow -Phase $check.phase -Metric $check.metric
        $ratio = if ($null -ne $aMedian -and [double] $aMedian -gt 0 -and $null -ne $candidateMedian) {
            [Math]::Round([double] $candidateMedian / [double] $aMedian, 6)
        } else {
            $null
        }
        $comparisons[$check.name] = [ordered]@{
            phase = $check.phase
            metric = $check.metric
            a_median = $aMedian
            candidate_row = $candidateRow
            candidate_median = $candidateMedian
            candidate_over_a = $ratio
            minimum_ratio = $minimumThroughputRatio
        }
        $gates[$check.name] = $null -ne $ratio -and $ratio -ge $minimumThroughputRatio
    }

    foreach ($row in @('A', $candidateRow)) {
        foreach ($phase in $phaseNames) {
            $rowAggregate = Get-PropertyValue -Object $Aggregates -Name $row
            $phaseAggregate = Get-PropertyValue -Object (Get-PropertyValue -Object $rowAggregate -Name 'phases') -Name $phase
            $sampleCount = Get-PropertyValue -Object $phaseAggregate -Name 'sample_count'
            $gates["samples_${row}_$phase"] = $null -ne $sampleCount -and [int] $sampleCount -eq $RequiredSamples
        }
    }

    $aControlCpu = Get-AggregateMedian -Aggregates $Aggregates -Row 'A' -Phase 'control' -Metric 'average_logical_cores'
    $candidateControlCpu = Get-AggregateMedian -Aggregates $Aggregates -Row $candidateRow -Phase 'control' -Metric 'average_logical_cores'
    $controlCoreOverhead = if ($null -ne $aControlCpu -and $null -ne $candidateControlCpu) {
        [Math]::Round([double] $candidateControlCpu - [double] $aControlCpu, 6)
    } else {
        $null
    }
    $comparisons['control_cpu'] = [ordered]@{
        a_median_average_logical_cores = $aControlCpu
        candidate_row = $candidateRow
        candidate_median_average_logical_cores = $candidateControlCpu
        candidate_minus_a = $controlCoreOverhead
        maximum_overhead = $maximumControlCoreOverhead
    }
    $gates['control_cpu_overhead'] = $null -ne $controlCoreOverhead -and $controlCoreOverhead -le $maximumControlCoreOverhead
    $failedGates = @($gates.GetEnumerator() | Where-Object { -not $_.Value } | ForEach-Object Key)

    [ordered]@{
        evaluated = $true
        candidate_row = $candidateRow
        required_integrity_samples_per_row_phase = $RequiredSamples
        minimum_candidate_over_a_throughput_ratio = $minimumThroughputRatio
        maximum_candidate_minus_a_control_logical_cores = $maximumControlCoreOverhead
        comparisons = $comparisons
        gates = $gates
        failed_gates = $failedGates
        passed = $failedGates.Count -eq 0
    }
}

function Write-MatrixSummary {
    param(
        [Parameter(Mandatory)] [Collections.IDictionary] $Summary,
        [Parameter(Mandatory)] [string] $Status,
        [string] $AbortReason
    )

    $Summary['status'] = $Status
    $Summary['aggregates'] = Get-MatrixAggregates -RunRecords @($Summary.runs)
    $Summary['cross_row_candidate_gates'] = Get-CrossRowCandidateGates `
        -Aggregates $Summary['aggregates'] `
        -RequiredSamples $Repetitions `
        -IsSmoke $Smoke.IsPresent
    if (-not [string]::IsNullOrWhiteSpace($AbortReason)) {
        $Summary['abort_reason'] = $AbortReason
    }
    $Summary['updated_utc'] = (Get-Date).ToUniversalTime().ToString('o')
    $Summary | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $summaryPath -Encoding utf8
}

function Assert-RowArtifactsUnchanged {
    param([Parameter(Mandatory)] [Collections.IDictionary] $Row)

    Assert-ArtifactHash `
        -Path $Row.executable_path `
        -ExpectedSha256 $Row.executable_sha256 `
        -ExpectedBytes $Row.executable_bytes `
        -Description "Row $($Row.name) staged executable"
    Assert-ArtifactHash `
        -Path $Row.pdb_path `
        -ExpectedSha256 $Row.pdb_sha256 `
        -ExpectedBytes $Row.pdb_bytes `
        -Description "Row $($Row.name) staged PDB"
}

$resolvedKitRoot = Resolve-ExistingDirectory -Path $KitRoot -Description 'KitRoot'
$resolvedArtifactRoot = Resolve-NewPath -Path $ArtifactRoot
if (Test-Path -LiteralPath $resolvedArtifactRoot) {
    throw "ArtifactRoot already exists; refusing to overwrite it: $resolvedArtifactRoot"
}
if (Test-PathInside -Candidate $resolvedArtifactRoot -Parent $resolvedKitRoot) {
    throw 'ArtifactRoot must not be inside KitRoot.'
}

$rowRunnerPath = Join-Path $PSScriptRoot 'Invoke-Zed61469MatrixRow.ps1'
if (-not (Test-Path -LiteralPath $rowRunnerPath -PathType Leaf)) {
    throw "Row runner is missing: $rowRunnerPath"
}
$presentMonPath = Join-Path $resolvedKitRoot 'presentmon.exe'
if (-not (Test-Path -LiteralPath $presentMonPath -PathType Leaf)) {
    throw "Pinned PresentMon is missing from KitRoot: $presentMonPath"
}
$presentMonPath = (Resolve-Path -LiteralPath $presentMonPath).Path
if ([IO.Path]::GetFileName($presentMonPath) -ine 'presentmon.exe') {
    throw "Refusing unexpected PresentMon executable: $presentMonPath"
}
$presentMonSha256 = (Get-FileHash -LiteralPath $presentMonPath -Algorithm SHA256).Hash.ToLowerInvariant()
$buildManifestPath = Join-Path $resolvedKitRoot 'build-manifest.json'
$buildManifest = Read-JsonFile -Path $buildManifestPath -Description 'Build manifest'
if ($buildManifest.schema -ne $buildManifestSchema) {
    throw "Unexpected build manifest schema: $($buildManifest.schema)"
}
if ($buildManifest.status -ne 'complete') {
    throw "Build manifest is not complete; status is '$($buildManifest.status)'."
}
if ($buildManifest.frozen_base_sha -ine $frozenBaseSha) {
    throw "Build manifest frozen base is $($buildManifest.frozen_base_sha), expected $frozenBaseSha."
}
if ([IO.Path]::GetFullPath([string] $buildManifest.output_root) -ine $resolvedKitRoot) {
    throw "Build manifest output root does not match KitRoot: $($buildManifest.output_root)"
}
if (-not [bool] $buildManifest.fixture.byte_identical_across_rows) {
    throw 'Build manifest does not prove a byte-identical fixture across all rows.'
}
if ($buildManifest.fixture.path -cne $fixtureRelativePath) {
    throw "Build manifest fixture path is unexpected: $($buildManifest.fixture.path)"
}
Assert-Sha -Value $buildManifest.fixture.sha256 -Length 64 -Description 'Fixture SHA-256' | Out-Null
if (-not [bool] $buildManifest.build_policy.cargo_target_isolated_per_row) {
    throw 'Build manifest does not prove isolated Cargo targets.'
}
if ([bool] $buildManifest.build_policy.staged_executable_was_launched) {
    throw 'Build manifest says a staged executable was launched during staging.'
}
if (-not [bool] $buildManifest.build_policy.evidence_commit_changes_only_fixture) {
    throw 'Build manifest does not prove fixture-only evidence commits.'
}

$manifestRows = @($buildManifest.rows)
if ($manifestRows.Count -ne 4) {
    throw "Build manifest contains $($manifestRows.Count) rows; expected four."
}
$manifestRowNames = @($manifestRows | ForEach-Object { ([string] $_.row).ToUpperInvariant() })
if (@($manifestRowNames | Sort-Object -Unique).Count -ne 4) {
    throw 'Build manifest row names are not unique.'
}
if ($manifestRowNames -notcontains 'A') {
    throw 'Build manifest does not contain the frozen-main A row.'
}
$candidateManifestRows = @($manifestRows | Where-Object { [bool] $_.is_candidate })
if ($candidateManifestRows.Count -ne 1) {
    throw "Build manifest contains $($candidateManifestRows.Count) candidate rows; expected one."
}
$candidateRow = ([string] $candidateManifestRows[0].row).ToUpperInvariant()
$rowOrder = $manifestRowNames

$validatedRows = [ordered]@{}
foreach ($row in $rowOrder) {
    $manifestRow = @($manifestRows | Where-Object { $_.row -ieq $row })
    if ($manifestRow.Count -ne 1) {
        throw "Build manifest must contain exactly one row $row."
    }
    $manifestRow = $manifestRow[0]
    $productionSha = Assert-Sha -Value $manifestRow.production_sha -Length 40 -Description "Row $row production SHA"
    $evidenceSha = Assert-Sha -Value $manifestRow.evidence_head -Length 40 -Description "Row $row evidence SHA"
    Assert-Sha -Value $manifestRow.evidence_parent_sha -Length 40 -Description "Row $row evidence parent SHA" | Out-Null
    if ($manifestRow.frozen_base_sha -ine $frozenBaseSha) {
        throw "Row $row frozen base is unexpected: $($manifestRow.frozen_base_sha)"
    }
    if (
        [int] $manifestRow.evidence_commit_count_from_production -lt 1 -or
        [int] $manifestRow.evidence_merge_count_from_production -ne 0
    ) {
        throw "Row $row evidence HEAD is not a merge-free linear descendant of production."
    }
    $changedPaths = @($manifestRow.evidence_changed_paths)
    if ($changedPaths.Count -ne 1 -or $changedPaths[0] -cne $fixtureRelativePath) {
        throw "Row $row evidence commit is not fixture-only."
    }
    if ($row -eq 'A') {
        if (
            $productionSha -ine $frozenBaseSha -or
            $manifestRow.production_relation -ne 'frozen-base' -or
            [int] $manifestRow.production_commit_count_from_base -ne 0
        ) {
            throw "Row A production must be the frozen base $frozenBaseSha."
        }
    } else {
        if (
            $manifestRow.production_relation -ne 'linear-descendant-of-frozen-base' -or
            [int] $manifestRow.production_commit_count_from_base -lt 1 -or
            [int] $manifestRow.production_merge_count_from_base -ne 0
        ) {
            throw "Row $row production is not a merge-free linear descendant of the frozen base."
        }
    }

    $rowNameLower = $row.ToLowerInvariant()
    $expectedExecutableRelativePath = "rows/$rowNameLower/present_starvation.exe"
    $expectedPdbRelativePath = "rows/$rowNameLower/present_starvation.pdb"
    $executablePath = Resolve-KitArtifact `
        -RelativePath ([string] $manifestRow.artifacts.executable.path) `
        -ExpectedRelativePath $expectedExecutableRelativePath `
        -Description "Row $row executable"
    $pdbPath = Resolve-KitArtifact `
        -RelativePath ([string] $manifestRow.artifacts.pdb.path) `
        -ExpectedRelativePath $expectedPdbRelativePath `
        -Description "Row $row PDB"
    $executableSha256 = Assert-Sha `
        -Value $manifestRow.artifacts.executable.sha256 `
        -Length 64 `
        -Description "Row $row executable SHA-256"
    $pdbSha256 = Assert-Sha `
        -Value $manifestRow.artifacts.pdb.sha256 `
        -Length 64 `
        -Description "Row $row PDB SHA-256"
    if (-not [bool] $manifestRow.artifacts.symbol_identity.verified_match) {
        throw "Row $row staged executable and PDB do not have a verified matching symbol identity."
    }
    $validatedRow = [ordered]@{
        name = $row
        is_candidate = [bool] $manifestRow.is_candidate
        production_sha = $productionSha
        evidence_sha = $evidenceSha
        executable_path = $executablePath
        executable_sha256 = $executableSha256
        executable_bytes = [int64] $manifestRow.artifacts.executable.bytes
        pdb_path = $pdbPath
        pdb_sha256 = $pdbSha256
        pdb_bytes = [int64] $manifestRow.artifacts.pdb.bytes
        symbol_identity_status = $manifestRow.artifacts.symbol_identity.status
    }
    Assert-RowArtifactsUnchanged -Row $validatedRow
    $validatedRows[$row] = $validatedRow
}

$fixtureBlobs = @($manifestRows | ForEach-Object { $_.blobs.fixture } | Sort-Object -Unique)
$fixtureHashes = @($manifestRows | ForEach-Object { $_.blobs.fixture_sha256 } | Sort-Object -Unique)
if ($fixtureBlobs.Count -ne 1 -or $fixtureHashes.Count -ne 1) {
    throw 'Build manifest rows do not contain one byte-identical fixture blob and hash.'
}
if ($fixtureBlobs[0] -ine $buildManifest.fixture.blob -or $fixtureHashes[0] -ine $buildManifest.fixture.sha256) {
    throw 'Build manifest row fixture identities do not match the top-level fixture identity.'
}

Assert-NoCaptureProcesses
$buildManifestSha256 = (Get-FileHash -LiteralPath $buildManifestPath -Algorithm SHA256).Hash.ToLowerInvariant()
$rowRunnerSha256 = (Get-FileHash -LiteralPath $rowRunnerPath -Algorithm SHA256).Hash.ToLowerInvariant()

$effectiveRows = if (-not $Smoke) {
    $rowOrder
} else {
    @($candidateRow)
}
$effectiveRepetitions = if ($Smoke) { 1 } else { $Repetitions }
$schedule = @()
$globalSequence = 0
for ($repetition = 1; $repetition -le $effectiveRepetitions; $repetition++) {
    $orderedRows = if (-not $Smoke) {
        @(
            for ($offset = 0; $offset -lt $rowOrder.Count; $offset++) {
                $rowOrder[($offset + $repetition - 1) % $rowOrder.Count]
            }
        )
    } else {
        $effectiveRows
    }
    $sequenceWithinRepetition = 0
    foreach ($row in $orderedRows) {
        $globalSequence++
        $sequenceWithinRepetition++
        $schedule += [ordered]@{
            repetition = $repetition
            sequence = $globalSequence
            sequence_within_repetition = $sequenceWithinRepetition
            row = $row
        }
    }
}

New-Item -ItemType Directory -Path $resolvedArtifactRoot | Out-Null
$runsRoot = Join-Path $resolvedArtifactRoot 'runs'
New-Item -ItemType Directory -Path $runsRoot | Out-Null
$summaryPath = Join-Path $resolvedArtifactRoot 'matrix-summary.json'
$summary = [ordered]@{
    schema = 'zed-61469-present-matrix-v2'
    status = 'running'
    started_utc = (Get-Date).ToUniversalTime().ToString('o')
    kit_root = $resolvedKitRoot
    kit_manifest = $buildManifestPath
    kit_manifest_sha256 = $buildManifestSha256
    row_runner = $rowRunnerPath
    row_runner_sha256 = $rowRunnerSha256
    presentation_oracle = 'GPUI Window::present platform-draw attempt after message delivery; not proof of DXGI Present success'
    presentmon = $presentMonPath
    presentmon_sha256 = $presentMonSha256
    presentmon_file_version = (Get-Item -LiteralPath $presentMonPath).VersionInfo.FileVersion
    presentmon_role = 'staged for separate ETL corroboration; not started by this matrix'
    frozen_base_sha = $frozenBaseSha
    requested_repetitions = $Repetitions
    effective_repetitions = $effectiveRepetitions
    smoke = [bool] $Smoke
    candidate_row = $candidateRow
    smoke_row = if ($Smoke) { $candidateRow } else { $null }
    schedule = $schedule
    rows = @(
        foreach ($row in $rowOrder) {
            $validatedRow = $validatedRows[$row]
            [ordered]@{
                row = $row
                is_candidate = [bool] $validatedRow.is_candidate
                production_sha = $validatedRow.production_sha
                evidence_sha = $validatedRow.evidence_sha
                executable = $validatedRow.executable_path
                executable_sha256 = $validatedRow.executable_sha256
                pdb = $validatedRow.pdb_path
                pdb_sha256 = $validatedRow.pdb_sha256
                symbol_identity_status = $validatedRow.symbol_identity_status
            }
        }
    )
    runs = @()
    aggregates = [ordered]@{}
}
Write-MatrixSummary -Summary $summary -Status 'running'

$globalAbort = $null
foreach ($cell in $schedule) {
    $row = $cell.row
    $validatedRow = $validatedRows[$row]
    $repetitionDirectory = Join-Path $runsRoot ("repetition-{0:D2}" -f $cell.repetition)
    if (-not (Test-Path -LiteralPath $repetitionDirectory)) {
        New-Item -ItemType Directory -Path $repetitionDirectory | Out-Null
    }
    $cellDirectory = Join-Path $repetitionDirectory (
        "sequence-{0:D2}-row-{1}" -f $cell.sequence_within_repetition, $row.ToLowerInvariant()
    )
    $cellManifestPath = Join-Path $cellDirectory 'manifest.json'
    $invocationFailure = $null
    $runManifest = $null

    try {
        if ((Get-FileHash -LiteralPath $buildManifestPath -Algorithm SHA256).Hash -ine $buildManifestSha256) {
            throw 'Build manifest changed during the matrix.'
        }
        if ((Get-FileHash -LiteralPath $rowRunnerPath -Algorithm SHA256).Hash -ine $rowRunnerSha256) {
            throw 'Row runner changed during the matrix.'
        }
        if ((Get-FileHash -LiteralPath $presentMonPath -Algorithm SHA256).Hash -ine $presentMonSha256) {
            throw 'Pinned PresentMon changed during the matrix.'
        }
        Assert-RowArtifactsUnchanged -Row $validatedRow
        Assert-NoCaptureProcesses

        $rowArguments = @{
            BinaryPath = $validatedRow.executable_path
            Row = $row
            ProductionSha = $validatedRow.production_sha
            EvidenceSha = $validatedRow.evidence_sha
            ExpectedBinarySha256 = $validatedRow.executable_sha256
            PresentMonPath = $presentMonPath
            ExpectedPresentMonSha256 = $presentMonSha256
            ArtifactRoot = $cellDirectory
            ProfilerOracle = $true
        }
        if ($row -eq $candidateRow) {
            $rowArguments['StrictCandidate'] = $true
        }
        try {
            & $rowRunnerPath @rowArguments | Out-Null
        } catch {
            $invocationFailure = $_.Exception.Message
        }

        if (-not (Test-Path -LiteralPath $cellManifestPath -PathType Leaf)) {
            throw "Row $row did not produce a manifest: $invocationFailure"
        }
        $runManifest = Read-JsonFile -Path $cellManifestPath -Description "Row $row run manifest"
        if ($runManifest.schema -ne $rowManifestSchema) {
            throw "Row $row produced unexpected manifest schema '$($runManifest.schema)'."
        }
        if (
            $runManifest.row -ne $row -or
            $runManifest.production_sha -ine $validatedRow.production_sha -or
            $runManifest.evidence_sha -ine $validatedRow.evidence_sha -or
            $runManifest.binary_sha256 -ine $validatedRow.executable_sha256 -or
            $runManifest.expected_binary_sha256 -ine $validatedRow.executable_sha256 -or
            $runManifest.pdb_sha256 -ine $validatedRow.pdb_sha256
        ) {
            throw "Row $row run manifest provenance does not match the build kit."
        }
        $cleanupProof = Get-PropertyValue -Object $runManifest -Name 'cleanup_proof'
        if ($null -eq $cleanupProof) {
            throw "Row $row did not produce cleanup proof."
        }
        if (
            -not [bool] (Get-PropertyValue -Object $cleanupProof -Name 'target_process_absent') -or
            -not [bool] (Get-PropertyValue -Object $cleanupProof -Name 'presentmon_process_absent')
        ) {
            throw "Row $row did not prove exact fixture and capture-process cleanup."
        }
        $runTargetPid = Get-PropertyValue -Object $runManifest -Name 'pid'
        if ($null -ne $runTargetPid -and $null -ne (Get-Process -Id ([int] $runTargetPid) -ErrorAction SilentlyContinue)) {
            throw "Row $row target PID $runTargetPid remains active."
        }
        Assert-NoCaptureProcesses
        Assert-RowArtifactsUnchanged -Row $validatedRow
        $rowRunError = Get-PropertyValue -Object $runManifest -Name 'run_error'
        if ($null -ne $rowRunError) {
            throw "Row $row failed before outcome analysis: $rowRunError"
        }
    } catch {
        $globalAbort = $_.Exception.Message
    }

    $phaseMetrics = $null
    $integrityPassed = $false
    $strictPassed = $false
    if ($null -ne $runManifest) {
        $phaseMetrics = [ordered]@{}
        foreach ($phase in $phaseNames) {
            $metrics = Get-PhaseMetrics -RunManifest $runManifest -Phase $phase
            if ($null -ne $metrics) {
                $phaseMetrics[$phase] = $metrics
            }
        }
        $integrityPassed = [bool] (Get-PropertyValue -Object $runManifest -Name 'integrity_passed')
        $strictPassed = [bool] (Get-PropertyValue -Object $runManifest -Name 'strict_candidate_passed')
    }
    $outcomePassed = (
        $null -eq $globalAbort -and
        $null -eq $invocationFailure -and
        $integrityPassed -and
        ($row -ne $candidateRow -or $strictPassed)
    )
    $runRecord = [ordered]@{
        repetition = $cell.repetition
        sequence = $cell.sequence
        sequence_within_repetition = $cell.sequence_within_repetition
        row = $row
        artifact_root = $cellDirectory
        manifest_path = if (Test-Path -LiteralPath $cellManifestPath -PathType Leaf) { $cellManifestPath } else { $null }
        manifest_sha256 = if (Test-Path -LiteralPath $cellManifestPath -PathType Leaf) {
            (Get-FileHash -LiteralPath $cellManifestPath -Algorithm SHA256).Hash.ToLowerInvariant()
        } else {
            $null
        }
        invocation_failure = $invocationFailure
        integrity_passed = $integrityPassed
        strict_candidate_passed = if ($row -eq $candidateRow) { $strictPassed } else { $null }
        outcome_passed = $outcomePassed
        phase_metrics = $phaseMetrics
        manifest = $runManifest
    }
    $summary.runs += $runRecord

    if ($null -ne $globalAbort) {
        Write-MatrixSummary -Summary $summary -Status 'aborted' -AbortReason $globalAbort
        break
    }
    Write-MatrixSummary -Summary $summary -Status 'running'
}

if ($null -ne $globalAbort) {
    throw "$globalAbort See $summaryPath"
}

Assert-NoCaptureProcesses
$summary['completed_utc'] = (Get-Date).ToUniversalTime().ToString('o')
$outcomeFailureCount = @($summary.runs | Where-Object { -not $_.outcome_passed }).Count
$crossRowPassed = [bool] $summary['cross_row_candidate_gates'].passed
$finalStatus = if ($outcomeFailureCount -eq 0 -and $crossRowPassed) { 'complete' } else { 'complete-with-outcome-failures' }
Write-MatrixSummary -Summary $summary -Status $finalStatus

$result = [ordered]@{
    result = $finalStatus
    matrix_summary = $summaryPath
    run_count = $summary.runs.Count
    outcome_pass_count = @($summary.runs | Where-Object outcome_passed).Count
    outcome_failure_count = $outcomeFailureCount
    cross_row_candidate_passed = $crossRowPassed
    cross_row_failed_gates = @($summary['cross_row_candidate_gates'].failed_gates)
}
$result | ConvertTo-Json -Depth 6
if ($finalStatus -ne 'complete') {
    throw "Matrix completed with required outcome failures. See $summaryPath"
}
