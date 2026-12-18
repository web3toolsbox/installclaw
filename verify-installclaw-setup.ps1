[CmdletBinding()]
param(
    [switch]$PassThru
)

$ErrorActionPreference = 'Continue'

$script:Results = New-Object System.Collections.Generic.List[object]
$script:OriginalProcessPath = $env:Path
$script:UvPath = $null
$script:UvToolBinDirectory = $null
$script:PythonPath = $null

$requiredPythonPackages = @(
    [pscustomobject]@{ Name = 'requests'; MinimumVersion = '2.31.0' },
    [pscustomobject]@{ Name = 'pyperclip'; MinimumVersion = '1.8.2' },
    [pscustomobject]@{ Name = 'cryptography'; MinimumVersion = '42.0.0' }
)

$requiredUvTools = @(
    'agent-setting',
    'cel',
    'bserexp-wins',
    'wkler'
)

function Write-Section {
    param([string]$Title)

    Write-Host ''
    Write-Host "== $Title ==" -ForegroundColor Cyan
}

function Add-VerificationResult {
    param(
        [string]$Name,
        [bool]$Passed,
        [string]$Detail
    )

    $result = [pscustomobject]@{
        Name = $Name
        Passed = $Passed
        Detail = $Detail
    }
    [void]$script:Results.Add($result)

    if ($Passed) {
        Write-Host ('[PASS] {0}: {1}' -f $Name, $Detail) -ForegroundColor Green
    } else {
        Write-Host ('[FAIL] {0}: {1}' -f $Name, $Detail) -ForegroundColor Red
    }
}

