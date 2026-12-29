[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$GamePath,

    # Служебные параметры. Обычному пользователю их указывать не нужно.
    [switch]$NoElevate,
    [switch]$NoPause,
    [switch]$Elevated,
    [switch]$SkipProcessCheck,
    [switch]$NoRebootCleanup
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Менять файлы в папке игры надёжнее с правами администратора.
if (-not (Test-IsAdministrator) -and -not $NoElevate) {
    try {
        Write-Host 'Для работы нужны права администратора. Сейчас Windows покажет запрос UAC.' -ForegroundColor Yellow
        $escapedScript = $PSCommandPath.Replace("'", "''")
        $command = "& '$escapedScript'"
        if (-not [string]::IsNullOrWhiteSpace($GamePath)) {
            $command += " -GamePath '$($GamePath.Replace("'", "''"))'"
        }
        $command += ' -Elevated'
        if ($NoPause) { $command += ' -NoPause' }
        if ($SkipProcessCheck) { $command += ' -SkipProcessCheck' }
        if ($NoRebootCleanup) { $command += ' -NoRebootCleanup' }
        $command += '; exit $LASTEXITCODE'

        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $process = Start-Process -FilePath $powershell `
            -ArgumentList @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded) `
            -Verb RunAs -Wait -PassThru
        exit $process.ExitCode
    }
    catch {
        Write-Host ('[ОШИБКА] Не удалось получить права администратора: ' + $_.Exception.Message) -ForegroundColor Red
        Write-Host 'Запусти скрипт от имени администратора.' -ForegroundColor Yellow
        exit 1
    }
}

$tempFile = $null
$backupFile = $null
$exitCode = 0

try {
    if ([string]::IsNullOrWhiteSpace($GamePath)) {
        Write-Host ''
        Write-Host '=== Лечение ошибки BSG Launcher с GameAssembly.dll.old ===' -ForegroundColor Cyan
        Write-Host 'Укажи папку Escape from Tarkov — ту, в которой лежит GameAssembly.dll.'
        Write-Host 'Пример: C:\Battlestate Games\Escape from Tarkov'
        $GamePath = Read-Host 'Путь к папке игры'
    }

    if ([string]::IsNullOrWhiteSpace($GamePath)) {
        throw 'Путь к папке игры не указан.'
    }

    $cleanPath = $GamePath.Trim().Trim('"').Trim("'")
    $cleanPath = [Environment]::ExpandEnvironmentVariables($cleanPath)
    if ([string]::IsNullOrWhiteSpace($cleanPath)) {
        throw 'Путь к папке игры пустой.'
    }

    try {
        $resolved = Resolve-Path -LiteralPath $cleanPath -ErrorAction Stop
    }
    catch {
        throw ('Папка не найдена: ' + $cleanPath)
    }
    if ($resolved.Provider.Name -ne 'FileSystem') {
        throw 'Нужен обычный путь к папке на локальном диске.'
    }

    $gameDir = $resolved.ProviderPath
    if ([IO.File]::Exists($gameDir)) {
        $gameDir = Split-Path -Parent $gameDir
    }
    $dll = Join-Path $gameDir 'GameAssembly.dll'
    $gameExe = Join-Path $gameDir 'EscapeFromTarkov.exe'

    if (-not [IO.File]::Exists($dll) -or -not [IO.File]::Exists($gameExe)) {
        throw ('В папке "' + $gameDir + '" нет GameAssembly.dll и/или EscapeFromTarkov.exe. Укажи папку Escape from Tarkov целиком.')
    }
    if ($gameDir.StartsWith('\\')) {
        throw 'Поддерживаются только локальные диски: старый файл должен переименовываться в пределах одного тома.'
    }

    if (-not $SkipProcessCheck) {
        $gameProcesses = @()
        foreach ($name in @('EscapeFromTarkov', 'EscapeFromTarkov_BE', 'UnityCrashHandler64')) {
            $gameProcesses += @(Get-Process -Name $name -ErrorAction SilentlyContinue)
        }
        if ($gameProcesses.Count -gt 0) {
            $names = ($gameProcesses | Sort-Object ProcessName -Unique | ForEach-Object { $_.ProcessName }) -join ', '
            throw ('Игра ещё запущена (' + $names + '). Закрой игру и запусти скрипт снова. Скрипт не закрывает игру автоматически.')
        }

        $launcherProcesses = @(Get-Process -Name 'BsgLauncher' -ErrorAction SilentlyContinue)
        if ($launcherProcesses.Count -gt 0) {
            Write-Host ''
            Write-Host ('[!] BSG Launcher ещё запущен (' + $launcherProcesses.Count + ' проц.).') -ForegroundColor Yellow
            Write-Host '    Если висит окно ошибки — сначала нажми в нём «Прервать».'
            $answer = Read-Host 'Закрыть процессы BSG Launcher принудительно и продолжить? [y/Н]'
            if ($answer.Trim() -notmatch '^(y|yes|д|да)$') {
                throw 'Лаунчер не закрыт. Закрой его вручную и запусти скрипт снова.'
            }

            Write-Host 'Закрываю BSG Launcher...' -ForegroundColor DarkGray
            foreach ($process in $launcherProcesses) {
                try {
                    Stop-Process -Id $process.Id -Force -ErrorAction Stop
                }
                catch {
                    if (Get-Process -Id $process.Id -ErrorAction SilentlyContinue) {
                        throw ('Не удалось закрыть BsgLauncher (PID ' + $process.Id + '): ' + $_.Exception.Message)
                    }
                }
            }

            $deadline = (Get-Date).AddSeconds(8)
            do {
                Start-Sleep -Milliseconds 300
                $left = @(Get-Process -Name 'BsgLauncher' -ErrorAction SilentlyContinue)
            } while ($left.Count -gt 0 -and (Get-Date) -lt $deadline)
            if ($left.Count -gt 0) {
                throw 'Лаунчер всё ещё работает. Закрой его через Диспетчер задач и запусти скрипт снова.'
            }
            Start-Sleep -Milliseconds 800
            Write-Host 'Лаунчер закрыт.' -ForegroundColor Green
        }
    }

    $dllItem = Get-Item -LiteralPath $dll -Force
    if (($dllItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw 'GameAssembly.dll оказался символической/жёсткой ссылкой или точкой обработки. Этот скрипт такой случай не трогает.'
    }
    if ($dllItem.Length -le 0) {
        throw 'GameAssembly.dll пустой. Нужна проверка файлов игры через лаунчер.'
    }

    Write-Host ''
    Write-Host ('Папка игры: ' + $gameDir)
    Write-Host ('GameAssembly.dll: {0:N1} МБ, атрибуты: {1}' -f ($dllItem.Length / 1MB), $dllItem.Attributes)

    $driveRoot = [IO.Path]::GetPathRoot($gameDir)
    $drive = New-Object IO.DriveInfo($driveRoot)
    if (-not $drive.IsReady) {
        throw ('Диск ' + $driveRoot + ' недоступен.')
    }
    $reserve = 32MB
    if ($drive.AvailableFreeSpace -lt ($dllItem.Length + $reserve)) {
        $freeMB = [math]::Round($drive.AvailableFreeSpace / 1MB)
        throw ('Мало места на диске для копии DLL: свободно ' + $freeMB + ' МБ, нужно примерно ' + [math]::Round(($dllItem.Length + $reserve) / 1MB) + ' МБ.')
    }

    $token = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backupRoot = Join-Path (Split-Path -Parent $gameDir) '.tarkov-dll-fix-backups'
    [void][IO.Directory]::CreateDirectory($backupRoot)
    $backupFile = Join-Path $backupRoot ('GameAssembly.dll.' + $stamp + '.' + $token + '.locked-backup')
    $tempFile = Join-Path $gameDir ('GameAssembly.dll.fix-' + $token + '.tmp')
    if ([IO.File]::Exists($tempFile) -or [IO.File]::Exists($backupFile)) {
        throw 'Не удалось подобрать уникальные имена для временной и резервной копий.'
    }

    Write-Host '1/4. Копирую GameAssembly.dll в новый независимый файл...' -ForegroundColor Cyan
    [IO.File]::Copy($dll, $tempFile, $false)
    [IO.File]::SetAttributes($tempFile, [IO.FileAttributes]::Archive)

    $copyItem = Get-Item -LiteralPath $tempFile -Force
    if (($copyItem.Attributes -band [IO.FileAttributes]::SparseFile) -ne 0) {
        throw 'Новая копия неожиданно получила атрибут SparseFile. Оригинал не тронут.'
    }

    Write-Host '2/4. Сверяю SHA-256 копии с оригиналом...' -ForegroundColor Cyan
    $itemAfterCopy = Get-Item -LiteralPath $dll -Force
    if ($itemAfterCopy.Length -ne $dllItem.Length -or $itemAfterCopy.LastWriteTimeUtc.Ticks -ne $dllItem.LastWriteTimeUtc.Ticks) {
        throw 'Оригинал изменился во время копирования. Замена отменена.'
    }

    $copyHash = (Get-FileHash -LiteralPath $tempFile -Algorithm SHA256).Hash.ToUpperInvariant()
    $originalHash = $null
    try {
        $originalHash = (Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash.ToUpperInvariant()
    }
    catch {
        # Некоторые блокировки не дают перечитать исходник отдельно.
        # Копия уже прочитана целиком, поэтому сверяем установленный файл с её хешем.
        Write-Host '     Оригинал сейчас нельзя перечитать отдельно; проверяю установленную копию по её SHA-256.' -ForegroundColor DarkGray
    }
    if ($null -ne $originalHash -and $originalHash -ne $copyHash) {
        throw 'SHA-256 копии не совпал с оригиналом. Замена отменена, оригинал не тронут.'
    }
    Write-Host ('     SHA-256: ' + $copyHash) -ForegroundColor DarkGray

    Write-Host '3/4. Отвожу старый заблокированный файл в резервную папку...' -ForegroundColor Cyan
    if ([IO.File]::Exists($backupFile)) {
        throw 'Резервный файл уже существует, замена отменена.'
    }
    [IO.File]::Move($dll, $backupFile)

    try {
        [IO.File]::Move($tempFile, $dll)
        $tempFile = $null
    }
    catch {
        $moveError = $_.Exception.Message
        try {
            [IO.File]::Move($backupFile, $dll)
            $backupFile = $null
        }
        catch {
            throw ('Не удалось поставить копию на место (' + $moveError + '), и автоматический возврат оригинала тоже не удался: ' + $_.Exception.Message)
        }
        throw ('Не удалось поставить копию на место: ' + $moveError + '. Оригинал возвращён на место.')
    }

    $finalHash = (Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($finalHash -ne $copyHash) {
        $badCopy = Join-Path $gameDir ('GameAssembly.dll.failed-' + $token + '.tmp')
        try {
            [IO.File]::Move($dll, $badCopy)
            [IO.File]::Move($backupFile, $dll)
            $backupFile = $null
            [IO.File]::Delete($badCopy)
        }
        catch {
            throw ('SHA-256 установленного файла не совпал. Резервная копия находится здесь: ' + $backupRoot)
        }
        throw 'SHA-256 установленного файла не совпал. Оригинал возвращён на место.'
    }

    $finalItem = Get-Item -LiteralPath $dll -Force
    Write-Host '4/4. Готово: на месте GameAssembly.dll теперь новая проверенная копия.' -ForegroundColor Green
    Write-Host ('     Размер: {0:N1} МБ; атрибуты: {1}' -f ($finalItem.Length / 1MB), $finalItem.Attributes) -ForegroundColor Green
    Write-Host ('     Старый файл: ' + $backupFile) -ForegroundColor DarkGray

    if ($NoRebootCleanup) {
        Write-Host '     Автоудаление старой копии отключено (тестовый режим).' -ForegroundColor DarkGray
    }
    else {
        try {
            if (-not ('TarkovDllFix.Native' -as [type])) {
                Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace TarkovDllFix {
    public static class Native {
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool MoveFileExW(string existingFileName, string newFileName, uint flags);
        public static bool ScheduleDeleteOnReboot(string path) {
            return MoveFileExW(path, null, 0x00000004 | 0x00000008);
        }
    }
}
'@
            }
            if ([TarkovDllFix.Native]::ScheduleDeleteOnReboot($backupFile)) {
                Write-Host '     Старая заблокированная копия будет удалена Windows при следующей перезагрузке.' -ForegroundColor DarkGray
            }
            else {
                $win32Error = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
                Write-Host ('     [ПРЕДУПРЕЖДЕНИЕ] Не удалось запланировать удаление старой копии (код ' + $win32Error + '). После перезагрузки удали её вручную: ' + $backupFile) -ForegroundColor Yellow
            }
        }
        catch {
            Write-Host ('     [ПРЕДУПРЕЖДЕНИЕ] Не удалось запланировать удаление старой копии: ' + $_.Exception.Message) -ForegroundColor Yellow
            Write-Host ('     После перезагрузки удали её вручную: ' + $backupFile) -ForegroundColor Yellow
        }
    }

    Write-Host ''
    Write-Host 'Теперь открой BSG Launcher и нажми «Обновить». Когда обновление установится, дай лаунчеру закончить проверку файлов.' -ForegroundColor Cyan
    Write-Host 'Если ошибка повторится в будущем: закрой лаунчер, снова запусти этот файл и укажи ту же папку.' -ForegroundColor Cyan
}
catch {
    $exitCode = 1
    Write-Host ''
    Write-Host ('[ОШИБКА] ' + $_.Exception.Message) -ForegroundColor Red
}
finally {
    if ($null -ne $tempFile -and [IO.File]::Exists($tempFile)) {
        try { [IO.File]::Delete($tempFile) } catch { Write-Host ('Не удалось удалить временный файл: ' + $tempFile) -ForegroundColor Yellow }
    }
    if ($Elevated -and -not $NoPause) {
        Write-Host ''
        [void](Read-Host 'Нажми Enter, чтобы закрыть это окно')
    }
}

exit $exitCode
