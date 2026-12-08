param(
    [string]$Destination = 'C:\MuseCanvas',
    [string]$ForUser = $env:USERNAME,
    [string]$DataDirectory = '',
    [switch]$AutoStart,
    [switch]$NoShortcut,
    [switch]$SkipQwen
)
$ErrorActionPreference = 'Stop'
$installLock = $null
$movedQwenBackups = [Collections.Generic.List[object]]::new()
$installSwapped = $false
try {
$source = $PSScriptRoot
$Destination = [IO.Path]::GetFullPath($Destination)
if (!(Test-Path -LiteralPath (Join-Path $source 'Installer-Common.ps1'))) { throw '安装检查组件缺失。请重新完整解压安装包后重试。' }
. (Join-Path $source 'Installer-Common.ps1')
Assert-PackageFolderSafe $source
$installChannel = Read-MuseCanvasInstallChannel $source

function Get-MissingRequired($root) {
    $required = @('Installer-Common.ps1', 'scripts\Manage.ps1', 'node\node.exe', 'pool\MusePool.exe', 'protocol\MuseProtocol.exe', 'agent\agent.cjs', 'services\entry.cjs', 'services\web.jsc', 'services\merge.jsc', 'services\license.jsc', 'web\index.html', 'tools\ffmpeg.exe', 'tools\ffprobe.exe')
    return @($required | Where-Object { -not (Test-Path -LiteralPath (Join-Path $root $_)) })
}

# 1) Validate the install SOURCE first. Nothing is touched before this passes.
$missing = Get-MissingRequired $source
if ($missing.Count -gt 0) { throw ('安装包不完整，请重新下载并完整解压。详情：Install source is incomplete (missing: ' + ($missing -join ', ') + '). Re-download and re-extract the package. Nothing was changed.') }
if ($source.TrimEnd('\') -ieq $Destination.TrimEnd('\')) { throw '请把安装包解压到其他文件夹后再安装。详情：Source and destination are the same folder. Extract the package somewhere else first, then run Install.ps1 from there.' }

# 2) Destination safety: never install into a protected location, and never
#    overwrite a folder that holds other files and is not a MuseCanvas install.
$protected = @([IO.Path]::GetPathRoot($Destination), $env:USERPROFILE, $env:WINDIR, $env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData)
foreach ($p in $protected) { if ($p -and ($Destination.TrimEnd('\') -ieq $p.TrimEnd('\'))) { throw ('不能安装到这个系统文件夹，请另选专用文件夹。详情：Refusing to install into ' + $Destination + '. Choose a dedicated folder such as C:\MuseCanvas.') } }
$Destination = $Destination.TrimEnd('\')
$installLock = Enter-MuseCanvasInstallLock $Destination
$destManage = Join-Path $Destination 'scripts\Manage.ps1'
$hadInstall = Test-Path -LiteralPath $destManage
$prevDataDirectory = ''
$prevInstance = $null
if ($hadInstall) {
    $prevInstancePath = Join-Path $Destination 'instance.json'
    if (!(Test-Path -LiteralPath $prevInstancePath)) { throw '旧版缺少数据目录记录，已停止覆盖。请联系维护者确认原来的数据位置。' }
    try { $prevInstance = Get-Content -Raw -Encoding UTF8 -LiteralPath $prevInstancePath | ConvertFrom-Json }
    catch { throw ('旧版的数据目录记录读不出来，已停止覆盖。请联系维护者处理。' + "`n详情：" + $_.Exception.Message) }
    if (!$prevInstance.dataDirectory -or !(Test-Path -LiteralPath $prevInstance.dataDirectory -PathType Container)) { throw '旧版记录的数据目录不存在，已停止覆盖。请先确认原来的数据位置。' }
    $prevDataDirectory = [string]$prevInstance.dataDirectory
    if (!$PSBoundParameters.ContainsKey('ForUser') -and $prevInstance.forUser) { $ForUser = [string]$prevInstance.forUser }
}
if ((Test-Path -LiteralPath $Destination) -and -not $hadInstall) {
    $existing = @(Get-ChildItem -LiteralPath $Destination -Force -ErrorAction SilentlyContinue)
    if ($existing.Count -gt 0) { throw ('这个文件夹里有其他文件，已停止覆盖。请选择空文件夹或旧版 MuseCanvas 目录。详情：Destination ' + $Destination + ' already contains other files and is not a MuseCanvas installation, so it will not be overwritten. Choose an empty folder, or the folder of an existing MuseCanvas install.') }
}

# Resolve the original instance before any staging/config write. Never stop a running user app.
if (!$DataDirectory) {
    if ($prevDataDirectory) { $DataDirectory = $prevDataDirectory }
    else {
        $localApp = if ($ForUser -ieq $env:USERNAME) { [Environment]::GetFolderPath('LocalApplicationData') } else { Join-Path (Join-Path $env:SystemDrive ('Users\' + $ForUser)) 'AppData\Local' }
        $DataDirectory = Join-Path $localApp 'MuseCanvas\data'
    }
}
$DataDirectory = [IO.Path]::GetFullPath($DataDirectory)
if ($DataDirectory.TrimEnd('\') -ieq [IO.Path]::GetPathRoot($DataDirectory).TrimEnd('\')) {
    throw '不能把整个磁盘当作数据文件夹。请选一个独立的文件夹。'
}
$DataDirectory = $DataDirectory.TrimEnd('\')
if (Test-PathInside $DataDirectory $Destination) { throw '数据目录不能放在程序安装文件夹里。请先把数据迁到独立文件夹后再升级。' }
if (Test-PathInside $Destination $DataDirectory) { throw '程序安装文件夹不能放在数据目录里。请选择两个独立的文件夹。' }
# Remember a fresh dedicated data folder. An existing arbitrary folder can
# still be used by an install, but the uninstaller cannot claim its contents.
$dataMarkerPath = Join-Path $DataDirectory 'musecanvas-data.json'
$dataDedicated = !(Test-Path -LiteralPath $DataDirectory) -or @(Get-ChildItem -LiteralPath $DataDirectory -Force).Count -eq 0
if (!$dataDedicated -and $hadInstall -and $prevDataDirectory -ieq $DataDirectory) {
    $driveData = Join-Path ([IO.Path]::GetPathRoot($Destination)) 'MuseCanvasData'
    $isStandard = $DataDirectory -ieq $driveData -or $DataDirectory -match '\\AppData\\Local\\MuseCanvas\\data$'
    if ($isStandard) {
        try {
            $oldData = Get-Content -LiteralPath (Join-Path $DataDirectory 'install.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            $dataDedicated = $oldData.dataDir -ieq $DataDirectory -and $null -ne $oldData.ports
        } catch { }
    }
}
if ($hadInstall) { Assert-InstallClosed $Destination $DataDirectory }
$voiceComponent = Join-Path $source 'tts'
$verifyComponents = Join-Path $source 'scripts\verify-optional-components.cjs'
$packageNode = Join-Path $source 'node\node.exe'
if (Test-Path -LiteralPath $voiceComponent) { throw '基础发行包目录内混入了配音组件，请解压到新的空目录。' }
Write-Output '正在校验基础包签名与自动发布组件。'
& $packageNode $verifyComponents $source --skip-tts
if ($LASTEXITCODE -ne 0) { throw '组件签名或文件校验失败，请重新下载完整的基础包。' }
$oldVoice = $hadInstall -and (Test-Path -LiteralPath (Join-Path $Destination 'tts'))
$qwenBackups = @(Get-MuseCanvasUpgradeBackups $Destination $DataDirectory | Where-Object HasVoice | Sort-Object OriginalName -Descending)
$voiceDonors = @(if ($oldVoice) { $Destination }; foreach ($item in $qwenBackups) { $item.Path })
$oldMigration = if ($hadInstall) { Read-MuseCanvasQwenMigration $Destination }
$migrationStatus = if ($voiceDonors.Count -or $oldMigration) { 'needs_update' }
$diskRoot = [IO.Path]::GetPathRoot($Destination)
if ($voiceDonors.Count) { Assert-InstallOverlayPath $Destination $diskRoot }
$packageBytes = (Get-InstallCopyBytes $source) - 512MB
$requiredBytes = $packageBytes + (Get-InstallCopyBytes '' $(if ($hadInstall) { Join-Path $Destination 'models' }))
$freeBytes = [IO.DriveInfo]::new($diskRoot).AvailableFreeSpace
if ($freeBytes -lt $requiredBytes) {
    throw ('{0} 空间不够。这份安装包需要约 {1:N1} GiB 可用空间，当前剩余 {2:N1} GiB。请清理磁盘或选择空间足够的盘。' -f $diskRoot, ($requiredBytes / 1GB), ($freeBytes / 1GB))
}
$browserConfig = Join-Path $DataDirectory 'browser.json'
$browser = Invoke-BrowserLookup $source $browserConfig

# 3) Stage the new tree next to the destination and verify it BEFORE the old
#    install is stopped or moved. A broken source therefore changes nothing.
$stamp = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
$staging = $Destination + '.new-' + $stamp
$backup = $Destination + $(if ($oldVoice) { '.qwen-kept-' } else { '.old-' }) + $stamp
$voiceStage = $Destination + '.qwen-new-' + $stamp
$allowedParent = Split-Path -Parent $Destination
if (!(Test-PathInside $staging $allowedParent) -or !(Test-PathInside $backup $allowedParent)) { throw '安装临时目录不正确，已停止安装。' }
# 0.23.2: keep a copy log. Before, /NFL /NDL + Out-Null left nothing to look at when the copy failed
# (robocopy 16 = nothing copied; usually antivirus real-time protection or a half-extracted package).
$copyLogDir = Join-Path $DataDirectory 'logs'
try { New-Item -ItemType Directory -Force -Path $copyLogDir | Out-Null } catch { $copyLogDir = [IO.Path]::GetTempPath() }
$copyLog = Join-Path $copyLogDir ('install-copy-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')
$copyCode = Invoke-InstallStagingCopy $source $staging $copyLog $packageBytes
if ($copyCode -ge 8) {
    Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue
    $failedFiles = @()
    try { $failedFiles = @(Select-String -LiteralPath $copyLog -Pattern 'ERROR \d+' -ErrorAction Stop | Select-Object -First 3 | ForEach-Object { $_.Line.Trim() }) } catch { }
    $detail = if ($failedFiles.Count) { "`n出错的文件：`n" + ($failedFiles -join "`n") } else { '' }
    throw ('安装文件复制失败，旧版没有任何改动。' +
           "`n最常见的原因：1）杀毒软件的实时防护拦截了程序文件——请先暂时关闭实时防护（或把 MuseCanvas 文件夹加入信任），再重新安装；" +
           "2）安装包没有完整解压——请把压缩包完整解压到一个文件夹后，再运行里面的「双击安装」。" +
           $detail + "`n完整复制日志：" + $copyLog + "`n（Staging copy failed, robocopy " + $copyCode + '. Nothing was changed.）')
}
Remove-Item -LiteralPath $copyLog -Force -ErrorAction SilentlyContinue  # success: no need to keep it
$missingStaged = Get-MissingRequired $staging
if ($missingStaged.Count -gt 0) { Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue; throw ('安装文件不完整，旧版没有改动。详情：Staged copy is incomplete (missing: ' + ($missingStaged -join ', ') + '). Nothing was changed.') }

if ($voiceDonors.Count) {
    [long]$voiceBytes = 0
    try {
        $bytesOutput = (& $packageNode $verifyComponents $source --qwen-migration-bytes 2>&1) -join ''
        $available = [IO.DriveInfo]::new($diskRoot).AvailableFreeSpace
        if ($LASTEXITCODE -eq 0 -and [long]::TryParse($bytesOutput, [ref]$voiceBytes) -and
            $voiceBytes -gt 0 -and $available -ge ($voiceBytes + ($requiredBytes - $packageBytes))) {
            Write-Output '正在核对旧安装中的千问组件是否与本版本兼容。'
            Assert-InstallOverlayPath $voiceStage $diskRoot
            if (Test-Path -LiteralPath $voiceStage) { throw 'Qwen staging directory already exists.' }
            New-Item -ItemType Directory -Path $voiceStage | Out-Null
            try {
                foreach ($donor in $voiceDonors) {
                    try {
                        $null = & $packageNode $verifyComponents $source --stage-qwen-from $donor $voiceStage 2>&1
                        if ($LASTEXITCODE -ne 0) { throw 'Qwen component did not verify.' }
                        [IO.Directory]::Move((Join-Path $voiceStage 'tts'), (Join-Path $staging 'tts'))
                        $migrationStatus = 'awaiting_speech'
                        Write-Output '已保留与本版本兼容的千问组件。'
                        break
                    } catch {
                        Write-Output 'Qwen migration: candidate did not verify or could not be copied.'
                        if (Test-Path -LiteralPath (Join-Path $voiceStage 'tts')) { break }
                    }
                }
            } finally {
                Remove-Item -LiteralPath $voiceStage -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    } catch {
        Write-Output 'Qwen migration: no eligible staged component.'
    }
    if ($migrationStatus -eq 'needs_update') {
        Write-Warning '旧千问组件与本版本不匹配。旧文件会保留在本次升级备份里，可以在画布的配音面板安装当前版本。'
    }
}
if ($migrationStatus) {
    $migration = [ordered]@{schema = 1; status = $migrationStatus; generation = [Guid]::NewGuid().ToString('N')}
    [IO.File]::WriteAllText((Join-Path $staging 'qwen-migration.json'), ($migration | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
}

# 4) Preserve files the user added inside the old install (speech model weights
#    live under models\); everything else in the program folder is replaced.
if ($hadInstall) {
    $oldModels = Join-Path $Destination 'models'
    if (Test-Path -LiteralPath $oldModels) {
        $extras = @(Get-ChildItem -LiteralPath $oldModels -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'README.txt' })
        foreach ($f in $extras) {
            $rel = $f.FullName.Substring($oldModels.Length)
            $target = Join-Path (Join-Path $staging 'models') $rel.TrimStart('\')
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
            Copy-Item -LiteralPath $f.FullName -Destination $target -Force
        }
        if ($extras.Count -gt 0) { Write-Output ('Preserved ' + $extras.Count + ' user-added model file(s) from the previous install.') }
    }
}

# 5) Recheck immediately before replacing files; AV locks get a bounded retry.
if ($hadInstall) { Assert-InstallClosed $Destination $DataDirectory }
# The runtime launcher needs this same helper after installation.
Copy-Item -LiteralPath (Join-Path $source 'Installer-Common.ps1') -Destination (Join-Path $staging 'scripts\Installer-Common.ps1') -Force
# 0.23.4: the browser was already found above; let the second (saving) run reuse it instead of searching again
if ($browser) { $env:MUSE2API_CHROMIUM = $browser }
$null = Invoke-BrowserLookup $source $browserConfig -Save
$marker = [pscustomobject]@{ product = 'MuseCanvas'; version = '0.23.7'; installedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
[IO.File]::WriteAllText((Join-Path $staging 'musecanvas.json'), ($marker | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))

# 5b) Pin the instance: record which data directory belongs to this install, so
# every later Start/Stop/Status - from any Windows account - resolves the same
# data directory instead of the caller's own profile folder.
$instance = [pscustomobject]@{ product = 'MuseCanvas'; version = '0.23.7'; installDir = $Destination; dataDirectory = $DataDirectory; forUser = $ForUser }

# Older installations opened the normal browser and already have data there.
# Only a fresh installation or an existing dedicated installation uses the new profile.
$canvasBrowserProfile = 'legacy-default'
if (($hadInstall -and $prevInstance.canvasBrowserProfile -ceq 'dedicated-v1') -or (!$hadInstall -and $dataDedicated)) {
    $canvasBrowserProfile = 'dedicated-v1'
}
$instance | Add-Member -NotePropertyName canvasBrowserProfile -NotePropertyValue $canvasBrowserProfile

# The already-installed Update-Apply.ps1 can still send the legacy -NoShortcut flag.
$repairShortcuts = !$NoShortcut -or ($hadInstall -and [IO.Path]::GetFileName($MyInvocation.ScriptName) -ieq 'Update-Apply.ps1')
if ($repairShortcuts) {
    try {
        $currentUserShortcuts = !(Test-MuseCanvasInstallerAdmin)
        $shortcutOwner = if ($currentUserShortcuts) { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
            elseif ($prevInstance.shortcutOwnerSid) { [string]$prevInstance.shortcutOwnerSid }
            elseif ($PSBoundParameters.ContainsKey('ForUser')) { Get-MuseCanvasShortcutOwner $ForUser }
            else { Get-MuseCanvasShortcutOwner }
        $instance | Add-Member -NotePropertyName shortcutOwnerSid -NotePropertyValue $shortcutOwner
    } catch {
        $repairShortcuts = $false
        Write-MuseCanvasShortcutWarning
    }
}
[IO.File]::WriteAllText((Join-Path $staging 'instance.json'), ($instance | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
# The already-installed updater must never see an older Qwen backup in its cleanup glob.
Protect-MuseCanvasQwenBackups $qwenBackups $movedQwenBackups
Invoke-InstallSwap $Destination $staging $backup $DataDirectory {
    param([string]$OldRoot, [string]$NewRoot)
    $plan = & $packageNode $verifyComponents $OldRoot --plan-install-overlay $NewRoot
    if ($LASTEXITCODE -ne 0) { throw '旧版程序文件清单无法验证。' }
    ConvertFrom-Json -InputObject ($plan -join "`n")
} -ReplaceVoiceComponent:$oldVoice
$installSwapped = $true
# The updater supplies a universal package and keeps the recorded acquisition channel.
# Choosing an installer explicitly sets its source, including a direct (unbranded) ZIP.
$preserveChannel = $hadInstall -and [IO.Path]::GetFileName($MyInvocation.ScriptName) -ieq 'Update-Apply.ps1'
Save-MuseCanvasInstallChannel $DataDirectory $installChannel -PreserveMissing:$preserveChannel
# Failure rollback has finished. Preserve the previous signatures in installer-owned backups
# while moving retired publisher sources out of the readable program trees.
if ($hadInstall) {
    try { Protect-MuseCanvasPublisherBackups $Destination $DataDirectory $packageNode $verifyComponents }
    catch { Write-Warning ('无法核对旧版发布器备份。原文件仍保留，详情：' + $_.Exception.Message) }
}
if ($dataDedicated -and !(Test-Path -LiteralPath $dataMarkerPath) -and (Test-Path -LiteralPath (Join-Path $Destination 'Uninstall.ps1') -PathType Leaf)) {
    try {
        $dataMarker = [pscustomobject]@{ product = 'MuseCanvas'; installDir = $Destination; dataDirectory = $DataDirectory }
        $stream = [IO.File]::Open($dataMarkerPath, [IO.FileMode]::CreateNew)
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes(($dataMarker | ConvertTo-Json))
            $stream.Write($bytes, 0, $bytes.Length)
        } finally { $stream.Dispose() }
    } catch {
        Write-Warning '安装完成。数据文件夹的归属记录无法写入，卸载时会保留数据文件夹。'
    }
}
Write-Output ('Instance data directory: ' + $DataDirectory)
if (Test-Path -LiteralPath $backup) { Write-Output ('旧版文件已保留备份：' + $backup) }
Write-Output ('Installed MuseCanvas to ' + $Destination)

# 6) Shortcut and optional auto-start.
if ($repairShortcuts) {
    try { Update-MuseCanvasShortcuts $Destination $destManage $shortcutOwner -CurrentUserOnly:$currentUserShortcuts }
    catch { Write-MuseCanvasShortcutWarning }
}
$existingAutoStart = $null
if ($hadInstall) {
    $task = Get-ScheduledTask -TaskPath '\' -TaskName 'MuseCanvas' -ErrorAction SilentlyContinue
    $manageArgument = '-File "' + $destManage + '"'
    if ($task.Actions.Arguments -match ('(?:^|\s)' + [regex]::Escape($manageArgument) + '(?:\s|$)')) {
        $existingAutoStart = $task
    }
}
if ($existingAutoStart -or $AutoStart) {
    if ($existingAutoStart) {
        $settings = $existingAutoStart.Settings
        $settings.Priority = 5
        $existingAutoStart.Settings = $settings
        Register-ScheduledTask -TaskPath '\' -TaskName 'MuseCanvas' -InputObject $existingAutoStart -Force | Out-Null
    } else {
        $action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $destManage + '" -Action Start -NoBrowser')
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $ForUser
        $principal = New-ScheduledTaskPrincipal -UserId $ForUser -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskName 'MuseCanvas' -Action $action -Trigger $trigger -Principal $principal -Settings (New-ScheduledTaskSettingsSet -Priority 5) -Force | Out-Null
    }
    Write-Output 'Auto-start at logon registered (scheduled task: MuseCanvas).'
}
Write-Output ''
Write-Output 'To start: double-click the MuseCanvas desktop shortcut, or run:'
Write-Output ('  powershell -ExecutionPolicy Bypass -File "' + $destManage + '" -Action Start')
Write-Output 'To stop: the same command with -Action Stop. Status: -Action Status.'
Write-Output ('Your data lives outside the program folder in ' + $DataDirectory + ' and is never touched by install or update. The install records this location in instance.json inside the program folder, so Start/Stop/Status use the same data directory no matter which Windows account runs them.')
if (Test-Path -LiteralPath (Join-Path $Destination '卸载 MuseCanvas.bat') -PathType Leaf) {
    Write-Output '要卸载，请双击程序文件夹里的「卸载 MuseCanvas.bat」。默认保留数据。'
}
Write-Output 'First run opens the canvas in your browser. Sign in to the generation pool with YOUR OWN Muse account, and connect Codex or Claude with your own account/API key. No account data is included in this package.'

} catch {
    if (!$installSwapped) { Restore-MuseCanvasQwenBackups $movedQwenBackups }
    if ((Get-Command Test-InstallAccessDenied -ErrorAction SilentlyContinue) -and (Test-InstallAccessDenied $_)) {
        throw ('没有权限写入选中的磁盘。请换一个盘，或右键用管理员身份运行。' + "`n详情：" + $_.Exception.Message)
    }
    if ($_.Exception.Message -match '^[\p{IsCJKUnifiedIdeographs}]') { throw }
    throw ('安装没有完成。请先关闭 MuseCanvas，确认安装文件未被占用后重试。' + "`n详情：" + $_.Exception.Message)
} finally {
    if ($installLock) {
        $installLock.ReleaseMutex()
        $installLock.Dispose()
    }
}
