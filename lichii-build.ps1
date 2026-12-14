# SPDX-FileCopyrightText: Copyright 2026 Lichii contributors
# SPDX-License-Identifier: GPL-3.0-or-later
#
# 本地编译脚本：用 clang-cl + Ninja 编译 Lichii（Windows）。
# 和 CI 的 Windows 配置保持一致，方便本地验证改动。
#
# 用法：
#   .\lichii-build.ps1                 # Release 编译 + 打包
#   .\lichii-build.ps1 -CheckEnv       # 只检查依赖，不编译
#   .\lichii-build.ps1 -Clean          # 清掉 build 目录后重新配置
#   .\lichii-build.ps1 -Config Debug   # Debug 编译（无 LTO）
#   .\lichii-build.ps1 -NoPackage      # 只编译，不做 windeployqt / 压缩
#   .\lichii-build.ps1 -Jobs 12        # 指定并行任务数
#   .\lichii-build.ps1 -QtDir C:\Qt\6.8.3\msvc2022_64 -LlvmDir "C:\Program Files\LLVM"
#
# 也可以用 lichii-build.cmd 调用（会自动 pause 出错信息）。

[CmdletBinding()]
param(
    [string]$Repo = '',
    [ValidateSet('Release', 'RelWithDebInfo', 'Debug')][string]$Config = 'Release',
    [string]$BuildDir,
    [string]$QtDir,
    [string]$LlvmDir,
    [int]$Jobs = 0,
    [string]$Targets = 'lichii,lichii-cmd,lichii-updater',
    [string]$BuildTag,
    [switch]$Clean,
    [switch]$NoPackage,
    [switch]$NoCache,
    [switch]$NoTranslation,
    [switch]$CheckEnv,
    [switch]$ConfigureOnly
)

$ErrorActionPreference = 'Stop'
$StartTime = Get-Date

# PowerShell 5.1 在 param 默认值里还没有 $PSScriptRoot，放到这里解析。
# 脚本放在仓库根目录；放在子目录里也认上一级。
$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $Repo) {
    if (Test-Path -LiteralPath (Join-Path $ScriptRoot 'CMakeLists.txt')) {
        $Repo = $ScriptRoot
    } elseif (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $ScriptRoot) 'CMakeLists.txt')) {
        $Repo = Split-Path -Parent $ScriptRoot
    } else {
        $Repo = $ScriptRoot
    }
}

# ---------------------------------------------------------------- 输出工具

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host ('=== ' + $Text + ' ' + ('=' * [Math]::Max(0, 68 - $Text.Length))) -ForegroundColor Cyan
}

function Write-Ok([string]$Text) { Write-Host ('  [OK]   ' + $Text) -ForegroundColor Green }
function Write-Warn2([string]$Text) { Write-Host ('  [WARN] ' + $Text) -ForegroundColor Yellow }
function Write-Err2([string]$Text) { Write-Host ('  [ERR]  ' + $Text) -ForegroundColor Red }

# 运行外部命令，并把它的输出写进 PowerShell 流，这样 Start-Transcript 才会记下来
# （PowerShell 5.1 的 transcript 不记录子进程直接写到控制台的输出）。
function Invoke-Logged([string]$File, [string[]]$Arguments, [string]$Label) {
    Write-Host ('  ' + $File + ' ' + ($Arguments -join ' ')) -ForegroundColor DarkGray
    # 子进程写到 stderr 的普通警告（例如 CMake 的 deprecated 提示）在
    # $ErrorActionPreference = 'Stop' 下会被当成终止错误，这里临时放宽。
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $File @Arguments 2>&1 | ForEach-Object { Write-Host $_ }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    if ($code -ne 0) {
        Write-Err2 ('{0} 失败（退出码 {1}）' -f $Label, $code)
        $script:LastCommandExit = $code
    }
    return $code
}

function Find-Exe([string]$Name, [string[]]$Candidates) {
    foreach ($c in $Candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return (Resolve-Path -LiteralPath $c).Path }
    }
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

# ---------------------------------------------------------------- 仓库检查

Write-Step 'Lichii 本地编译'

if (-not (Test-Path -LiteralPath (Join-Path $Repo 'CMakeLists.txt'))) {
    Write-Err2 "找不到仓库：$Repo（应包含 CMakeLists.txt）"
    Write-Host '  用 -Repo <路径> 指定 Lichii 仓库位置。'
    exit 2
}
$Repo = (Resolve-Path -LiteralPath $Repo).Path
Write-Ok "仓库：$Repo"

