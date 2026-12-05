#requires -Version 7.0

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'helpers/test-common.ps1')

$PackRoot = Join-Path $RepoRoot 'packs/deepseek-flash-1017'
$InstallPs1 = Join-Path $PackRoot 'install.ps1'
$InstallSh = Join-Path $PackRoot 'install.sh'
$PackagePs1 = Join-Path $PackRoot 'package-offline.ps1'

$CanonicalSkills = @(
    'ds-flash-guardrails',
    'ds-flash-impact-check',
    'ds-flash-code-review',
    'ds-flash-scoped-checks',
    'ds-flash-simplify',
    'ds-flash-trim-cot'
)

function Get-FrontmatterMap {
    param([Parameter(Mandatory)] [string] $Content)
    $normalized = $Content -replace "`r`n", "`n"
    if ($normalized -notmatch "(?s)\A---\n(.*?)\n---(?:\n|\z)") {
        return $null
    }
    $yamlBlock = $Matches[1]
    $lines = $yamlBlock -split "`n"
    $map = @{}
    $currentKey = $null
    $blockLines = [System.Collections.Generic.List[string]]::new()
    foreach ($line in $lines) {
        if ($null -ne $currentKey -and $line -match '^\s{2,}(.+)$') {
            $blockLines.Add($Matches[1].Trim())
            continue
        }
        if ($null -ne $currentKey) {
            $map[$currentKey] = ($blockLines -join ' ').Trim()
            $currentKey = $null
            $blockLines.Clear()
        }
        if ($line -match '^\s*([A-Za-z0-9_-]+)\s*:\s*(.*)$') {
            $key = $Matches[1]
            $val = $Matches[2].Trim()
            if ($val -in @('|', '>', '|-', '>-')) {
                $currentKey = $key
                $blockLines.Clear()
            }
            else {
                if (($val.StartsWith('"') -and $val.EndsWith('"') -and $val.Length -ge 2) -or
                    ($val.StartsWith("'") -and $val.EndsWith("'") -and $val.Length -ge 2)) {
                    $val = $val.Substring(1, $val.Length - 2)
                }
                $map[$key] = $val
            }
        }
    }
    if ($null -ne $currentKey) {
        $map[$currentKey] = ($blockLines -join ' ').Trim()
    }
    return $map
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('ds-flash-pack-tests-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work -Force | Out-Null

try {
    # -------------------------------------------------------------------------
    # 1. Pack layout completeness
    # -------------------------------------------------------------------------
    Write-Host '[1. Pack layout completeness]'
    foreach ($rootFile in @('README.md', 'AGENTS-SNIPPET.md', 'EVALS.md', 'install.ps1', 'install.sh', 'package-offline.ps1')) {
        Assert-TestCondition (Test-Path -LiteralPath (Join-Path $PackRoot $rootFile) -PathType Leaf) "pack root file exists: $rootFile"
    }
    foreach ($skill in $CanonicalSkills) {
        $skillMd = Join-Path (Join-Path (Join-Path $PackRoot 'skills') $skill) 'SKILL.md'
        Assert-TestCondition (Test-Path -LiteralPath $skillMd -PathType Leaf) "canonical skill SKILL.md exists: $skill"
    }

    # -------------------------------------------------------------------------
    # 2. Skill frontmatter, size, bilingual description, and portability checks
    # -------------------------------------------------------------------------
    Write-Host '[2. Skill frontmatter, size, bilingual description, and portability]'
    $skillsRoot = Join-Path $PackRoot 'skills'
    $scriptFiles = @(Get-ChildItem -LiteralPath $skillsRoot -Recurse -File -Force | Where-Object { $_.Extension -in @('.ps1', '.sh', '.py', '.js', '.ts') })
    Assert-TestCondition ($scriptFiles.Count -eq 0) 'zero executable scripts (.ps1/.sh/.py/.js/.ts) exist under skills/'

    $forbiddenPathRegex = '(?i)(?:[A-Z]:\\|/Users/[A-Za-z0-9_.-]+|/home/[A-Za-z0-9_.-]+|\\Users\\[A-Za-z0-9_.-]+)'
    $privateCommandRegex = '(?i)\b(?:agent-dotfiles\.ps1|deploy-skills\.ps1|run-repository-validation\.ps1|build-skills\.ps1|config-pull\.ps1|config-push\.ps1)\b'

    foreach ($skill in $CanonicalSkills) {
        $skillMdPath = Join-Path (Join-Path $skillsRoot $skill) 'SKILL.md'
        $bytes = [IO.File]::ReadAllBytes($skillMdPath)
        Assert-TestCondition ($bytes.Length -le 12288) "$skill SKILL.md size ($($bytes.Length) bytes) <= 12 KB"

        $text = [Text.Encoding]::UTF8.GetString($bytes)
        $fm = Get-FrontmatterMap -Content $text
        Assert-TestCondition ($null -ne $fm) "$skill SKILL.md has valid YAML frontmatter"
        Assert-TestCondition ($fm.ContainsKey('name') -and ($fm['name'] -ceq $skill)) "$skill frontmatter name matches directory name"

        $desc = if ($fm.ContainsKey('description')) { [string]$fm['description'] } else { '' }
        $hasCjk = $desc -match '[\u4e00-\u9fff]'
        $hasAscii = $desc -match '[A-Za-z]'
        Assert-TestCondition ($hasCjk -and $hasAscii) "$skill frontmatter description is bilingual CJK + English"

        Assert-TestCondition ($text -notmatch $forbiddenPathRegex) "$skill SKILL.md contains zero hardcoded local paths"
        Assert-TestCondition ($text -notmatch $privateCommandRegex) "$skill SKILL.md contains zero single-repo private commands"
    }

    # -------------------------------------------------------------------------
    # 3. install.sh LF-only line endings
    # -------------------------------------------------------------------------
    Write-Host '[3. install.sh LF-only line endings]'
    $installShBytes = [IO.File]::ReadAllBytes($InstallSh)
    Assert-TestCondition (-not ($installShBytes -contains 13)) 'install.sh contains zero CR (\r) bytes'

    # -------------------------------------------------------------------------
    # 4. install.ps1 DryRun writes nothing and preserves unrelated + .system
    # -------------------------------------------------------------------------
    Write-Host '[4. install.ps1 DryRun]'
    $dryTarget = Join-Path $work 'dry-target'
    Set-TestFile (Join-Path $dryTarget 'unrelated-skill/SKILL.md') "# unrelated`n"
    Set-TestFile (Join-Path $dryTarget '.system/marker.txt') "platform-marker`n"
    $unrelatedHashBefore = (Get-FileHash -LiteralPath (Join-Path $dryTarget 'unrelated-skill/SKILL.md') -Algorithm SHA256).Hash
    $systemHashBefore = (Get-FileHash -LiteralPath (Join-Path $dryTarget '.system/marker.txt') -Algorithm SHA256).Hash

    $dryRes = Invoke-TestProcess -ScriptPath $InstallPs1 -Arguments @('-Target', $dryTarget)
    Assert-TestCondition ($dryRes.Code -eq 0) "install.ps1 DryRun exits 0 ($($dryRes.Out))"
    Assert-TestCondition ($dryRes.Out -match 'install=6\s+update=0\s+unchanged=0') 'install.ps1 DryRun reports 6 installs'
    foreach ($skill in $CanonicalSkills) {
        Assert-TestCondition (-not (Test-Path -LiteralPath (Join-Path $dryTarget $skill))) "DryRun does not write $skill"
    }
    Assert-TestCondition ((Get-FileHash -LiteralPath (Join-Path $dryTarget 'unrelated-skill/SKILL.md') -Algorithm SHA256).Hash -eq $unrelatedHashBefore) 'DryRun leaves unrelated-skill untouched'
    Assert-TestCondition ((Get-FileHash -LiteralPath (Join-Path $dryTarget '.system/marker.txt') -Algorithm SHA256).Hash -eq $systemHashBefore) 'DryRun leaves .system untouched'

    # -------------------------------------------------------------------------
    # 5. install.ps1 -Apply, preservation, idempotency, and drift repair
    # -------------------------------------------------------------------------
    Write-Host '[5. install.ps1 -Apply, idempotency, and drift repair]'
    $applyTarget = Join-Path $work 'apply-target'
    Set-TestFile (Join-Path $applyTarget 'unrelated-skill/SKILL.md') "# unrelated keep`n"
    Set-TestFile (Join-Path $applyTarget '.system/marker.txt') "system keep`n"
    $unrelatedExpected = [IO.File]::ReadAllBytes((Join-Path $applyTarget 'unrelated-skill/SKILL.md'))
    $systemExpected = [IO.File]::ReadAllBytes((Join-Path $applyTarget '.system/marker.txt'))

    $applyRes = Invoke-TestProcess -ScriptPath $InstallPs1 -Arguments @('-Target', $applyTarget, '-Apply')
    Assert-TestCondition ($applyRes.Code -eq 0) "install.ps1 -Apply exits 0 ($($applyRes.Out))"
    Assert-TestCondition ($applyRes.Out -match 'install=6\s+update=0\s+unchanged=0') 'initial -Apply reports 6 installs'
    foreach ($skill in $CanonicalSkills) {
        $installedMd = Join-Path (Join-Path $applyTarget $skill) 'SKILL.md'
        $sourceMd = Join-Path (Join-Path (Join-Path $PackRoot 'skills') $skill) 'SKILL.md'
        Assert-TestCondition (Test-Path -LiteralPath $installedMd -PathType Leaf) "$skill installed"
        Assert-TestCondition ((Get-FileHash -LiteralPath $installedMd -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $sourceMd -Algorithm SHA256).Hash) "$skill matches source byte-for-byte"
    }
    $unrelatedActual = [IO.File]::ReadAllBytes((Join-Path $applyTarget 'unrelated-skill/SKILL.md'))
    $systemActual = [IO.File]::ReadAllBytes((Join-Path $applyTarget '.system/marker.txt'))
    Assert-TestCondition ([System.Linq.Enumerable]::SequenceEqual($unrelatedExpected, $unrelatedActual)) '-Apply preserves unrelated-skill byte-for-byte'
    Assert-TestCondition ([System.Linq.Enumerable]::SequenceEqual($systemExpected, $systemActual)) '-Apply preserves .system byte-for-byte'

    $idempRes = Invoke-TestProcess -ScriptPath $InstallPs1 -Arguments @('-Target', $applyTarget, '-Apply')
    Assert-TestCondition ($idempRes.Code -eq 0) "repeated install.ps1 -Apply exits 0 ($($idempRes.Out))"
    Assert-TestCondition ($idempRes.Out -match 'install=0\s+update=0\s+unchanged=6') 'repeated -Apply is idempotent (6 unchanged)'

    $modifiedSkill = $CanonicalSkills[0]
    $modifiedPath = Join-Path (Join-Path $applyTarget $modifiedSkill) 'SKILL.md'
    [IO.File]::WriteAllText($modifiedPath, "# tampered content`n", [Text.UTF8Encoding]::new($false))
    $repairRes = Invoke-TestProcess -ScriptPath $InstallPs1 -Arguments @('-Target', $applyTarget, '-Apply')
    Assert-TestCondition ($repairRes.Code -eq 0) "repair install.ps1 -Apply exits 0 ($($repairRes.Out))"
    Assert-TestCondition ($repairRes.Out -match 'install=0\s+update=1\s+unchanged=5') 'modified skill triggers 1 update and 5 unchanged'
    $sourceModifiedPath = Join-Path (Join-Path (Join-Path $PackRoot 'skills') $modifiedSkill) 'SKILL.md'
    Assert-TestCondition ((Get-FileHash -LiteralPath $modifiedPath -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $sourceModifiedPath -Algorithm SHA256).Hash) 'modified skill is restored byte-for-byte'

    # -------------------------------------------------------------------------
    # 6. install.ps1 fail-closed edge cases
    # -------------------------------------------------------------------------
    Write-Host '[6. install.ps1 fail-closed guards]'
    $badPreset = Invoke-TestProcess -ScriptPath $InstallPs1 -Arguments @('-Preset', 'nonexistent-preset')
    Assert-TestCondition ($badPreset.Code -ne 0) 'invalid -Preset fails closed'

    $missingDest = Invoke-TestProcess -ScriptPath $InstallPs1 -Arguments @()
    Assert-TestCondition ($missingDest.Code -ne 0) 'missing -Target and -Preset fails closed'

    $bothDest = Invoke-TestProcess -ScriptPath $InstallPs1 -Arguments @('-Target', (Join-Path $work 'both'), '-Preset', 'project-agents')
    Assert-TestCondition ($bothDest.Code -ne 0) 'passing both -Target and -Preset fails closed'

    $sysTarget = Join-Path $work '.system'
    $sysRes = Invoke-TestProcess -ScriptPath $InstallPs1 -Arguments @('-Target', $sysTarget)
    Assert-TestCondition ($sysRes.Code -ne 0) '.system target fails closed'

    $sysNested = Join-Path (Join-Path $work 'skills') '.system/sub'
    $sysNestedRes = Invoke-TestProcess -ScriptPath $InstallPs1 -Arguments @('-Target', $sysNested)
    Assert-TestCondition ($sysNestedRes.Code -ne 0) 'target containing .system segment fails closed'

    $junctionTarget = Join-Path $work 'junction-target'
    $junctionBacking = Join-Path $work 'junction-backing'
    New-Item -ItemType Directory -Path $junctionTarget -Force | Out-Null
    New-Item -ItemType Directory -Path $junctionBacking -Force | Out-Null
    $junctionSkill = Join-Path $junctionTarget $CanonicalSkills[0]
    New-Item -ItemType Junction -Path $junctionSkill -Target $junctionBacking | Out-Null
    $junctionRes = Invoke-TestProcess -ScriptPath $InstallPs1 -Arguments @('-Target', $junctionTarget)
    Assert-TestCondition ($junctionRes.Code -ne 0) 'symlink/junction target skill directory fails closed'

    # -------------------------------------------------------------------------
    # 7. Offline zip round-trip
    # -------------------------------------------------------------------------
    Write-Host '[7. Offline zip round-trip]'
    $zipPath = Join-Path $work 'deepseek-flash-1017-offline.zip'
    $pkgRes = Invoke-TestProcess -ScriptPath $PackagePs1 -Arguments @('-OutputPath', $zipPath)
    Assert-TestCondition ($pkgRes.Code -eq 0) "package-offline.ps1 exits 0 ($($pkgRes.Out))"
    Assert-TestCondition (Test-Path -LiteralPath $zipPath -PathType Leaf) 'offline zip archive created'

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
    try {
        $entryNames = @($zip.Entries | ForEach-Object { $_.FullName })
    }
    finally {
        $zip.Dispose()
    }
    Assert-TestCondition ($entryNames.Count -gt 0) 'offline zip is non-empty'
    $backslashEntries = @($entryNames | Where-Object { $_ -match '\\' })
    Assert-TestCondition ($backslashEntries.Count -eq 0) 'offline zip contains forward-slash entries only'
    $outsideRoot = @($entryNames | Where-Object { -not $_.StartsWith('deepseek-flash-1017/', [StringComparison]::Ordinal) })
    Assert-TestCondition ($outsideRoot.Count -eq 0) 'all zip entries sit under deepseek-flash-1017/'
    $forbiddenZipEntries = @($entryNames | Where-Object { $_ -match '(^|/)\.git(/|$)|(^|/)tmp(/|$)|(^|/)__pycache__(/|$)|\.zip$|/\.DS_Store$|/Thumbs\.db$' })
    Assert-TestCondition ($forbiddenZipEntries.Count -eq 0) 'offline zip excludes .git, tmp, __pycache__, *.zip, .DS_Store, Thumbs.db'

    $extractRoot = Join-Path $work 'extracted'
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $extractRoot)
    $extractedPack = Join-Path $extractRoot 'deepseek-flash-1017'
    $extractedInstall = Join-Path $extractedPack 'install.ps1'
    $roundTripTarget = Join-Path $work 'roundtrip-target'
    $rtRes = Invoke-TestProcess -ScriptPath $extractedInstall -Arguments @('-Target', $roundTripTarget, '-Apply')
    Assert-TestCondition ($rtRes.Code -eq 0) "extracted install.ps1 -Apply exits 0 ($($rtRes.Out))"
    Assert-TestCondition ($rtRes.Out -match 'install=6\s+update=0\s+unchanged=0') 'extracted install.ps1 -Apply installs all 6 skills'
    foreach ($skill in $CanonicalSkills) {
        Assert-TestCondition (Test-Path -LiteralPath (Join-Path (Join-Path $roundTripTarget $skill) 'SKILL.md') -PathType Leaf) "round-trip installed $skill"
    }

    # -------------------------------------------------------------------------
    # 8. POSIX sh smoke check (when sh is available on PATH)
    # -------------------------------------------------------------------------
    Write-Host '[8. POSIX sh smoke check]'
    $shCmd = Get-Command sh -ErrorAction SilentlyContinue
    if ($null -eq $shCmd) {
        Write-Host '  SKIP  sh not found on PATH; skipping install.sh execution smoke check'
    }
    else {
        $shSyntaxOut = @(& $shCmd.Source -n $InstallSh 2>&1)
        Assert-TestCondition ($LASTEXITCODE -eq 0) "sh -n install.sh passes ($($shSyntaxOut -join ' '))"

        $shTarget = Join-Path $work 'sh-target'
        $shDryOut = @(& $shCmd.Source $InstallSh --target $shTarget 2>&1)
        Assert-TestCondition ($LASTEXITCODE -eq 0) "install.sh DryRun exits 0 ($($shDryOut -join ' '))"
        Assert-TestCondition (-not (Test-Path -LiteralPath $shTarget)) 'install.sh DryRun writes nothing'

        $shApplyOut = @(& $shCmd.Source $InstallSh --target $shTarget --apply 2>&1)
        Assert-TestCondition ($LASTEXITCODE -eq 0) "install.sh --apply exits 0 ($($shApplyOut -join ' '))"
        foreach ($skill in $CanonicalSkills) {
            Assert-TestCondition (Test-Path -LiteralPath (Join-Path (Join-Path $shTarget $skill) 'SKILL.md') -PathType Leaf) "install.sh --apply installed $skill"
        }
    }

    # -------------------------------------------------------------------------
    # 8b. Windows PowerShell 5.1 smoke check (without -PackRoot)
    # -------------------------------------------------------------------------
    Write-Host '[8b. Windows PowerShell 5.1 smoke check]'
    $ps51Cmd = Get-Command powershell.exe -ErrorAction SilentlyContinue
    if ($null -eq $ps51Cmd) {
        Write-Host '  SKIP  powershell.exe not found on PATH; skipping PowerShell 5.1 smoke check'
    }
    else {
        $ps51Target = Join-Path $work 'ps51-target'
        $ps51DryOut = @(& $ps51Cmd.Source -NoProfile -ExecutionPolicy Bypass -File $InstallPs1 -Target $ps51Target 2>&1)
        Assert-TestCondition ($LASTEXITCODE -eq 0) "powershell.exe install.ps1 DryRun (no -PackRoot) exits 0 ($($ps51DryOut -join ' '))"
        Assert-TestCondition (-not (Test-Path -LiteralPath $ps51Target)) 'powershell.exe install.ps1 DryRun writes nothing'

        $ps51ApplyOut = @(& $ps51Cmd.Source -NoProfile -ExecutionPolicy Bypass -File $InstallPs1 -Target $ps51Target -Apply 2>&1)
        Assert-TestCondition ($LASTEXITCODE -eq 0) "powershell.exe install.ps1 -Apply (no -PackRoot) exits 0 ($($ps51ApplyOut -join ' '))"
        foreach ($skill in $CanonicalSkills) {
            Assert-TestCondition (Test-Path -LiteralPath (Join-Path (Join-Path $ps51Target $skill) 'SKILL.md') -PathType Leaf) "powershell.exe installed $skill"
        }

        $ps51Zip = Join-Path $work 'ps51-offline.zip'
        $ps51PkgOut = @(& $ps51Cmd.Source -NoProfile -ExecutionPolicy Bypass -File $PackagePs1 -OutputPath $ps51Zip 2>&1)
        Assert-TestCondition ($LASTEXITCODE -eq 0) "powershell.exe package-offline.ps1 (no -PackRoot) exits 0 ($($ps51PkgOut -join ' '))"
        Assert-TestCondition (Test-Path -LiteralPath $ps51Zip -PathType Leaf) 'powershell.exe package-offline.ps1 created archive'
    }

    # -------------------------------------------------------------------------
    # 9. Policy isolation
    # -------------------------------------------------------------------------
    Write-Host '[9. Policy isolation]'
    $codexManifest = Get-Content -LiteralPath (Join-Path $RepoRoot 'manifests/managed-skills.codex.txt') -Raw
    $pluginsPsd1 = Get-Content -LiteralPath (Join-Path $RepoRoot 'harness-source/antigravity/plugins.psd1') -Raw
    foreach ($skill in $CanonicalSkills) {
        Assert-TestCondition ($codexManifest -notmatch ([regex]::Escape($skill))) "$skill is absent from manifests/managed-skills.codex.txt"
        Assert-TestCondition ($pluginsPsd1 -notmatch ([regex]::Escape($skill))) "$skill is absent from harness-source/antigravity/plugins.psd1"
    }
}
finally {
    if (Test-Path -LiteralPath $work) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
