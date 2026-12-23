param(
    [string]$GameRoot = 'D:\!Game\WoT\Orion_wot',
    [string]$BackupRoot,
    [switch]$CheckOnly
)
$ErrorActionPreference = 'Stop'

# Orion Reborn rejects files with more than one NTFS hard link. Never weaken
# its path checks: replace only the game directory entry with identical bytes.
if (-not ('OrionUpdatePathRepair' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class OrionUpdatePathRepair
{
    [StructLayout(LayoutKind.Sequential)]
    private struct FileInfo
    {
        public uint Attributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
        public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(string path, uint access, uint share,
        IntPtr security, uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileInfo info);

    public static uint LinkCount(string path)
    {
        using (var file = CreateFile(path, 0, 7, IntPtr.Zero, 3, 0x00200000, IntPtr.Zero))
        {
            if (file.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error(), path);
            FileInfo info;
            if (!GetFileInformationByHandle(file, out info))
                throw new Win32Exception(Marshal.GetLastWin32Error(), path);
            return info.Links;
        }
    }
    public sealed class Result
    {
        public int Files;
        public List<string> HardLinks = new List<string>();
        public List<string> Redirects = new List<string>();
    }
    public static Result Scan(string root)
    {
        var result = new Result();
        var pending = new Stack<DirectoryInfo>();
        pending.Push(new DirectoryInfo(root));
        while (pending.Count != 0)
            foreach (var item in pending.Pop().GetFileSystemInfos())
            {
                if ((item.Attributes & FileAttributes.ReparsePoint) != 0)
                    result.Redirects.Add(item.FullName); // Do not follow junctions/symlinks.
                else if ((item.Attributes & FileAttributes.Directory) != 0)
                    pending.Push((DirectoryInfo)item);
                else
                {
                    result.Files++;
                    if (LinkCount(item.FullName) > 1) result.HardLinks.Add(item.FullName);
                }
            }
        return result;
    }
}
'@
}

function Assert-PlainDirectory([string]$Path) {
    for ($current = $Path; $current; $current = [IO.Path]::GetDirectoryName($current)) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw ('Неожиданная ссылка или файл вместо папки: ' + $current)
            }
        }
    }
}

function Get-StreamHash([IO.Stream]$Stream) {
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        $Stream.Position = 0
        return [BitConverter]::ToString($algorithm.ComputeHash($Stream)).Replace('-', '')
    } finally { $algorithm.Dispose() }
}