if (-not $BuildDir) {
    $BuildDir = Join-Path $Repo ('build\' + $Config.ToLowerInvariant())
}
$BinDir = Join-Path $BuildDir 'bin'
$DistDir = Join-Path $Repo 'build\dist'
$LogDir = Join-Path $Repo 'build\logs'
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$LogFile = Join-Path $LogDir ('build-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $Config.ToLowerInvariant() + '.log')
Start-Transcript -Path $LogFile -Force | Out-Null
Write-Ok "日志：$LogFile"

# 退出时统一收尾
function Finish([int]$Code, [string]$Message) {
    if ($Code -eq 0) {
        Write-Host ''
        Write-Host "完成：$Message" -ForegroundColor Green
    } else {
        Write-Host ''
        Write-Host "失败：$Message" -ForegroundColor Red
        Write-Host "日志：$LogFile"
    }
    $elapsed = (Get-Date) - $StartTime
    Write-Host ('耗时：{0:hh\:mm\:ss}' -f $elapsed)
    # 先打印结果再结束 transcript，否则失败原因不会写进日志。
    try { Stop-Transcript | Out-Null } catch {}
    [Environment]::Exit($Code)
}

# ---------------------------------------------------------------- MSVC 环境

Write-Step '加载 MSVC / Windows SDK 环境'
$loadMsvc = Join-Path $Repo 'tools\windows\load-msvc-env.ps1'
if (Test-Path -LiteralPath $loadMsvc) {
    try {
        & $loadMsvc
        Write-Ok '已通过 tools\windows\load-msvc-env.ps1 加载'
    } catch {
        Write-Warn2 "load-msvc-env.ps1 失败：$($_.Exception.Message)"
    }
} else {
    Write-Warn2 '仓库里没有 load-msvc-env.ps1，跳过（clang-cl 可能仍可用）'
}

# ---------------------------------------------------------------- 依赖查找

Write-Step '检查编译依赖'

$cmake = Find-Exe 'cmake' @(
    (Join-Path ${env:ProgramFiles} 'CMake\bin\cmake.exe'),
    (Join-Path ${env:ProgramFiles(x86)} 'CMake\bin\cmake.exe')
)
if (-not $cmake) { Write-Err2 '找不到 cmake（需要 3.31 或更新）'; Finish 3 '缺少 cmake' }
$cmakeVersion = (& $cmake --version | Select-Object -First 1)
Write-Ok "cmake：$cmakeVersion"

$ninja = Find-Exe 'ninja' @(
    (Join-Path ${env:ProgramFiles} 'CMake\bin\ninja.exe'),
    (Join-Path $Repo 'externals\ninja\ninja.exe')
)
if (-not $ninja) { Write-Err2 '找不到 ninja'; Finish 3 '缺少 ninja' }
Write-Ok "ninja：$ninja"

# clang-cl：参数 > 环境变量 > PATH > 常见安装位置
$llvmCandidates = @()
if ($LlvmDir) { $llvmCandidates += (Join-Path $LlvmDir 'bin\clang-cl.exe') }
if ($env:LLVM_ROOT) { $llvmCandidates += (Join-Path $env:LLVM_ROOT 'bin\clang-cl.exe') }
$llvmCandidates += (Join-Path ${env:ProgramFiles} 'LLVM\bin\clang-cl.exe')
$llvmCandidates += (Join-Path $Repo 'externals\llvm\bin\clang-cl.exe')
$clangCl = Find-Exe 'clang-cl' $llvmCandidates
if (-not $clangCl) { Write-Err2 '找不到 clang-cl（LLVM）'; Finish 3 '缺少 clang-cl' }
$llvmBin = Split-Path -Parent $clangCl
$lldLink = Join-Path $llvmBin 'lld-link.exe'
$llvmLib = Join-Path $llvmBin 'llvm-lib.exe'
if (-not (Test-Path -LiteralPath $lldLink)) { $lldLink = Find-Exe 'lld-link' @() }
if (-not (Test-Path -LiteralPath $llvmLib)) { $llvmLib = Find-Exe 'llvm-lib' @() }
$clangVersion = (& $clangCl --version | Select-Object -First 1)
Write-Ok "clang-cl：$clangVersion"
if ($lldLink) { Write-Ok "lld-link：$lldLink" } else { Write-Warn2 '没找到 lld-link，链接可能退回 MSVC link.exe' }
if ($llvmLib) { Write-Ok "llvm-lib：$llvmLib" } else { Write-Warn2 '没找到 llvm-lib' }

# Qt（clang-cl 用 MSVC ABI，所以要 msvc2022_64 的 Qt）
$qtCandidates = @()
if ($QtDir) { $qtCandidates += $QtDir }
if ($env:QTDIR) { $qtCandidates += $env:QTDIR }
$qtRoot = 'C:\Qt'
if (Test-Path -LiteralPath $qtRoot) {
    $qtCandidates += Get-ChildItem -LiteralPath $qtRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^6\.\d+' } |
        Sort-Object Name -Descending |
        ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Directory -ErrorAction SilentlyContinue } |
        Where-Object { $_.Name -match '^msvc\d+_64$' } |
        Sort-Object FullName -Descending |
        Select-Object -ExpandProperty FullName
}
$qtPath = $null
foreach ($c in $qtCandidates) {
    if ((Test-Path -LiteralPath (Join-Path $c 'bin\windeployqt.exe')) -and
        (Test-Path -LiteralPath (Join-Path $c 'lib\cmake\Qt6'))) {
        $qtPath = (Resolve-Path -LiteralPath $c).Path
        break
    }
}
$qtHasLinguist = $false
if ($qtPath) {
    $qtHasLinguist = Test-Path -LiteralPath (Join-Path $qtPath 'lib\cmake\Qt6LinguistTools\Qt6LinguistToolsConfig.cmake')
}
if ($qtPath) {
    Write-Ok "Qt：$qtPath"
    if ($qtHasLinguist) {
        Write-Ok 'Qt Linguist Tools：已安装（可以编译中文翻译）'
    } elseif (-not $NoTranslation) {
        Write-Err2 'Qt 缺少 Linguist Tools（Qt6LinguistTools），无法编译翻译文件'
        Write-Host '  解决办法（任选其一）：' -ForegroundColor Yellow
        Write-Host '   1) 打开 Qt Maintenance Tool → 勾选 Qt 6.11.3 → Additional Libraries → Qt Linguist Tools → 安装后重试'
        Write-Host '   2) 或用 aqt：python -m aqt install-qt windows desktop 6.11.3 win64_msvc2022_64 -m qttools'
        Write-Host '   3) 只想编译不考虑中文界面：加 -NoTranslation 参数'
        Finish 3 '缺少 Qt Linguist Tools'
    } else {
        Write-Warn2 'Qt 缺少 Linguist Tools，按 -NoTranslation 关闭翻译编译'
    }
} else {
    Write-Warn2 '没找到独立安装的 Qt（6.8.x msvc2022_64），将使用工程内置 Qt（首次配置会下载，可能较慢）'
}
$windeployqt = if ($qtPath) { Join-Path $qtPath 'bin\windeployqt.exe' } else { $null }

# Vulkan SDK：提供 glslangValidator，host_shaders 编译需要它
$vulkanSdk = $env:VULKAN_SDK
if (-not $vulkanSdk -or -not (Test-Path -LiteralPath (Join-Path $vulkanSdk 'Bin\glslangValidator.exe'))) {
    $vulkanSdk = $null
    $sdkRoot = 'C:\VulkanSDK'
    if (Test-Path -LiteralPath $sdkRoot) {
        foreach ($dir in (Get-ChildItem -LiteralPath $sdkRoot -Directory | Sort-Object Name -Descending)) {
            if (Test-Path -LiteralPath (Join-Path $dir.FullName 'Bin\glslangValidator.exe')) {
                $vulkanSdk = $dir.FullName
                break
            }
        }
    }
}
if ($vulkanSdk) {
    $env:VULKAN_SDK = $vulkanSdk
    $env:PATH = (Join-Path $vulkanSdk 'Bin') + ';' + $env:PATH
    Write-Ok "Vulkan SDK：$vulkanSdk"
} else {
    Write-Err2 '找不到 Vulkan SDK（需要 glslangValidator.exe）'
    Write-Host '  从 https://vulkan.lunarg.com/ 安装 Vulkan SDK 后重试（安装时勾选 "Set environment variables"）。' -ForegroundColor Yellow
    Finish 3 '缺少 Vulkan SDK'
}

# Rust 工具链：renhdrum（HD 振动）是 Rust 库，构建时用 cargo
$cargo = Find-Exe 'cargo' @((Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'))
if ($cargo) {
    $cargoVersion = (& $cargo --version 2>$null | Select-Object -First 1)
    Write-Ok "Rust：$cargoVersion"
} else {
    Write-Err2 '找不到 cargo（renhdrum 的 HD 振动库需要 Rust 工具链）'
    Write-Host '  安装 https://rustup.rs 的 rustup（默认 MSVC 工具链）后重试。' -ForegroundColor Yellow
    Finish 3 '缺少 Rust 工具链'
}

# 编译器缓存（可选）
$cacheLauncher = $null
if (-not $NoCache) {
    $cacheLauncher = Find-Exe 'sccache' @()
    if (-not $cacheLauncher) { $cacheLauncher = Find-Exe 'ccache' @() }
    if ($cacheLauncher) { Write-Ok "编译器缓存：$cacheLauncher" }
    else { Write-Warn2 '没有 sccache/ccache，全量编译（可加 -NoCache 跳过此检查）' }
}

# 构建 tag：默认取 git 短哈希（有改动时加 -dirty）
if (-not $BuildTag) {
    $git = Get-Command git -ErrorAction SilentlyContinue
    if ($git) {
        $sha = (& git -C $Repo rev-parse --short=10 HEAD 2>$null)
        if ($LASTEXITCODE -eq 0 -and $sha) {
            $dirty = (& git -C $Repo status --porcelain 2>$null | Select-Object -First 1)
            $BuildTag = if ($dirty) { "$sha-dirty" } else { $sha }
        }
    }
    if (-not $BuildTag) { $BuildTag = 'local' }
}
Write-Ok "构建标记：$BuildTag"

if ($CheckEnv) { Finish 0 '依赖检查完成（未编译）' }

# ---------------------------------------------------------------- 配置

Write-Step "配置 CMake（$Config）"

if ($Clean -and (Test-Path -LiteralPath $BuildDir)) {
    Write-Warn2 "删除旧构建目录：$BuildDir"
    Remove-Item -LiteralPath $BuildDir -Recurse -Force
}

# MSVC 的 lib.exe/link.exe 会把长命令行写进 %TEMP% 的临时响应文件（lnk{GUID}.tmp）。
# 受限或被拦截的 TEMP 会让它报 LNK1104，renhdrum 的 Rust 依赖就会建不起来，
# 所以这里统一改用构建目录下的临时目录。
$TmpDir = Join-Path $BuildDir 'tmp'
New-Item -ItemType Directory -Force -Path $TmpDir | Out-Null
$env:TMP = $TmpDir
$env:TEMP = $TmpDir
Write-Ok "临时目录：$TmpDir"

$baseFlags = '-DWIN32 -D_WINDOWS -DNOMINMAX'
$cFlags = "$baseFlags"
$cxxFlags = "-EHsc $baseFlags"
if ($Config -ne 'Debug') {
    # CI 用 ThinLTO；Debug 关掉以免编译过慢
    $cFlags += ' -flto=thin'
    $cxxFlags += ' -flto=thin'
}

$configureArgs = @(
    '-S', $Repo,
    '-B', $BuildDir,
    '-G', 'Ninja',
    "-DCMAKE_BUILD_TYPE=$Config",
    '-DBUILD_TESTING=OFF',
    '-DLICHII_TESTS=OFF',
    '-DLICHII_CMD=ON',
    '-DLICHII_ROOM=OFF',
    '-DLICHII_ROOM_STANDALONE=OFF',
    $(if ($NoTranslation) { '-DENABLE_QT_TRANSLATION=OFF' } else { '-DENABLE_QT_TRANSLATION=ON' }),
    '-DLICHII_USE_BUNDLED_SDL3=ON',
    '-DENABLE_UPDATE_CHECKER=ON',
    '-DUSE_DISCORD_PRESENCE=OFF',
    "-DLICHII_BUILD_TAG=$BuildTag",
    '-DLICHII_BUILD_PLATFORM=windows-x86_64',
    "-DCMAKE_C_COMPILER=$clangCl",
    "-DCMAKE_CXX_COMPILER=$clangCl",
    '-DCMAKE_MSVC_DEBUG_INFORMATION_FORMAT=Embedded',
    '-DCMAKE_EXE_LINKER_FLAGS=/DEBUG:FULL /OPT:REF /OPT:ICF',
    "-DCMAKE_C_FLAGS=$cFlags",
    "-DCMAKE_CXX_FLAGS=$cxxFlags"
)
if ($lldLink) { $configureArgs += "-DCMAKE_LINKER=$lldLink" }
if ($llvmLib) { $configureArgs += "-DCMAKE_AR=$llvmLib" }
if ($cacheLauncher) {
    $configureArgs += "-DCMAKE_C_COMPILER_LAUNCHER=$cacheLauncher"
    $configureArgs += "-DCMAKE_CXX_COMPILER_LAUNCHER=$cacheLauncher"
}
if ($qtPath) {
    $configureArgs += '-DLICHII_USE_BUNDLED_QT=OFF'
    $configureArgs += "-DQt6_DIR=$(Join-Path $qtPath 'lib\cmake\Qt6')"
} else {
    $configureArgs += '-DLICHII_USE_BUNDLED_QT=ON'
}

if ((Invoke-Logged $cmake $configureArgs 'CMake 配置') -ne 0) { Finish 4 'CMake 配置失败' }
Write-Ok 'CMake 配置完成'
if ($ConfigureOnly) { Finish 0 "配置完成：$BuildDir（未编译）" }

# ---------------------------------------------------------------- 编译

Write-Step "编译（$Config）"

$buildArgs = @('--build', $BuildDir, '--config', $Config)
$targetList = @($Targets.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($targetList.Count -gt 0) { $buildArgs += @('--target') + $targetList }
if ($Jobs -gt 0) { $buildArgs += @('--parallel', "$Jobs") } else { $buildArgs += @('--parallel') }

if ((Invoke-Logged $cmake $buildArgs '编译') -ne 0) { Finish 5 '编译失败（详情见上方日志）' }

$exe = Join-Path $BinDir 'lichii.exe'
if (-not (Test-Path -LiteralPath $exe)) { Finish 6 "没有生成 $exe" }
$exeInfo = Get-Item -LiteralPath $exe
Write-Ok ('生成：{0}（{1:N1} MB，{2}）' -f $exe, ($exeInfo.Length / 1MB), $exeInfo.LastWriteTime)

# ---------------------------------------------------------------- 打包

if ($NoPackage) {
    Finish 0 "编译完成：$exe"
}

Write-Step '打包（windeployqt）'

if (-not $windeployqt -or -not (Test-Path -LiteralPath $windeployqt)) {
    Write-Warn2 '没有 windeployqt（未找到独立 Qt），跳过运行时依赖部署；bin 目录可能需要手动补 Qt DLL'
} else {
    $deployArgs = @('--no-translations')
    if ($Config -eq 'Debug') { $deployArgs = @('--debug') + $deployArgs } else { $deployArgs = @('--release') + $deployArgs }
    $deployArgs += $exe
    if ((Invoke-Logged $windeployqt $deployArgs 'windeployqt') -ne 0) {
        Write-Warn2 'windeployqt 返回了错误，bin 目录可能不完整'
    } else { Write-Ok 'Qt 运行时已部署' }
}

# 符号单独放，不打进 zip
$symbolsDir = Join-Path $BuildDir 'symbols'
$pdbs = Get-ChildItem -LiteralPath $BinDir -Filter '*.pdb' -File -ErrorAction SilentlyContinue
if ($pdbs) {
    New-Item -ItemType Directory -Force -Path $symbolsDir | Out-Null
    $pdbs | Move-Item -Destination $symbolsDir -Force
    Write-Ok ('符号已移到：' + $symbolsDir)
}

$aFile = Get-ChildItem -LiteralPath $BinDir -Filter 'GFSDK_*' -Recurse -ErrorAction SilentlyContinue
if ($aFile) { Write-Warn2 'bin 目录里有 Nsight Aftermath 文件（GFSDK_*），发布时不要带上' }

New-Item -ItemType Directory -Force -Path $DistDir | Out-Null
$zipName = 'lichii-windows-x86_64-' + $BuildTag + '-' + $Config.ToLowerInvariant() + '.zip'
$zipPath = Join-Path $DistDir $zipName
if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
Write-Host "  压缩 $BinDir -> $zipPath" -ForegroundColor DarkGray
Compress-Archive -Path (Join-Path $BinDir '*') -DestinationPath $zipPath -CompressionLevel Optimal
Write-Ok ('压缩包：{0}（{1:N1} MB）' -f $zipPath, ((Get-Item -LiteralPath $zipPath).Length / 1MB))

Finish 0 "可执行文件：$exe；压缩包：$zipPath"