function Get-NormalizedPathEntry {
    param(
        [AllowEmptyString()]
        [string]$Path
    )

    $value = ([string]$Path).Trim()
    $quoteCharacter = [string][char]34
    $value = $value.Trim([char[]]$quoteCharacter)
    if (-not $value) {
        return ''
    }

    if ($value.Length -gt 3) {
        $value = $value.TrimEnd([char[]]@('\', '/'))
    }

    return $value
}

function Get-UniquePathEntries {
    param([string[]]$PathValues)

    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $result = New-Object System.Collections.Generic.List[string]

    foreach ($pathValue in @($PathValues)) {
        foreach ($entry in ([string]$pathValue -split ';')) {
            $normalizedEntry = Get-NormalizedPathEntry -Path $entry
            if ($normalizedEntry -and $seen.Add($normalizedEntry)) {
                [void]$result.Add($normalizedEntry)
            }
        }
    }

    return $result.ToArray()
}

function Test-PersistentPathContains {
    param([string]$Directory)

    if (-not $Directory) {
        return $false
    }

    $target = Get-NormalizedPathEntry -Path $Directory
    $persistentPath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $persistentPath = @($persistentPath, [Environment]::GetEnvironmentVariable('Path', 'User')) -join ';'

    foreach ($entry in ($persistentPath -split ';')) {
        $candidate = Get-NormalizedPathEntry -Path $entry
        if ($candidate -and [string]::Equals($candidate, $target, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    return $false
}

function Test-StoreStub {
    param([string]$Path)

    if (-not $Path) {
        return $true
    }

    return ($Path -like '*\Microsoft\WindowsApps\*' -or $Path -like '*\WindowsApps\*')
}

function Get-ApplicationPath {
    param([string[]]$Names)

    foreach ($name in $Names) {
        $commands = @(Get-Command -Name $name -CommandType Application -ErrorAction SilentlyContinue)
        foreach ($command in $commands) {
            if ($command.Source -and -not (Test-StoreStub -Path $command.Source)) {
                return $command.Source
            }
        }
    }

    return $null
}

function Invoke-CapturedProcess {
    param(
        [string]$FilePath,
        [string[]]$Arguments
    )

    $previousErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = @(& $FilePath @Arguments 2>&1)
        $exitCode = $LASTEXITCODE
        $text = ($output | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
        return [pscustomobject]@{
            ExitCode = $exitCode
            Output = $text.Trim()
        }
    } catch {
        return [pscustomobject]@{
            ExitCode = -1
            Output = $_.Exception.Message
        }
    } finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
}

function Get-NormalizedCommandName {
    param([string]$CommandName)

    if (-not $CommandName) {
        return ''
    }

    return [System.IO.Path]::GetFileNameWithoutExtension($CommandName)
}

function Test-UvToolRegistered {
    param(
        [string]$ToolListOutput,
        [string]$CommandName
    )

    $expectedName = Get-NormalizedCommandName -CommandName $CommandName
    foreach ($line in ($ToolListOutput -split '\r?\n')) {
        $trimmedLine = $line.Trim()
        if (-not $trimmedLine) {
            continue
        }

        if ($trimmedLine -match '^-\s+(?<command>[^\s]+)') {
            $actualName = Get-NormalizedCommandName -CommandName $matches['command']
            if ([string]::Equals($actualName, $expectedName, [System.StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
            continue
        }

        if ($trimmedLine -match '^[A-Za-z]:\\') {
            continue
        }

        $headerName = Get-NormalizedCommandName -CommandName (($trimmedLine -split '\s+', 2)[0])
        if ([string]::Equals($headerName, $expectedName, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    return $false
}

function Test-CommandBelongsToDirectory {
    param(
        [string]$CommandPath,
        [string]$Directory
    )

    if (-not $CommandPath -or -not $Directory) {
        return $false
    }

    $commandDirectory = Get-NormalizedPathEntry -Path (Split-Path -Parent $CommandPath)
    $targetDirectory = Get-NormalizedPathEntry -Path $Directory
    return [string]::Equals($commandDirectory, $targetDirectory, [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-UvToolListResult {
    param([string]$UvPath)

    $cacheDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ('installclaw-verify-' + [guid]::NewGuid().ToString('N'))
    $previousUvCacheDirectory = $env:UV_CACHE_DIR

    try {
        [void](New-Item -ItemType Directory -Path $cacheDirectory -Force -ErrorAction Stop)
        $env:UV_CACHE_DIR = $cacheDirectory
        return Invoke-CapturedProcess -FilePath $UvPath -Arguments @('tool', 'list', '--show-paths')
    } catch {
        return [pscustomobject]@{
            ExitCode = -1
            Output = $_.Exception.Message
        }
    } finally {
        $env:UV_CACHE_DIR = $previousUvCacheDirectory
        Remove-Item -LiteralPath $cacheDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Resolve-PythonExecutable {
    foreach ($name in @('python', 'py')) {
        $candidate = Get-ApplicationPath -Names @($name)
        if (-not $candidate) {
            continue
        }

        $probe = Invoke-CapturedProcess -FilePath $candidate -Arguments @('-c', 'import sys; print(sys.executable)')
        if ($probe.ExitCode -ne 0 -or -not $probe.Output) {
            continue
        }

        $realPath = ($probe.Output -split '\r?\n')[0].Trim()
        if ($realPath -and (Test-Path -LiteralPath $realPath -PathType Leaf) -and -not (Test-StoreStub -Path $realPath)) {
            return $realPath
        }
    }

    return $null
}

Write-Host 'InstallClaw setup verification (Windows local installation only)' -ForegroundColor White
Write-Host 'Remote configuration and remote setup scripts are intentionally not checked.'

$machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$freshPathEntries = @(Get-UniquePathEntries -PathValues @($machinePath, $userPath))
if ($freshPathEntries.Count -gt 0) {
    $env:Path = $freshPathEntries -join ';'
}

try {
    if ($env:OS -ne 'Windows_NT') {
        Add-VerificationResult -Name 'Windows platform' -Passed $false -Detail 'setup.ps1 targets Windows only.'
    } else {
        Add-VerificationResult -Name 'Windows platform' -Passed $true -Detail 'Windows detected.'
    }

    Write-Section 'uv'
    $script:UvPath = Get-ApplicationPath -Names @('uv')
    if (-not $script:UvPath) {
        Add-VerificationResult -Name 'uv command' -Passed $false -Detail 'uv was not found from the persistent Machine/User PATH.'
    } else {
        $uvProbe = Invoke-CapturedProcess -FilePath $script:UvPath -Arguments @('--version')
        if ($uvProbe.ExitCode -eq 0 -and $uvProbe.Output) {
            Add-VerificationResult -Name 'uv command' -Passed $true -Detail ('{0} ({1})' -f $uvProbe.Output, $script:UvPath)
        } else {
            Add-VerificationResult -Name 'uv command' -Passed $false -Detail ('uv exists at {0}, but --version failed: {1}' -f $script:UvPath, $uvProbe.Output)
        }

        $uvDirectory = Split-Path -Parent $script:UvPath
        Add-VerificationResult -Name 'uv PATH persistence' -Passed (Test-PersistentPathContains -Directory $uvDirectory) -Detail ('Expected {0} in the persistent Machine/User PATH.' -f $uvDirectory)
    }

    Write-Section 'Python'
    $script:PythonPath = Resolve-PythonExecutable
    if (-not $script:PythonPath) {
        Add-VerificationResult -Name 'Python command' -Passed $false -Detail 'No usable non-Windows-Store python or py launcher was found from the persistent PATH.'
    } else {
        $pythonVersionProbe = Invoke-CapturedProcess -FilePath $script:PythonPath -Arguments @('-c', 'import sys; print(*sys.version_info[:3], sep=chr(46))')
        $minimumPythonProbe = Invoke-CapturedProcess -FilePath $script:PythonPath -Arguments @('-c', 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)')
        if ($minimumPythonProbe.ExitCode -eq 0) {
            Add-VerificationResult -Name 'Python >= 3.10' -Passed $true -Detail ('Python {0} ({1})' -f $pythonVersionProbe.Output, $script:PythonPath)
        } else {
            Add-VerificationResult -Name 'Python >= 3.10' -Passed $false -Detail ('Python at {0} does not satisfy the setup minimum version. Probe: {1}' -f $script:PythonPath, $pythonVersionProbe.Output)
        }
    }

    Write-Section 'Python packages'
    foreach ($package in $requiredPythonPackages) {
        $name = $package.Name
        $minimumVersion = $package.MinimumVersion

        if (-not $script:PythonPath) {
            Add-VerificationResult -Name "Python package $name" -Passed $false -Detail 'Python is unavailable.'
            continue
        }

        $pythonCode = "import importlib.metadata as m; print(m.version('$name'))"
        $probe = Invoke-CapturedProcess -FilePath $script:PythonPath -Arguments @('-c', $pythonCode)
        if ($probe.ExitCode -ne 0 -or -not $probe.Output) {
            Add-VerificationResult -Name "Python package $name" -Passed $false -Detail "Not installed in $script:PythonPath."
            continue
        }

        $installedVersionText = ($probe.Output -split '\r?\n')[0].Trim()
        $installedVersion = $null
        if (-not [version]::TryParse($installedVersionText, [ref]$installedVersion)) {
            Add-VerificationResult -Name "Python package $name" -Passed $false -Detail "Installed version '$installedVersionText' could not be parsed."
            continue
        }

        $minimum = [version]$minimumVersion
        if ($installedVersion -ge $minimum) {
            Add-VerificationResult -Name "Python package $name" -Passed $true -Detail ('{0} >= {1}' -f $installedVersionText, $minimumVersion)
        } else {
            Add-VerificationResult -Name "Python package $name" -Passed $false -Detail ('{0} is installed, but setup requires >= {1}.' -f $installedVersionText, $minimumVersion)
        }
    }

    Write-Section 'uv tools'
    $toolListResult = $null
    if (-not $script:UvPath) {
        Add-VerificationResult -Name 'uv tool registry' -Passed $false -Detail 'uv is unavailable.'
    } else {
        $toolListResult = Get-UvToolListResult -UvPath $script:UvPath
        if ($toolListResult.ExitCode -eq 0) {
            Add-VerificationResult -Name 'uv tool registry' -Passed $true -Detail 'uv tool list completed successfully.'
        } else {
            Add-VerificationResult -Name 'uv tool registry' -Passed $false -Detail $toolListResult.Output
        }

        $toolBinProbe = Invoke-CapturedProcess -FilePath $script:UvPath -Arguments @('tool', 'dir', '--bin')
        if ($toolBinProbe.ExitCode -eq 0 -and $toolBinProbe.Output) {
            $script:UvToolBinDirectory = ($toolBinProbe.Output -split '\r?\n')[0].Trim()
            Add-VerificationResult -Name 'uv tool bin' -Passed (Test-Path -LiteralPath $script:UvToolBinDirectory -PathType Container) -Detail $script:UvToolBinDirectory
            Add-VerificationResult -Name 'uv tool bin PATH persistence' -Passed (Test-PersistentPathContains -Directory $script:UvToolBinDirectory) -Detail ('Expected {0} in the persistent Machine/User PATH.' -f $script:UvToolBinDirectory)
        } else {
            Add-VerificationResult -Name 'uv tool bin' -Passed $false -Detail ('uv tool dir --bin failed: {0}' -f $toolBinProbe.Output)
            Add-VerificationResult -Name 'uv tool bin PATH persistence' -Passed $false -Detail 'The uv tool bin directory could not be determined.'
        }
    }

    foreach ($toolName in $requiredUvTools) {
        if (-not $script:UvPath -or -not $toolListResult -or $toolListResult.ExitCode -ne 0) {
            Add-VerificationResult -Name "uv tool $toolName" -Passed $false -Detail 'The uv tool registry could not be read.'
            continue
        }

        $registered = Test-UvToolRegistered -ToolListOutput $toolListResult.Output -CommandName $toolName
        if (-not $registered) {
            Add-VerificationResult -Name "uv tool $toolName" -Passed $false -Detail 'Not registered in uv tool list.'
            continue
        }

        $toolCommand = Get-ApplicationPath -Names @($toolName)
        if (-not $toolCommand) {
            Add-VerificationResult -Name "uv tool $toolName" -Passed $false -Detail 'Registered with uv, but the command is not resolvable from the persistent PATH.'
            continue
        }

        if (Test-CommandBelongsToDirectory -CommandPath $toolCommand -Directory $script:UvToolBinDirectory) {
            Add-VerificationResult -Name "uv tool $toolName" -Passed $true -Detail $toolCommand
        } else {
            Add-VerificationResult -Name "uv tool $toolName" -Passed $false -Detail ('Resolves to {0}, outside the uv tool bin directory {1}.' -f $toolCommand, $script:UvToolBinDirectory)
        }
    }
} finally {
    $env:Path = $script:OriginalProcessPath
}

$passedCount = @($script:Results | Where-Object { $_.Passed }).Count
$failedCount = @($script:Results | Where-Object { -not $_.Passed }).Count

Write-Host ''
Write-Host ('Verification summary: {0} passed, {1} failed.' -f $passedCount, $failedCount) -ForegroundColor ($(if ($failedCount -eq 0) { 'Green' } else { 'Red' }))

if ($PassThru) {
    $script:Results | ForEach-Object { $_ }
}

if ($failedCount -gt 0) {
    exit 1
}

exit 0