function Get-RepairFileHash([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    try { return Get-StreamHash $stream } finally { $stream.Dispose() }
}

$root = [IO.Path]::GetFullPath($GameRoot).TrimEnd('\')
if ($root.Length -lt 4 -or -not (Test-Path -LiteralPath (Join-Path $root 'OrionGame.exe') -PathType Leaf)) {
    throw 'Укажите папку установленной игры Orion, содержащую OrionGame.exe.'
}
Assert-PlainDirectory $root
Write-Host ('Проверка папки игры: ' + $root)
$scan = [OrionUpdatePathRepair]::Scan($root)
Write-Host ('Проверено файлов: {0}; файлов с жёсткими ссылками: {1}' -f $scan.Files, $scan.HardLinks.Count)
foreach ($file in $scan.HardLinks) { Write-Host ('  ' + $file) }
if ($scan.Redirects.Count) {
    throw ('Обнаружены символьные ссылки или связанные папки. Автоисправление остановлено, файлы не изменены: ' + ($scan.Redirects -join ', '))
}
if ($CheckOnly -or $scan.HardLinks.Count -eq 0) {
    if ($scan.HardLinks.Count -eq 0) { Write-Host 'Готово. Недопустимых ссылок в игре нет.' }
    return
}

# A failed launcher is usually idle, but require it to be closed before a swap.
$busy = @(Get-CimInstance Win32_Process | Where-Object {
    ($_.Name -in @('OrionGame.exe', 'OrionClient.exe') -and $_.ExecutablePath -and
        $_.ExecutablePath.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) -or
    ($_.Name -eq 'Orion Reborn.exe' -and $_.ExecutablePath -and
        $_.ExecutablePath.StartsWith((Split-Path $root -Parent) + '\', [StringComparison]::OrdinalIgnoreCase))
})
if ($busy.Count) { throw 'Полностью закройте игру и лаунчер Orion Reborn (в том числе значок в трее), затем повторите исправление.' }

if (-not $BackupRoot) { $BackupRoot = Join-Path (Split-Path $root -Parent) 'Orion-update-backups' }
$backupBase = [IO.Path]::GetFullPath($BackupRoot).TrimEnd('\')
if ($backupBase.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or
    $backupBase.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Резервные копии должны храниться вне папки игры.'
}
Assert-PlainDirectory $backupBase
$backup = Join-Path $backupBase ((Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
[IO.Directory]::CreateDirectory($backup) | Out-Null
$report = [ordered]@{ gameRoot = $root; status = 'in-progress'; filesChecked = $scan.Files; files = @(); error = $null }
$reportPath = Join-Path $backup 'report.json'
function Save-RepairReport {
    [IO.File]::WriteAllText($reportPath, ($report | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($true))
}
Save-RepairReport
try {
    foreach ($file in $scan.HardLinks) {
        $relative = $file.Substring($root.Length + 1)
        $saved = Join-Path $backup $relative
        [IO.Directory]::CreateDirectory((Split-Path $saved -Parent)) | Out-Null
        $temporary = Join-Path (Split-Path $file -Parent) ('.orion-repair-' + [Guid]::NewGuid().ToString('N') + '.tmp')
        $original = Get-Item -LiteralPath $file -Force
        $creation = $original.CreationTimeUtc
        $lastWrite = $original.LastWriteTimeUtc
        $attributes = $original.Attributes
        # Deny concurrent writes while copying; allow the atomic rename at the end.
        $sourceStream = [IO.File]::Open($file, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::Read -bor [IO.FileShare]::Delete))
        try {
            $hash = Get-StreamHash $sourceStream
            $sourceStream.Position = 0
            $output = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            try { $sourceStream.CopyTo($output); $output.Flush($true) } finally { $output.Dispose() }
            if ((Get-RepairFileHash $temporary) -ne $hash) { throw ('Не прошла проверка копии: ' + $file) }
            [IO.File]::Copy($temporary, $saved, $false)
            if ((Get-RepairFileHash $saved) -ne $hash) { throw ('Не прошла проверка резервной копии: ' + $file) }
            # Windows PowerShell converts $null string arguments to ""; use a
            # real null so ReplaceFile does not interpret it as a backup path.
            [IO.File]::Replace($temporary, $file, [System.Management.Automation.Language.NullString]::Value)
        } finally {
            $sourceStream.Dispose()
            if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force }
        }
        [IO.File]::SetCreationTimeUtc($file, $creation)
        [IO.File]::SetLastWriteTimeUtc($file, $lastWrite)
        [IO.File]::SetAttributes($file, $attributes)
        if ([OrionUpdatePathRepair]::LinkCount($file) -ne 1 -or
            (Get-RepairFileHash $file) -ne $hash) {
            throw ('Не прошла итоговая проверка: ' + $file)
        }
        $report.files += [ordered]@{ path = $relative; sha256 = $hash; backup = $saved }
        Save-RepairReport
        Write-Host ('ИСПРАВЛЕНО: ' + $relative)
    }
    $report.status = 'complete'
    Save-RepairReport
    Write-Host ('Резервная копия и отчёт: ' + $backup)
    Write-Host 'Готово. Откройте Orion Reborn и повторите обновление.'
} catch {
    $report.status = 'failed'
    $report.error = $_.Exception.Message
    Save-RepairReport
    throw
}
