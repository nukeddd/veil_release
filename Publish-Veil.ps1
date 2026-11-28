[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('\A(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2,3}\z')]
    [string]$Version,

    [string]$SourceRoot = (Split-Path -Parent $PSScriptRoot),

    [ValidateSet('release', 'dev')]
    [string]$Profile = 'release',

    [switch]$Publish,

    [string]$NotesFile
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repository = 'nukeddd/veil_release'

function ConvertTo-ReleaseVersion([string]$Tag) {
    $number = [version]($Tag -creplace '^v', '')
    if ($number.Build -lt 0) { throw "Invalid release version $Tag." }
    return [version]::new($number.Major, $number.Minor, $number.Build, [Math]::Max(0, $number.Revision))
}

function Invoke-ReleaseFileOperation([scriptblock]$Operation) {
    for ($attempt = 0; ; $attempt++) {
        try {
            & $Operation
            return
        } catch {
            if ($attempt -ge 5) { throw }
            Start-Sleep -Milliseconds (200 * [Math]::Pow(2, $attempt))
        }
    }
}

foreach ($part in $Version.Split('.')) {
    $component = 0
    if (![int]::TryParse($part, [ref]$component)) {
        throw "Invalid release version $Version."
    }
}

if ($Publish) {
    if ($Profile -ne 'release') { throw 'Publishing requires the release profile.' }
    $gh = Get-Command gh -CommandType Application -ErrorAction Stop
    & $gh.Source auth status --hostname github.com
    if ($LASTEXITCODE -ne 0) { throw 'Sign in with gh auth login before publishing.' }
    $latestTag = & $gh.Source api "repos/$repository/releases/latest" --jq '.tag_name'
    if ($LASTEXITCODE -ne 0) { throw 'Could not determine the latest published release.' }
    if ((ConvertTo-ReleaseVersion $Version) -le (ConvertTo-ReleaseVersion $latestTag)) {
        throw "Choose a version newer than $latestTag."
    }
    if ($NotesFile) {
        $notesPath = (Resolve-Path -LiteralPath $NotesFile).Path
    }
}

$SourceRoot = (Resolve-Path -LiteralPath $SourceRoot).Path
$manifest = Join-Path $SourceRoot 'dev/src/veil/client/veilClient/Cargo.toml'
if (!(Test-Path -LiteralPath $manifest -PathType Leaf)) {
    throw "Veil client source was not found under $SourceRoot."
}

$cargo = (Get-Command cargo -CommandType Application).Source
$rustc = (Get-Command rustc -CommandType Application).Source
$compiler = & $rustc -vV
if ($LASTEXITCODE -ne 0 -or !($compiler -contains 'host: x86_64-pc-windows-msvc')) {
    throw 'Veil release packaging requires the x86_64 Windows MSVC Rust toolchain.'
}

$output = Join-Path $SourceRoot "target/veil-release/$Profile/$Version"
New-Item -ItemType Directory -Path $output -Force | Out-Null
$binary = Join-Path $output 'veilClient.exe'
$checksum = Join-Path $output 'veilClient.exe.sha256'
$staging = Join-Path $output ("build-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $staging | Out-Null
$builtBinary = Join-Path $staging 'veilClient.exe'
$versionOutput = Join-Path $staging 'version.txt'

$originalVersion = [Environment]::GetEnvironmentVariable('VEIL_RELEASE_VERSION', 'Process')
Push-Location -LiteralPath $SourceRoot
try {
    [Environment]::SetEnvironmentVariable('VEIL_RELEASE_VERSION', $Version, 'Process')
    & $cargo rustc --locked -p veilClient --bin veilClient --profile $Profile -- -o $builtBinary
    if ($LASTEXITCODE -ne 0) { throw "Veil build failed with exit code $LASTEXITCODE." }

    # A Windows GUI executable can still hold its image open after writing stdout.
    $versionProcess = Start-Process -FilePath $builtBinary -ArgumentList '--version' `
        -WindowStyle Hidden -Wait -PassThru -RedirectStandardOutput $versionOutput
    $compiledVersion = ([string](Get-Content -LiteralPath $versionOutput -Raw)).Trim()
    if ($versionProcess.ExitCode -ne 0 -or $compiledVersion -cne $Version) {
        throw "The built client reported version '$compiledVersion', expected '$Version'."
    }

    $hash = (Get-FileHash -LiteralPath $builtBinary -Algorithm SHA256).Hash.ToLowerInvariant()
    Invoke-ReleaseFileOperation {
        Move-Item -LiteralPath $builtBinary -Destination $binary -Force -ErrorAction Stop
    }
    Set-Content -LiteralPath $checksum -Value "$hash  veilClient.exe" -Encoding ascii
} finally {
    [Environment]::SetEnvironmentVariable('VEIL_RELEASE_VERSION', $originalVersion, 'Process')
    Pop-Location
    try {
        $stageDirectory = Get-Item -LiteralPath $staging
        $resolvedOutput = (Resolve-Path -LiteralPath $output).Path
        if ($stageDirectory.Parent.FullName -ne $resolvedOutput -or
            $stageDirectory.Name -notmatch '^build-[a-f0-9]{32}$' -or
            ($stageDirectory.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Unexpected release staging directory.'
        }
        Invoke-ReleaseFileOperation {
            foreach ($name in @('veilClient.exe', 'veilClient.pdb', 'veilClient.d', 'version.txt')) {
                [IO.File]::Delete((Join-Path $stageDirectory.FullName $name))
            }
            [IO.Directory]::Delete($stageDirectory.FullName)
        }
    } catch {
        Write-Warning "Could not clean release staging directory '$staging': $_" -WarningAction Continue
    }
}

Write-Host "Client package $binary"
Write-Host "SHA-256 $hash"

if ($Publish) {
    $releaseArgs = @('release', 'create', $Version, $binary, $checksum,
        '--repo', $repository, '--title', "Veil $Version", '--latest')
    if ($NotesFile) {
        $releaseArgs += @('--notes-file', $notesPath)
    } else {
        $releaseArgs += @('--notes', "Veil Client $Version.")
    }
    & $gh.Source @releaseArgs
    if ($LASTEXITCODE -ne 0) { throw "Release publication failed with exit code $LASTEXITCODE." }
}
