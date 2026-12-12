param(
    [ValidateSet('repository-default', 'self-contained', 'framework-dependent', 'both')]
    [string]$DeploymentMode = 'repository-default',
    [string]$SourceRoot = (Get-Location).Path,
    [string]$OutputDirectory = 'artifacts/packages',
    [string]$SettingsPath = (Join-Path $PSScriptRoot '../release-settings.psd1'),
    [Parameter(Mandatory)][string]$ReleaseTag,
    [Parameter(Mandatory)][string]$Version,
    [ValidateSet('nightly', 'stable')][string]$Channel = 'nightly',
    [string]$SourceCommit = $env:RELEASE_COMMIT
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-PublishHeaders([string]$Path) {
    $stream = [System.IO.File]::OpenRead($Path)
    try { [System.Reflection.PortableExecutable.PEHeaders]::new($stream) }
    finally { $stream.Dispose() }
}

$settings = Import-PowerShellDataFile -LiteralPath $SettingsPath
if ($DeploymentMode -eq 'repository-default') { $DeploymentMode = $settings.DeploymentMode }
if ($DeploymentMode -notin @('self-contained', 'framework-dependent', 'both')) {
    throw 'Invalid DeploymentMode in release-settings.psd1.'
}
$runtimes = @($settings.RuntimeIdentifiers)
if ($runtimes.Count -ne @($runtimes | Select-Object -Unique).Count) { throw 'Duplicate runtime identifiers.' }
foreach ($runtime in $runtimes) {
    if ($runtime -notin @('win-x86', 'win-x64', 'win-arm64')) { throw "Unsupported WinForms runtime: $runtime" }
}
if ($settings.IncludePortable -isnot [bool]) { throw 'IncludePortable must be a Boolean.' }
if (!$runtimes.Count -and !$settings.IncludePortable) { throw 'At least one package must be enabled.' }
if ($ReleaseTag -notmatch '^v[0-9]+\.[0-9]+\.[0-9]+(-nightly)?$') { throw 'Invalid release tag.' }

$sourcePath = (Resolve-Path -LiteralPath $SourceRoot).Path
$appVersion = & (Join-Path $PSScriptRoot 'get-release-version.ps1') -SourceRoot $sourcePath
$expectedTag = if ($Channel -eq 'nightly') { "v$appVersion-nightly" } else { "v$appVersion" }
if ($ReleaseTag -ne $expectedTag) { throw 'ReleaseTag must match the source AppVersion and channel.' }
if (($Version -replace '[-+].*$', '') -ne $appVersion -or
    ($Channel -eq 'stable' -and $Version -ne $appVersion) -or
    ($Channel -eq 'nightly' -and $Version -notmatch ('^' + [regex]::Escape($appVersion) + '-nightly\.[0-9]+\.[0-9]+$'))) {
    throw 'Version must match AppVersion (stable) or AppVersion-nightly.RUN.ATTEMPT (nightly).'
}
if (!$SourceCommit) {
    $SourceCommit = git -C $sourcePath rev-parse HEAD
    if ($LASTEXITCODE -ne 0) { throw 'Cannot determine the source commit.' }
}
if ($SourceCommit -notmatch '^[0-9a-fA-F]{40}$') { throw 'SourceCommit must be a full Git commit SHA.' }
$outputPath = [System.IO.Path]::GetFullPath($OutputDirectory)
New-Item -ItemType Directory -Path $outputPath -Force | Out-Null
$scratchRoot = Join-Path $outputPath ('publish-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $scratchRoot | Out-Null
$modes = if ($DeploymentMode -eq 'both') { @('self-contained', 'framework-dependent') } else { @($DeploymentMode) }
$packages = @(
    foreach ($mode in $modes) {
        foreach ($runtime in $runtimes) { @{ Runtime = $runtime; Mode = $mode } }
    }
    # win-portable is a stable ZIP label, not a .NET RID. Add it once, even in 'both' mode.
    if ($settings.IncludePortable) { @{ Runtime = 'win-portable'; Mode = 'framework-dependent' } }
)
$checksumLines = @()
$tableRows = @()
$portableNote = ''

foreach ($package in $packages) {
    $runtime = $package.Runtime
    $mode = $package.Mode
    $portable = $runtime -eq 'win-portable'
    $selfContained = $mode -eq 'self-contained'
    $archiveName = "AuthenticatorDesk-$ReleaseTag-$runtime-$mode.zip"
    $packageDirectoryName = 'AuthenticatorDesk'
    $publishDirectory = Join-Path (Join-Path $scratchRoot "$runtime-$mode") $packageDirectoryName
    # Each combination has a fresh output directory; never mix runtimes or deployment modes.
    # Like Visual Studio's portable publish, no-RID output keeps AnyCPU DLLs
    # and includes an EXE for the build SDK's platform and architecture.
    $arguments = @(
        'publish', (Join-Path $sourcePath 'AuthenticatorDesk.NET/AuthenticatorDesk.NET.csproj'),
        '-c', 'Release', '--self-contained', $selfContained.ToString().ToLowerInvariant(),
        '-o', $publishDirectory, "-p:Version=$Version", '-p:ContinuousIntegrationBuild=true',
        '-p:PublishTrimmed=false', '-p:PublishSingleFile=false', '-p:PublishReadyToRun=false',
        '-p:DebugType=None', '-p:DebugSymbols=false', '-p:UseAppHost=true'
    )
    if ($portable) {
        $arguments += @('-p:RuntimeIdentifier=', '-p:PlatformTarget=AnyCPU')
    } else {
        $arguments += @('-r', $runtime)
    }
    & dotnet @arguments
    if ($LASTEXITCODE -ne 0) { throw "Publishing $runtime / $mode failed: $LASTEXITCODE" }

    $requiredFiles = @(
        'AuthenticatorDesk.exe', 'AuthenticatorDesk.dll', 'AuthenticatorDesk.deps.json', 'AuthenticatorDesk.runtimeconfig.json',
        'AntdUI.dll', 'QRCoder.dll', 'zxing.dll', 'ZXing.Windows.Compatibility.dll',
        'Languages/en.json', 'Languages/zh-Hans.json', 'Languages/zh-Hant.json',
        'Languages/de.json', 'Languages/es.json', 'Languages/fr.json', 'Languages/ja.json',
        'Languages/ko.json', 'Languages/pt-BR.json', 'Languages/ru.json',
        'Languages/language-pack.schema.json', 'Languages/README.md', 'Languages/README.zh-CN.md',
        'LICENSE.txt', 'THIRD-PARTY-NOTICES.md', 'WINAUTH-ATTRIBUTION.md', 'WINAUTH-ATTRIBUTION.zh-CN.md',
        'THIRD-PARTY-LICENSES/Apache-2.0.txt', 'THIRD-PARTY-LICENSES/Microsoft-Public-License.txt'
    )
    if ($selfContained) { $requiredFiles += @('coreclr.dll', 'hostfxr.dll', 'System.Windows.Forms.dll') }
    foreach ($file in $requiredFiles) {
        if (!(Test-Path -LiteralPath (Join-Path $publishDirectory $file) -PathType Leaf)) { throw "Missing $runtime/$mode file: $file" }
    }
    if ($selfContained) {
        foreach ($pack in @('microsoft.netcore.app.runtime', 'microsoft.windowsdesktop.app.runtime')) {
            $legalDirectories = @(Get-ChildItem -LiteralPath (Join-Path $publishDirectory 'THIRD-PARTY-LICENSES/dotnet-runtime') -Directory |
                Where-Object { $_.Name -like "$pack.$runtime-*" })
            if ($legalDirectories.Count -ne 1) { throw "Missing or ambiguous runtime legal files for $pack.$runtime" }
            $legalPath = $legalDirectories[0].FullName
            # The Windows Desktop runtime pack ships LICENSE only; the core runtime also ships notices.
            if ((!(Test-Path -LiteralPath (Join-Path $legalPath 'LICENSE.TXT')) -and
                 !(Test-Path -LiteralPath (Join-Path $legalPath 'LICENSE'))) -or
                ($pack -eq 'microsoft.netcore.app.runtime' -and
                 !(Test-Path -LiteralPath (Join-Path $legalPath 'THIRD-PARTY-NOTICES.TXT')))) {
                throw "Incomplete runtime legal files for $pack.$runtime"
            }
        }
    }
    if (!$selfContained -and (Test-Path -LiteralPath (Join-Path $publishDirectory 'coreclr.dll'))) {
        throw 'A framework-dependent package unexpectedly contains the runtime.'
    }
    # Read the actual apphost: the portable EXE can differ from the machine running PowerShell.
    $exe = Get-PublishHeaders (Join-Path $publishDirectory 'AuthenticatorDesk.exe')
    $arch = switch ($exe.CoffHeader.Machine) {
        'Amd64' { 'x64' }
        'Arm64' { 'ARM64' }
        'I386'  { 'x86' }
        default { throw "Unsupported Windows apphost: $($exe.CoffHeader.Machine)" }
    }
    if (!$portable -and $runtime -ne "win-$arch") { throw "Expected $runtime but got a $arch EXE." }
    $target = "Windows $arch"
    $requirement = if ($selfContained) { 'Included / 已内置' } else { 'Required / 需预装' }
    if ($portable) {
        $dll = Get-PublishHeaders (Join-Path $publishDirectory 'AuthenticatorDesk.dll')
        $flags = $dll.CorHeader.Flags
        if ($dll.CoffHeader.Machine -ne 'I386' -or
            !$flags.HasFlag([System.Reflection.PortableExecutable.CorFlags]::ILOnly) -or
            $flags.HasFlag([System.Reflection.PortableExecutable.CorFlags]::Requires32Bit)) {
            throw 'Windows Portable requires an AnyCPU main DLL.'
        }
        $target = "Windows Portable (AnyCPU DLL / $arch EXE)"
        $portableNote = @"
Windows Portable: the $arch EXE needs the $arch Desktop Runtime. The AnyCPU DLL still requires Windows Forms.
Windows 可移植版：$arch EXE 需预装 $arch 桌面运行时。仅主 DLL 是 AnyCPU，不支持 Linux 或 macOS。
For another Windows architecture, use Start-AuthenticatorDesk.cmd or dotnet AuthenticatorDesk.dll with the matching .NET 10 Desktop Runtime.
在其他 Windows 架构上，请用对应架构的 .NET 10 桌面运行时，通过 Start-AuthenticatorDesk.cmd 或 dotnet AuthenticatorDesk.dll 启动。
"@
        # Alternative for running the AnyCPU DLL with the desired dotnet architecture on PATH.
        $launcher = @'
@echo off
dotnet "%~dp0AuthenticatorDesk.dll"
if errorlevel 1 pause
'@
        [System.IO.File]::WriteAllText((Join-Path $publishDirectory 'Start-AuthenticatorDesk.cmd'), ($launcher -replace '\r?\n', "`r`n") + "`r`n", [System.Text.Encoding]::ASCII)
    }
    @"
$ReleaseTag — $target — $mode

Windows only / 仅支持 Windows。Extract every file / 请完整解压全部文件。
Open the extracted $packageDirectoryName folder to start the application.
解压后进入 $packageDirectoryName 文件夹启动程序。
Start / 启动: AuthenticatorDesk.exe
.NET 10 Windows Desktop Runtime: $requirement
$(if ($portable) { $portableNote })
Application version / 程序版本: $appVersion
Build version / 构建版本: $Version
Source commit / 源码提交: $SourceCommit
Source / 对应源码: https://github.com/1609676823/AuthenticatorDesk.NET/tree/$SourceCommit

Use a Windows version supported by .NET 10. / 请使用 .NET 10 支持的 Windows 版本。
All ZIPs are folder deployments and are unsigned. Keep Languages and all license/attribution files.
所有 ZIP 都是文件夹部署，未进行代码签名。请保留 Languages 及全部许可证与归属声明。
Back up your vault and preserve your selected data directory and AuthenticatorDesk.paths.json when upgrading.
升级前请备份保险库，保留所选数据目录和 AuthenticatorDesk.paths.json 路径配置。
"@ | Set-Content -LiteralPath (Join-Path $publishDirectory 'PACKAGE-README.txt') -Encoding utf8NoBOM

    $archivePath = Join-Path $outputPath $archiveName
    # Every archive extracts to AuthenticatorDesk; the parent staging directories keep targets isolated.
    Compress-Archive -LiteralPath $publishDirectory -DestinationPath $archivePath -CompressionLevel Optimal -Force
    $hash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToLowerInvariant()
    $checksumLines += "$hash  $archiveName"
    $tableRows += "| $archiveName | $target | $requirement |"
}

# This file is the authoritative asset list; publish-release.sh uploads only the verified entries.
# Explicit LF keeps sha256sum on the Linux publishing runner compatible with Windows packaging.
Set-Content -LiteralPath (Join-Path $outputPath 'SHA256SUMS.txt') -Value (($checksumLines -join "`n") + "`n") -Encoding utf8NoBOM -NoNewline
$builtAt = [DateTimeOffset]::UtcNow.ToString('u')
$buildLink = if ($env:GITHUB_RUN_ID) { "https://github.com/$env:GITHUB_REPOSITORY/actions/runs/$env:GITHUB_RUN_ID" } else { 'Local build / 本地构建' }
@"
$ReleaseTag ($Channel)

- Application version / 程序版本: $appVersion
- Build version / 构建版本: $Version
- Built at / 构建时间: $builtAt
- Source commit / 源码提交: $SourceCommit
- Build / 构建记录: $buildLink
- Deployment mode / 部署模式: $DeploymentMode
- Corresponding source / 对应源码: https://github.com/1609676823/AuthenticatorDesk.NET/tree/$SourceCommit
- Source ZIP / 源码压缩包: https://github.com/1609676823/AuthenticatorDesk.NET/archive/$SourceCommit.zip
- Signing / 签名状态: Unsigned / 未进行代码签名

Windows only. Self-contained ZIPs include .NET. Framework-dependent ZIPs require a matching .NET 10 Windows Desktop Runtime.
仅支持 Windows。自包含版（self-contained）自带 .NET；轻量版（framework-dependent）需预装对应架构的 .NET 10 桌面运行时。

| Package / 下载包 | Target / 目标 | .NET 10 Windows Desktop Runtime |
| --- | --- | --- |
$($tableRows -join "`n")

Extract the entire ZIP and run AuthenticatorDesk/AuthenticatorDesk.exe. Keep Languages and all license/attribution files.
请完整解压，运行 AuthenticatorDesk/AuthenticatorDesk.exe。请保留 Languages 及全部许可证和归属声明。

$portableNote

Back up your vault and preserve your selected data directory and AuthenticatorDesk.paths.json when upgrading.
升级前请备份保险库，保留所选数据目录和 AuthenticatorDesk.paths.json 路径配置。
SHA256SUMS.txt verifies all packages. Normal runs preserve published stable assets; manual force publication replaces assets, build notes, and the source tag.
SHA256SUMS.txt 可校验全部安装包；普通任务保留已发布的正式版，手动强制发布会更新附件、构建说明及源码标签。
"@ | Set-Content -LiteralPath (Join-Path $outputPath 'release-notes.md') -Encoding utf8NoBOM
Write-Output "PACKAGES_OK: $($packages.Count) packages in $outputPath"
