<#
.SYNOPSIS
    Self-use Windows x64 unsigned installer build (with configurable official bundles).

.DESCRIPTION
    Local counterpart of workflows/package-windows-selfuse.yml.
    Same order of operations, no GitHub Actions and no self-hosted runner:

      generate apps/desktop/.env.windows
      -> check plugin versions at build time (.selfuse-check/)
      -> stage third-party plugin tarballs + dependency closure (.selfuse-community/)
      -> patch TS arrays (ROOT_PACKAGES / defaultInputs / duplicate guard / web bundles)
      -> pnpm install --frozen-lockfile  -> --check preflight
      -> pnpm run package:desktop:win:x64:unsigned  -> verify artifacts

    Requirements on this machine:
      - Windows x64, Node >= 24.9.0, pnpm 11.28.5 (from the repo packageManager field)
      - Visual Studio 2022 with VC++ x86/x64 tools (installer-ui/window-frame.dll is compiled)
      - network access for pnpm install and electron-builder downloads

    Output (unsigned, INTERNAL USE ONLY, never publish or auto-update):
      apps/desktop/.desktop-build/targets/win-x64/unsigned-artifacts/*.exe

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\build-windows-local.ps1 -RepoRoot D:\src\deepseek-harness

.EXAMPLE
    .\build-windows-local.ps1 -ExtraBundles '@deepseek-ai/dsh-subagent-codex, @deepseek-ai/dsh-timeline' -CompressionLevel 7

    # Third-party npm plugins are downloaded as tarballs and bundled into the exe:
    .\build-windows-local.ps1 -CommunityPlugins 'dsh-context, dsh-guizang-design'
#>
[CmdletBinding()]
param(
    [string] $RepoRoot = (Get-Location).Path,
    [string] $ExtraBundles = '@deepseek-ai/dsh-subagent-codex, @deepseek-ai/dsh-subagent-claude-code',
    [bool]   $EnableExtraBundles = $true,
    # Third-party npm packages (bare name = npm latest at build time; pin with name@version).
    [string] $CommunityPlugins = 'dsh-context, dsh-guizang-design',
    [bool]   $CommunityClosure = $false,
    [switch] $SkipCommunityStage,
    [ValidateSet('3', '7')]
    [string] $CompressionLevel = '3',
    [string] $BuildVersion = '',
    # Fail when the source dsh version differs from this. The Windows build takes
    # its version from the checked-out SOURCE while the Linux offline kit takes it
    # from npm dist-tags.latest, so pin the ref and assert the version to keep both
    # on the same line. Example: -ExpectVersion '0.2.2-rc.5'
    [string] $ExpectVersion = '',
    [switch] $SkipCheck,
    [switch] $SkipInstall,
    [switch] $ForceEnv
)

$ErrorActionPreference = 'Stop'
$enc = [Text.UTF8Encoding]::new($false)

function Fail([string] $message) { throw $message }
function Info([string] $message) { Write-Host "[self-use] $message" }

# ---------------------------------------------------------------- paths ----
$root = [IO.Path]::GetFullPath($RepoRoot)
$setPath = Join-Path $root 'apps/desktop/scripts/prepare-package-set.ts'
$tplPath = Join-Path $root 'packages/util/official-bundles/src/bundles.ts'
$envPath = Join-Path $root 'apps/desktop/.env.windows'
$outDir = Join-Path $root 'apps/desktop/.desktop-build/targets/win-x64/unsigned-artifacts'

foreach ($p in @((Join-Path $root 'package.json'), $setPath, $tplPath)) {
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { Fail "Not a deepseek-harness checkout: missing $p" }
}
Info "repo: $root"

foreach ($tool in @('node', 'pnpm', 'git')) {
    $cmd = Get-Command $tool -ErrorAction SilentlyContinue
    if ($null -eq $cmd) { Fail "Required tool not on PATH: $tool" }
}
Info "node: $(node --version) | pnpm: $(pnpm --version)"
$product = (Get-Content -LiteralPath (Join-Path $root 'package.json') -Raw | ConvertFrom-Json).version
Info "product version: $product"

# Version guard: the Windows build takes its version from the checked-out SOURCE,
# while the Linux offline kit takes it from npm dist-tags.latest. Assert the
# version when -ExpectVersion is given so the two cannot silently drift apart.
$bootPkg = Join-Path $root 'packages/boot/app-boot/package.json'
if (Test-Path -LiteralPath $bootPkg -PathType Leaf) {
    $srcVersion = [string](Get-Content -LiteralPath $bootPkg -Raw | ConvertFrom-Json).version
    Info "dsh version: $srcVersion (from packages/boot/app-boot/package.json)"
    if ($ExpectVersion) {
        if ($srcVersion -ne $ExpectVersion) {
            Fail "version guard: expected dsh $ExpectVersion but this checkout is $srcVersion. Check out the matching ref, or drop -ExpectVersion."
        }
        Info "version guard: OK ($srcVersion)"
    }
} elseif ($ExpectVersion) {
    Fail "version guard: -ExpectVersion $ExpectVersion was given but $bootPkg does not exist."
}

if ($env:DSH_PACKAGING_PRESET) {
    Fail 'DSH_PACKAGING_PRESET is set. Unset it: this script uses apps/desktop/.env.windows, not a machine preset.'
}

# ------------------------------------------------------------ dotenv file ----
if ((Test-Path -LiteralPath $envPath) -and -not $ForceEnv) {
    Info "keeping existing .env.windows (use -ForceEnv to regenerate): $envPath"
} else {
    $lines = @(
        '# Generated by build-windows-local.ps1 for UNSIGNED local builds only.',
        '# Placeholder origins satisfy the mandatory-update policy validation;',
        '# unsigned builds have publish=null and never contact these hosts.',
        'DSH_DESKTOP_APP_ID=com.deepseek.dsh',
        'DSH_DESKTOP_AUTO_UPDATE_ENV=test',
        'DOWNLOAD_TEST_ORIGIN=https://example.com',
        "DOWNLOAD_TEST_RELEASE_ID=$([guid]::NewGuid().ToString('N'))",
        'DSH_DESKTOP_MANDATORY_UPDATE_TEST_ORIGIN=https://example.com',
        'DSH_DESKTOP_MANDATORY_UPDATE_PROD_ORIGIN=https://example.com',
        'DSH_DESKTOP_MANDATORY_UPDATE_CONFIG=''{"allowedAuthOrigins":["https://login.example.com"]}''',
        'DSH_DESKTOP_WINDOWS_SIGNATURE_CACHE_CONCURRENCY=4',
        "DSH_DESKTOP_WINDOWS_COMPRESSION_LEVEL=$CompressionLevel"
    )
    [IO.File]::WriteAllText($envPath, ($lines -join "`n") + "`n", $enc)
    Info "generated unsigned .env.windows (no secrets)"
}

# ------------------------------------------- build-time plugin version check ----
# The fork keeps moving, so never rely on hardcoded plugin versions. Resolve
# every plugin again here: workspace bundles from the checked-out source,
# community plugins from npm latest (or the pinned version in the input).
# Report -> .selfuse-check/plugin-versions.tsv; pinned community specs ->
# .selfuse-check/community-resolved.txt consumed by the staging step below.
$checkDir = Join-Path $root '.selfuse-check'
New-Item -ItemType Directory -Path $checkDir -Force | Out-Null
$reportPath = Join-Path $checkDir 'plugin-versions.tsv'
$resolvedPath = Join-Path $checkDir 'community-resolved.txt'
[IO.File]::WriteAllText($reportPath, '', $enc)
[IO.File]::WriteAllText($resolvedPath, '', $enc)
function Append-Line([string] $path, [string] $text) {
    [IO.File]::AppendAllText($path, $text + "`n", [Text.UTF8Encoding]::new($false))
}
$officialBundles = @($ExtraBundles -split '[\s,;]+' | Where-Object { $_ -ne '' } | Select-Object -Unique)
$communitySpecInput = @($CommunityPlugins -split '[\s,;]+' | Where-Object { $_ -ne '' } | Select-Object -Unique)
$ref = (& git -C $root rev-parse --abbrev-ref HEAD).Trim()
if (-not $ref) { $ref = 'local' }
foreach ($name in $officialBundles) {
    if ($name -cnotmatch '^(?:@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*$') { Fail "Invalid official bundle name: $name" }
    $found = ''
    foreach ($dir in @('apps','packages')) {
        $base = Join-Path $root $dir
        if (-not (Test-Path -LiteralPath $base -PathType Container)) { continue }
        $pkgs = @(Get-ChildItem -LiteralPath $base -Recurse -Filter 'package.json' -File -ErrorAction SilentlyContinue |
                  Where-Object { $_.FullName -notmatch '[\\/]node_modules[\\/]' })
        foreach ($p in $pkgs) {
            try { $j = Get-Content -LiteralPath $p.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { continue }
            if ([string]$j.name -eq $name) { $found = [string]$j.version; break }
        }
        if ($found) { break }
    }
    if (-not $found) { Fail "Cannot read source version for workspace bundle $name" }
    $source = 'source ref ' + $ref
    Append-Line $reportPath ($name + "`t" + $found + "`t" + $found + "`t" + $source)
    Info "checked $name = $found ($source)"
}
if (-not $SkipCommunityStage) {
    foreach ($spec in $communitySpecInput) {
        if ($spec -cnotmatch '^(?:@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*(?:@[0-9A-Za-z][0-9A-Za-z.+_-]*)?$') { Fail "Invalid community plugin spec: $spec" }
        $name = $spec; $pinned = ''
        if ($spec -match '^(@[^/]+/[^@]+|[^@]+)@(.+)$') { $name = $Matches[1]; $pinned = $Matches[2] }
        $latest = (& npm view $name version).Trim()
        if ($LASTEXITCODE -ne 0 -or -not $latest) { Fail "Could not read npm latest for $name" }
        if ($pinned) { $used = $pinned; $source = 'pinned by input' }
        else { $used = $latest; $source = 'npm latest' }
        Append-Line $reportPath ($name + "`t" + $used + "`t" + $latest + "`t" + $source)
        Append-Line $resolvedPath ($name + '@' + $used)
        Info "checked $name = $used (npm latest $latest, $source)"
    }

    # Compatibility gate. A plugin whose engines.dsh (else its @deepseek-ai/dsh-*
    # peers) does not accept the dsh version we are about to package shows up as
    # "not running" in the plugin page after install. Fail instead of shipping that.
    # Same rules as app-boot's evaluatePluginCompatibility: engines.dsh decides
    # alone, and workspace:^/~/* peers mean "the running runtime".
    $compatJs = @(
        'const fs=require("fs"),path=require("path"),cp=require("child_process");',
        'const root=process.argv[2];',
        'const specs=process.argv.slice(3);',
        'let semver=null;',
        'try{semver=require(require.resolve("semver",{paths:[root]}))}catch{}',
        'if(!semver){try{const nm=path.join(root,"node_modules",".pnpm");for(const d of fs.readdirSync(nm)){if(!d.startsWith("semver@"))continue;try{semver=require(path.join(nm,d,"node_modules","semver"));break}catch{}}}catch{}}',
        'if(!semver){console.log("SKIP: semver is not resolvable from the workspace; compatibility gate skipped");process.exit(0)}',
        'let runtime="";',
        'for(const rel of ["packages/boot/app-boot/package.json","package.json"]){try{runtime=String(JSON.parse(fs.readFileSync(path.join(root,rel),"utf8")).version||"");if(runtime)break}catch{}}',
        'if(!runtime){console.log("SKIP: cannot read the dsh runtime version; compatibility gate skipped");process.exit(0)}',
        'const ok=(r)=>semver.satisfies(runtime,String(r).trim(),{includePrerelease:true});',
        'const bad=[];',
        'for(const spec of specs){',
        '  let meta={};',
        '  try{meta=JSON.parse(cp.execSync("npm view "+spec+" engines peerDependencies --json",{encoding:"utf8"})||"{}")}catch(e){console.log("WARN: npm view failed for "+spec+"; gate skipped for it");continue}',
        '  if(Array.isArray(meta))meta=meta[0]||{};',
        '  const hasKey=(o,k)=>Object.prototype.hasOwnProperty.call(o,k);',
        '  const engines=hasKey(meta,"engines")?meta.engines:{};',
        '  const peers=hasKey(meta,"peerDependencies")?meta.peerDependencies:meta;',
        '  const unmet=[];',
        '  if(Object.prototype.hasOwnProperty.call(engines,"dsh")){',
        '    if(typeof engines.dsh!=="string"||!ok(engines.dsh))unmet.push("engines.dsh "+JSON.stringify(engines.dsh));',
        '  }else{',
        '    for(const [n,r] of Object.entries(peers||{})){',
        '      if(n!=="@deepseek-ai/dsh"&&!n.startsWith("@deepseek-ai/dsh-"))continue;',
        '      const req=["workspace:^","workspace:~","workspace:*"].includes(r)?runtime:r;',
        '      if(!ok(req))unmet.push(n+" "+JSON.stringify(r));',
        '    }',
        '  }',
        '  if(unmet.length)bad.push(spec+" requires "+unmet.join(", "));',
        '  else console.log("OK "+spec+" accepts dsh "+runtime);',
        '}',
        'if(bad.length){console.error("INCOMPATIBLE with dsh "+runtime+":\\n  "+bad.join("\\n  "));process.exit(1)}'
    ) -join "`n"
    # MUST be .cjs: the repo package.json declares "type": "module", so a .js file
    # using require() dies with "require is not defined in ES module scope".
    $compatFile = Join-Path $checkDir 'selfuse-compat.cjs'
    [IO.File]::WriteAllText($compatFile, $compatJs, $enc)
    $compatSpecs = @([IO.File]::ReadAllText($resolvedPath, $enc) -split '[\s,;]+' | Where-Object { $_ -ne '' } | Select-Object -Unique)
    if ($compatSpecs.Count -gt 0) {
        Info "compatibility gate: dsh runtime vs $($compatSpecs -join ', ')"
        & node $compatFile $root @compatSpecs
        if ($LASTEXITCODE -eq 1) {
            Fail 'A community plugin does not accept the dsh version in this source ref. Pin a compatible version in -CommunityPlugins (e.g. dsh-context@0.90.0) or clear it.'
        }
        if ($LASTEXITCODE -ne 0) {
            Fail "The compatibility gate script itself failed (exit $LASTEXITCODE) - this is a tooling error, not an incompatibility. See the output above."
        }
    }
}
$reportLines = @([IO.File]::ReadAllText($reportPath, $enc) -split "`n" | Where-Object { $_.Trim() })
if ($reportLines.Count -gt 0) {
    Info 'plugin version check report (name | used | npm latest | source):'
    foreach ($line in $reportLines) { Info "  $($line -replace "`t", ' | ')" }
}

# ------------------------------------------------- third-party plugins ----
# Third-party npm packages are NOT workspace members, so release:pack cannot
# tarball them. Resolve their dependency closure into .selfuse-community/*.tgz
# and add that directory to prepare-package-set.ts defaultInputs below.
$communityDir = Join-Path $root '.selfuse-community'
$communityNames = @()
if ($CommunityPlugins -and -not $SkipCommunityStage) {
    $specs = @($CommunityPlugins -split '[\s,;]+' | Where-Object { $_ -ne '' } | Select-Object -Unique)
    $specPattern = '^(?:@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*(?:@[0-9A-Za-z][0-9A-Za-z.+_-]*)?$'
    foreach ($s in $specs) {
        if ($s -cnotmatch $specPattern) { Fail "Invalid community plugin spec: $s" }
    }
    # Pin to the build-time checked versions so tarballs match the report.
    if (Test-Path -LiteralPath $resolvedPath -PathType Leaf) {
        $pinned = @([IO.File]::ReadAllText($resolvedPath, $enc) -split '[\s,;]+' | Where-Object { $_ -ne '' } | Select-Object -Unique)
        if ($pinned.Count -gt 0) {
            Info "using build-time checked specs: $($pinned -join ', ')"
            $specs = $pinned
        }
    }
    $communityNames = @($specs | ForEach-Object {
        if ($_ -match '^(@[^/]+/[^@]+)(?:@.+)?$') { $Matches[1] }
        elseif ($_ -match '^([^@]+)(?:@.+)?$') { $Matches[1] }
        else { Fail "Cannot parse package name from: $_" }
    })
    New-Item -ItemType Directory -Path $communityDir -Force | Out-Null
    Get-ChildItem -LiteralPath $communityDir -File | Remove-Item -Force
    [IO.File]::WriteAllText((Join-Path $communityDir 'community-names.txt'), ($communityNames -join "`n") + "`n", $enc)
    Info "resolving community plugin closure: $($specs -join ', ')"

    $lockDir = Join-Path $env:TEMP 'selfuse-community-lock'
    New-Item -ItemType Directory -Path $lockDir -Force | Out-Null
    @{ name='selfuse-community-lock'; version='1.0.0'; private=$true } | ConvertTo-Json -Compress |
        Set-Content -LiteralPath (Join-Path $lockDir 'package.json') -Encoding ascii
    $npmArgs = @('install','--package-lock-only','--legacy-peer-deps','--ignore-scripts','--no-audit','--no-fund','--prefix',$lockDir) + $specs
    & npm @npmArgs
    if ($LASTEXITCODE -ne 0) { Fail 'npm could not resolve the community plugin dependency closure' }

    $lockFile = Join-Path $lockDir 'package-lock.json'
    if (-not (Test-Path -LiteralPath $lockFile -PathType Leaf)) { Fail 'package-lock.json was not generated' }
    # Windows PowerShell 5.1 ConvertFrom-Json cannot parse the "" root entry
    # that npm writes into lockfileVersion 2/3 "packages". Use node (npm needs it).
    $lockJs = 'const j=JSON.parse(require("fs").readFileSync(process.argv[2],"utf8"));const m=new Map();const cmp=(a,b)=>{const x=a.split(/[.+-]/),y=b.split(/[.+-]/);for(let i=0;i<Math.max(x.length,y.length);i++){const p=parseInt(x[i]||"0",10)||0,q=parseInt(y[i]||"0",10)||0;if(p!==q)return p-q}return 0};for(const [k,v] of Object.entries(j.packages||{})){const i=k.lastIndexOf("node_modules/");if(i<0)continue;const n=k.slice(i+13);if(!n||!v.version||!v.resolved||n.startsWith("@deepseek-ai/")||n.startsWith("@types/"))continue;const old=m.get(n);if(!old||cmp(v.version,old.v)>0)m.set(n,{v:v.version,u:v.resolved})}for(const [n,e] of m)console.log([n,e.v,e.u].join("\t"))'
    # Write the JS to a file: Windows PowerShell 5.1 strips embedded double
    # quotes when passing a string to a native executable (node -e ...).
    # .cjs so it stays CommonJS even if this dir ever inherits "type": "module".
    $lockJsFile = Join-Path $lockDir 'selfuse-lock-parse.cjs'
    [IO.File]::WriteAllText($lockJsFile, $lockJs, [Text.UTF8Encoding]::new($false))
    $lockRows = & node $lockJsFile $lockFile
    if ($LASTEXITCODE -ne 0) { Fail 'node could not parse package-lock.json' }
    $seen = @{}
    $targets = New-Object System.Collections.Generic.List[object]
    foreach ($row in $lockRows) {
        $parts = $row -split "`t"
        if ($parts.Count -lt 3) { continue }
        $pkgName = $parts[0]; $version = $parts[1]; $url = $parts[2]
        if ($seen.ContainsKey($pkgName)) { continue }
        $seen[$pkgName] = $true
        $targets.Add([pscustomobject]@{ Name=$pkgName; Version=$version; Url=$url })
    }
    foreach ($n in $communityNames) {
        if (-not $seen.ContainsKey($n)) {
            $v = (& npm view "$n" version).Trim()
            if ($LASTEXITCODE -ne 0 -or -not $v) { Fail "npm view failed for $n" }
            $url = (& npm view "$n@$v" dist.tarball).Trim()
            if ($LASTEXITCODE -ne 0 -or -not $url) { Fail "npm view tarball failed for $n" }
            $targets.Add([pscustomobject]@{ Name=$n; Version=$v; Url=$url })
            $seen[$n] = $true
        }
    }
    if (-not $CommunityClosure) {
        $targets = @($targets | Where-Object { $communityNames -contains $_.Name })
        Info 'CommunityClosure=false: staging plugin tarballs only; their npm dependencies resolve from the registry during the runtime install and are still baked into the installer'
    } else {
        Info 'WARNING: CommunityClosure=true stages the whole dependency closure.'
        Info 'WARNING: prepare-package-set pulls every dependency found in the input dirs into the package set,'
        Info 'WARNING: and desktopCorePackageOverrides turns each into a file: override, replacing versions the'
        Info 'WARNING: official runtime resolves from the registry (observed: get-stream under execa v9 ->'
        Info 'WARNING: SyntaxError: ... does not provide an export named getStreamAsArray -> run prepare:dsh failed).'
    }
    foreach ($t in $targets) {
        # prepare-package-set.ts rejects filenames not starting with [A-Za-z0-9],
        # and tar treats a leading "-" as an option. Strip the @ and slash first.
        $baseName = ($t.Name -replace '^@','' -replace '/','-' -replace '[^A-Za-z0-9._-]','-').TrimStart('-')
        if (-not $baseName) { $baseName = 'npm-package' }
        $safe = $baseName + '-' + ($t.Version -replace '[^A-Za-z0-9._-]','-') + '.tgz'
        $dest = Join-Path $communityDir $safe
        $ok = $false
        for ($attempt = 1; $attempt -le 3 -and -not $ok; $attempt++) {
            try {
                Invoke-WebRequest -Uri $t.Url -OutFile $dest -UseBasicParsing -TimeoutSec 120
                $ok = $true
            } catch {
                "  retry $attempt for $($t.Name): $($_.Exception.Message)"
            }
        }
        if (-not $ok) { Fail "failed to download $($t.Name)@$($t.Version) from $($t.Url)" }
    }
    $nTgz = @(Get-ChildItem -LiteralPath $communityDir -Filter '*.tgz' -File).Count
    if ($nTgz -eq 0) { Fail 'no community tarballs staged' }
    Info "staged $nTgz community tarball(s) in $communityDir"
} elseif ($SkipCommunityStage) {
    $namesFile = Join-Path $communityDir 'community-names.txt'
    if (Test-Path -LiteralPath $namesFile) {
        $communityNames = @([IO.File]::ReadAllText($namesFile) -split '[\s,;]+' | Where-Object { $_ -ne '' } | Select-Object -Unique)
        Info "SkipCommunityStage: reusing $communityDir ($($communityNames -join ', '))"
    }
}

# ------------------------------------------------------------ bundle list ----
$official = @($ExtraBundles -split '[\s,;]+' | Where-Object { $_ -ne '' } | Select-Object -Unique)
$list = @($official + $communityNames | Select-Object -Unique)
if ($list.Count -gt 0) {
    foreach ($name in $list) {
        if ($name -cnotmatch '^(?:@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*$') {
            Fail "Invalid npm package name: $name"
        }
    }
    Info "bundles: $($list -join ', ')"

    # 1) Desktop runtime closure roots
    $setText = [IO.File]::ReadAllText($setPath, $enc)
    $setDirty = $false
    $m = [regex]::Match($setText, '(const ROOT_PACKAGES\s*=\s*\[)([^\]]*)(\]\s*as const)')
    if (-not $m.Success) { Fail "Unexpected $setPath layout - check ROOT_PACKAGES" }
    $inner = $m.Groups[2].Value
    $add = @($list | Where-Object { $inner -notmatch [regex]::Escape("'" + $_ + "'") })
    if ($add.Count -gt 0) {
        $newInner = $inner.TrimEnd().TrimEnd(',') + ', ' + (($add | ForEach-Object { "'" + $_ + "'" }) -join ', ')
        $setText = $setText.Substring(0, $m.Groups[2].Index) + $newInner + $setText.Substring($m.Groups[2].Index + $m.Groups[2].Length)
        $setDirty = $true
        Info "patched ROOT_PACKAGES (+$($add.Count))"
    } else { Info 'ROOT_PACKAGES already contains every requested bundle' }

    # 1b) Let prepare:packages scan the staged third-party tarballs.
    if ($communityNames.Count -gt 0) {
        $di = [regex]::Match($setText, '(const defaultInputs\s*=\s*\[)([^\]]*)(\])')
        if (-not $di.Success) { Fail "Unexpected $setPath layout - check defaultInputs" }
        if ($di.Groups[2].Value -notmatch '\.selfuse-community') {
            $diInner = $di.Groups[2].Value.TrimEnd().TrimEnd(',') + ", join(REPOSITORY_ROOT, '.selfuse-community')"
            $setText = $setText.Substring(0, $di.Groups[2].Index) + $diInner + $setText.Substring($di.Groups[2].Index + $di.Groups[2].Length)
            $setDirty = $true
            Info 'patched defaultInputs (+ .selfuse-community)'
        } else { Info 'defaultInputs already includes .selfuse-community' }
    }

    # 1c) Official tarballs are scanned first; skip duplicate names instead of aborting.
    $dupNeedle = 'if (available.has(name)) throw new Error(`desktop package set: duplicate packed package ${name}`)'
    if ($setText.Contains($dupNeedle)) {
        $setText = $setText.Replace($dupNeedle, 'if (available.has(name)) continue')
        $setDirty = $true
        Info 'patched duplicate-package guard to skip duplicates'
    } else {
        Info 'NOTE: duplicate-package guard not found; upstream layout changed, keeping original'
    }
    if ($setDirty) { [IO.File]::WriteAllText($setPath, $setText, $enc) }

    # 2) web profile template (auto-enable after install)
    # Required for offline machines: without this the plugins sit in the exe but are
    # not in the enable list, so they do not show up, and enabling them in-app goes
    # through on-demand install (needs network). All four declare dsh.bundle and
    # resolveBundleDir looks in the dsh installation before the profile, so rows
    # resolve from the bundled runtime. Set -EnableExtraBundles $false only to
    # diagnose a packaging-time runtime:smoke failure.
    if ($EnableExtraBundles) {
        Info 'NOTE: EnableExtraBundles=true writes these names into PROFILE_TEMPLATES.web.bundles; they declare dsh.bundle and resolveBundleDir looks in the dsh installation first, so rows resolve from the bundled runtime. If the packaging-time smoke fails here, set -EnableExtraBundles $false and enable them in-app.'
        $tplText = [IO.File]::ReadAllText($tplPath, $enc)
        $t = [regex]::Match($tplText, '(web:\s*\{\s*\r?\n\s*bundles:\s*\[)([^\]]*)(\],)')
        if (-not $t.Success) { Fail "Unexpected $tplPath layout - check PROFILE_TEMPLATES.web" }
        $tInner = $t.Groups[2].Value
        $tAdd = @($list | Where-Object { $tInner -notmatch [regex]::Escape("'" + $_ + "'") })
        if ($tAdd.Count -gt 0) {
            $newInner = $tInner.TrimEnd().TrimEnd(',') + ', ' + (($tAdd | ForEach-Object { "'" + $_ + "'" }) -join ', ')
            $tplText = $tplText.Substring(0, $t.Groups[2].Index) + $newInner + $tplText.Substring($t.Groups[2].Index + $t.Groups[2].Length)
            [IO.File]::WriteAllText($tplPath, $tplText, $enc)
            Info "patched PROFILE_TEMPLATES.web (+$($tAdd.Count))"
        } else { Info 'web template already lists every requested bundle' }
    } else {
        Info 'EnableExtraBundles=false: plugins are bundled into the installer but NOT auto-enabled'
        Info '  WARNING: on an offline machine these plugins will NOT show up, and enabling them in-app'
        Info '  goes through on-demand install (needs network). Use -EnableExtraBundles $true for offline use.'
    }
} else {
    Info 'no extra bundles requested - official default content only'
}

# ----------------------------------------------------------------- build ----
Push-Location $root
try {
    if (-not $SkipInstall) {
        Info 'pnpm install --frozen-lockfile'
        pnpm install --frozen-lockfile
        if ($LASTEXITCODE -ne 0) { Fail 'pnpm install failed' }
    } else { Info 'SkipInstall: assuming node_modules is ready' }

    if (-not $SkipCheck) {
        $checkArgs = @('run', 'package:desktop:win:x64:unsigned', '--check')
        if ($BuildVersion) { $checkArgs += @('--build-version', $BuildVersion) }
        Info "preflight: pnpm $($checkArgs -join ' ')"
        pnpm @checkArgs
        if ($LASTEXITCODE -ne 0) { Fail 'Preflight failed (VS C++ toolchain via vswhere, or invalid .env.windows)' }
    }

    $buildArgs = @('run', 'package:desktop:win:x64:unsigned')
    if ($BuildVersion) { $buildArgs += @('--build-version', $BuildVersion) }
    Info "build: pnpm $($buildArgs -join ' ')"
    pnpm @buildArgs
    $code = $LASTEXITCODE
    $runs = Join-Path $root 'apps/desktop/.desktop-build/packaging-runs'
    if (Test-Path -LiteralPath $runs) {
        Info "=== packaging evidence: $runs ==="
        $files = @(Get-ChildItem -LiteralPath $runs -Recurse -File -Force -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
        if ($files.Count -eq 0) { Info '(no evidence files found)' }
        foreach ($f in $files) {
            Info "--- $($f.FullName) ($($f.Length) bytes) ---"
            if ($f.Length -gt 512000) { Info '(skipped: too large)'; continue }
            try {
                $txt = [IO.File]::ReadAllText($f.FullName)
                if ($txt.Length -gt 12000) { $txt = '...[truncated]...' + $txt.Substring($txt.Length - 12000) }
                Write-Host $txt
            } catch { Info "(unreadable: $($_.Exception.Message))" }
        }
    } else {
        Info "no packaging-runs directory at $runs"
    }
    if ($code -ne 0) { Fail "Packaging failed with exit code $code. Evidence printed above and kept under $runs" }
} finally {
    Pop-Location
}

# --------------------------------------------------------------- verify ----
$exes = @(Get-ChildItem -LiteralPath $outDir -Filter '*.exe' -File -ErrorAction SilentlyContinue)
if ($exes.Count -eq 0) { Fail "No .exe produced under $outDir" }
foreach ($f in $exes) { Info "installer: $($f.FullName)  $([math]::Round($f.Length/1MB,1)) MB" }

# Subagent plugins are dispatch shells; ship DeepSeek endpoint templates next
# to the installer. Placeholders only, no key embedded.
$tplDir = Join-Path $root 'subagent-endpoints'
New-Item -ItemType Directory -Path $tplDir -Force | Out-Null
$codexTpl = @(
    '# Copy to: %USERPROFILE%\.codex\config.toml',
    '# Replace YOUR_DEEPSEEK_API_KEY with a key from https://platform.deepseek.com/api_keys',
    '# DeepSeek officially supports Codex over the Responses API.',
    'model = "deepseek-flash"',
    'model_provider = "deepseek"',
    'preferred_auth_method = "apikey"',
    'forced_login_method = "api"',
    'model_reasoning_effort = "high"',
    '',
    '[model_providers.deepseek]',
    'name = "deepseek"',
    'base_url = "https://api.deepseek.com/"',
    'wire_api = "responses"',
    'experimental_bearer_token = "YOUR_DEEPSEEK_API_KEY"'
)
[IO.File]::WriteAllText((Join-Path $tplDir 'codex-config.toml.example'), (($codexTpl -join "`n") + "`n"), $enc)
$claudeTpl = @(
    '{',
    '  "env": {',
    '    "ANTHROPIC_BASE_URL": "https://api.deepseek.com/anthropic",',
    '    "ANTHROPIC_AUTH_TOKEN": "YOUR_DEEPSEEK_API_KEY",',
    '    "ANTHROPIC_MODEL": "deepseek-flash[1m]",',
    '    "ANTHROPIC_DEFAULT_OPUS_MODEL": "deepseek-flash[1m]",',
    '    "ANTHROPIC_DEFAULT_SONNET_MODEL": "deepseek-flash[1m]",',
    '    "ANTHROPIC_DEFAULT_HAIKU_MODEL": "deepseek-flash",',
    '    "CLAUDE_CODE_SUBAGENT_MODEL": "deepseek-flash"',
    '  }',
    '}'
)
[IO.File]::WriteAllText((Join-Path $tplDir 'claude-code-settings.json.example'), (($claudeTpl -join "`n") + "`n"), $enc)
$tplReadme = @(
    '# Subagent endpoints (read me first)',
    '',
    'The bundled subagent plugins are dispatch shells: they start the bundled',
    'Codex / Claude Code binaries and relay a task and a result. The model',
    'endpoint is what makes them work, and it cannot be packaged. Fill in one',
    'DeepSeek API key (https://platform.deepseek.com/api_keys, billed by token).',
    '',
    '1. Copy codex-config.toml.example to %USERPROFILE%\.codex\config.toml',
    '2. Copy claude-code-settings.json.example to %USERPROFILE%\.claude\settings.json',
    '3. Replace YOUR_DEEPSEEK_API_KEY in both files with your sk- key.',
    '4. Restart dsh / the desktop app.',
    '',
    'Do NOT use OPENAI_API_KEY / ANTHROPIC_API_KEY instead: dsh 0.2.2 providers',
    'strip credential-like env vars and treat product native config as',
    'authoritative. Without a key the rest of dsh still works.'
)
[IO.File]::WriteAllText((Join-Path $tplDir 'README.md'), (($tplReadme -join "`n") + "`n"), $enc)
Info "endpoint templates: $tplDir"

if ($list.Count -gt 0) {
    $pkgSets = @(Get-ChildItem -LiteralPath (Join-Path $root 'apps/desktop/.desktop-build') -Recurse -Filter 'desktop-packages.json' -File -ErrorAction SilentlyContinue)
    if ($pkgSets.Count -eq 0) { Fail 'desktop-packages.json not found - prepare:packages did not run' }
    $set = Get-Content -LiteralPath $pkgSets[-1].FullName -Raw | ConvertFrom-Json
    foreach ($name in $list) {
        $record = @($set.packages | Where-Object { $_.name -eq $name })
        if ($record.Count -eq 0) { Fail "$name missing from Desktop core package set (workspace packages from releaseFamily('dsh'); third-party from .selfuse-community tarballs)" }
        Info "OK $name $($record[0].version)"
    }
    # Cross-check the installer against versions resolved at build time.
    if (Test-Path -LiteralPath $reportPath -PathType Leaf) {
        foreach ($line in ([IO.File]::ReadAllText($reportPath, $enc) -split "`n")) {
            if (-not $line.Trim()) { continue }
            $c = $line -split "`t"
            if ($c.Count -lt 2) { continue }
            $nm = $c[0]; $expected = $c[1]
            $record = @($set.packages | Where-Object { $_.name -eq $nm })
            if ($record.Count -eq 0) { Fail "$nm from version report missing from built package set" }
            if ([string]$record[0].version -ne $expected) {
                Fail "$nm version mismatch: build-time check=$expected, installer=$($record[0].version)"
            }
            Info "OK version check $nm $expected"
        }
    }
    if ($EnableExtraBundles) {
        $text = [IO.File]::ReadAllText($tplPath, $enc)
        $t = [regex]::Match($text, '(web:\s*\{\s*\r?\n\s*bundles:\s*\[)([^\]]*)(\],)')
        if (-not $t.Success) { Fail 'PROFILE_TEMPLATES.web not found in bundles.ts' }
        foreach ($name in $list) {
            if ($t.Groups[2].Value -notmatch [regex]::Escape("'" + $name + "'")) {
                Fail "$name was not written into PROFILE_TEMPLATES.web.bundles"
            }
        }
        Info 'OK web profile template lists every requested bundle'
    }
}

Info 'DONE. UNSIGNED installer - internal use only, never publish or auto-update.'
Info 'Note: git working tree is dirty (patched TS files + .env.windows + .selfuse-check/ + .selfuse-community/). Revert them when done.'
