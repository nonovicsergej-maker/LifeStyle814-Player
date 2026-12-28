#requires -Version 5.1
[CmdletBinding()]
param([switch] $Launch)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repository = 'nonovicsergej-maker/LifeStyle814-Player'
$repositoryId = 1515036560
$manifestName = 'lifestyle814-win64.json'
$archiveName = 'LifeStyle814-win64.zip'
$entryPoint = 'LifeStyle814.exe'
$requiredFiles = @($entryPoint, 'UnityPlayer.dll', 'LifeStyle814_Data\globalgamemanagers')
$ownerMarker = "LifeStyle814 PlayerDelivery $repositoryId"

function Invoke-Gh {
    param(
        [string[]] $GhArguments,
        [string] $FailureMessage = 'Не удалось связаться с GitHub. Проверьте сеть и вход через gh auth login --hostname github.com --web.'
    )

    $output = & $gh @GhArguments
    if ($LASTEXITCODE -ne 0) {
        throw $FailureMessage
    }
    $output
}

function Assert-PlainPath {
    param([string] $Path)

    while ($Path) {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        if ($null -ne $item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'В папке установки обнаружена ссылка или перенаправление Windows.'
        }
        $Path = [IO.Path]::GetDirectoryName($Path)
    }
}

function Get-PlainFiles {
    param([string] $Directory)

    Assert-PlainPath $Directory
    $pending = New-Object 'System.Collections.Generic.Stack[string]'
    $pending.Push($Directory)
    while ($pending.Count -gt 0) {
        foreach ($child in (Get-ChildItem -LiteralPath $pending.Pop() -Force)) {
            if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw 'В файлах игры обнаружена ссылка или перенаправление Windows.'
            }
            if ($child.PSIsContainer) {
                $pending.Push($child.FullName)
            } else {
                $child
            }
        }
    }
}

function Remove-OwnedDirectory {
    param([string] $Directory)

    if ([IO.Path]::GetDirectoryName($Directory) -cne $installRoot -or
        [IO.Path]::GetFileName($Directory) -cnotmatch '^(work|player)-[0-9a-f]{32}\z') {
        throw 'Нельзя удалять папку вне области обновлятора.'
    }
    if ([IO.Directory]::Exists($Directory)) {
        $null = @(Get-PlainFiles $Directory)
        Remove-Item -LiteralPath $Directory -Recurse -Force
    }
}

function Get-SafeZipPath {
    param([string] $Name)

    $relative = $Name.Replace('/', '\').TrimEnd('\')
    foreach ($segment in $relative.Split('\')) {
        if ($segment -match '[<>:"|?*\x00-\x1f]' -or $segment -match '[. ]\z' -or
            $segment -match '^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[1-9¹²³]|LPT[1-9¹²³]) *(\.|\z)' -or
            $segment.Length -eq 0) {
            throw 'В архиве есть недопустимое имя файла Windows.'
        }
    }
    return $relative
}

function Expand-Player {
    param([string] $Archive, [string] $Destination, [long] $ExpectedSize)

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        $files = @{}
        $entries = @{}
        $totalSize = [decimal] 0
        foreach ($entry in $zip.Entries) {
            $relative = Get-SafeZipPath $entry.FullName
            if ($entries.ContainsKey($relative)) { throw 'В архиве есть повторяющиеся пути.' }
            $entries[$relative] = $true
            $unixType = ($entry.ExternalAttributes -shr 16) -band 0xF000
            if ($unixType -notin @(0, 0x4000, 0x8000) -or ($entry.ExternalAttributes -band 0x400)) {
                throw 'В архиве есть ссылка или другой специальный файл.'
            }
            if ($entry.Name.Length -gt 0 -and -not $entry.FullName.EndsWith('\')) {
                $files[$relative] = $entry
                $totalSize += $entry.Length
            }
        }
        if ($totalSize -ne $ExpectedSize) { throw 'Распакованный размер не совпадает с манифестом.' }
        foreach ($required in $requiredFiles) {
            if (-not $files.ContainsKey($required) -or $files[$required].Length -le 0) {
                throw "В архиве отсутствует обязательный файл $required."
            }
        }

        foreach ($relative in $files.Keys) {
            $entry = $files[$relative]
            $target = [IO.Path]::Combine($Destination, $relative)
            $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
            $source = $entry.Open()
            try {
                $destinationFile = [IO.File]::Open($target, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                try {
                    $buffer = New-Object byte[] (1024 * 1024)
                    while (($count = $source.Read($buffer, 0, $buffer.Length)) -gt 0) {
                        if ($destinationFile.Length + $count -gt $entry.Length) {
                            throw 'Файл в архиве больше заявленного размера.'
                        }
                        $destinationFile.Write($buffer, 0, $count)
                    }
                    if ($destinationFile.Length -ne $entry.Length) { throw 'Файл в архиве неполный.' }
                } finally {
                    $destinationFile.Dispose()
                }
            } finally {
                $source.Dispose()
            }
            [pscustomobject]@{ path = $relative; sha256 = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash }
        }
    } finally {
        $zip.Dispose()
    }
}

function Test-VerifiedPlayer {
    param([string] $Directory, $State)

    try {
        $inventory = @{}
        foreach ($entry in $State.files) { $inventory[$entry.path] = $entry.sha256 }
        foreach ($required in $requiredFiles) {
            if (-not $inventory.ContainsKey($required)) { return $false }
        }
        $files = @(Get-PlainFiles $Directory)
        if ($files.Count -ne $inventory.Count) { return $false }
        foreach ($file in $files) {
            $relative = $file.FullName.Substring($Directory.Length + 1)
            if (-not $inventory.ContainsKey($relative) -or
                (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash -ne $inventory[$relative]) {
                return $false
            }
        }
        return $true
    } catch {
        return $false
    }
}

function Get-ReleaseAsset {
    param($Release, [string] $Name)

    $assetsWithName = @($Release.assets | Where-Object { $_.name -ceq $Name -and $_.state -ceq 'uploaded' })
    if ($assetsWithName.Count -ne 1 -or $assetsWithName[0].digest -cnotmatch '^sha256:[0-9a-f]{64}\z') {
        throw "В релизе отсутствует проверяемый файл $Name."
    }
    return $assetsWithName[0]
}

function Save-ReleaseAsset {
    param([string] $Tag, $Asset, [string] $Path)

    $null = Invoke-Gh @('release', 'download', $Tag, '--repo', "github.com/$repository", '--pattern', $Asset.name, '--output', $Path)
    if ((Get-Item -LiteralPath $Path).Length -ne $Asset.size -or
        (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ne $Asset.digest.Substring(7)) {
        throw "Проверка SHA256 или размера файла $($Asset.name) не прошла."
    }
}

try {
    $ghCommand = Get-Command gh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $ghCommand) {
        throw 'Установите GitHub CLI командой winget install --id GitHub.cli --exact. Затем откройте новый терминал и войдите через gh auth login --hostname github.com --web.'
    }
    $gh = $ghCommand.Source

    $env:GH_PROMPT_DISABLED = '1'
    $repo = Invoke-Gh @('api', '--hostname', 'github.com', "repos/$repository") | ConvertFrom-Json
    if ($repo.id -ne $repositoryId -or $repo.private -ne $true) {
        throw 'Репозиторий игры не совпадает с настройками обновлятора или перестал быть частным.'
    }
    $release = Invoke-Gh @('api', '--hostname', 'github.com', "repos/$repository/releases/latest") `
        -FailureMessage 'Не удалось получить последнюю стабильную сборку. Проверьте раздел Releases в репозитории игры и повторите запуск.' | ConvertFrom-Json
    if ($release.draft -or $release.prerelease -or $release.tag_name -cnotmatch '^player-[0-9]{8}-[0-9]{4}\z') {
        throw 'Последний релиз не соответствует формату стабильных сборок LifeStyle814.'
    }
    $tag = $release.tag_name
    $manifestAsset = Get-ReleaseAsset $release $manifestName
    $archiveAsset = Get-ReleaseAsset $release $archiveName

    $installRoot = [IO.Path]::GetFullPath([IO.Path]::Combine($env:LOCALAPPDATA, 'LifeStyle814-Player'))
    if ($installRoot -notmatch '^[A-Za-z]:\\') { throw 'Для установки нужен локальный диск Windows.' }
    Assert-PlainPath $installRoot
    $null = [IO.Directory]::CreateDirectory($installRoot)
    $lockPath = Join-Path $installRoot 'update.lock'
    $markerPath = Join-Path $installRoot 'owner.txt'
    $statePath = Join-Path $installRoot 'current.json'
    Assert-PlainPath $lockPath
    Assert-PlainPath $markerPath
    Assert-PlainPath $statePath
    if (-not [IO.File]::Exists($markerPath) -and
        (Get-ChildItem -LiteralPath $installRoot -Force | Where-Object { $_.Name -cne 'update.lock' })) {
        throw 'Папка установки уже занята. Имеющиеся файлы сохранены.'
    }
    try {
        $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    } catch {
        throw 'Папка игры занята. Закройте другое окно обновления и повторите запуск.'
    }
    $work = $null
    try {
        if ([IO.File]::Exists($markerPath)) {
            if ([IO.File]::ReadAllText($markerPath) -cne $ownerMarker) { throw 'Папка игры принадлежит другой установке.' }
        } else {
            if (Get-ChildItem -LiteralPath $installRoot -Force | Where-Object { $_.Name -cne 'update.lock' }) {
                throw 'Папка установки уже занята. Имеющиеся файлы сохранены.'
            }
            [IO.File]::WriteAllText($markerPath, $ownerMarker)
        }

        $previous = $null
        $previousPath = $null
        if ([IO.File]::Exists($statePath)) {
            $previous = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($previous.directory -cnotmatch '^player-[0-9a-f]{32}\z') { throw 'Повреждён указатель текущей установки.' }
            $previousPath = Join-Path $installRoot $previous.directory
            Assert-PlainPath $previousPath
            $previousExe = Join-Path $previousPath $entryPoint
            if (Get-Process -Name 'LifeStyle814' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $previousExe }) {
                throw 'Сначала закройте запущенную LifeStyle814.'
            }
        }

        if ($null -ne $previous -and $previous.tag -ceq $tag -and $previous.archiveSha256 -eq $archiveAsset.digest.Substring(7) -and
            (Test-VerifiedPlayer $previousPath $previous)) {
            $player = $previousPath
            Write-Host "Установлена последняя версия $tag."
        } else {
            $work = Join-Path $installRoot ('work-' + [Guid]::NewGuid().ToString('N'))
            $null = [IO.Directory]::CreateDirectory($work)
            $localManifest = Join-Path $work $manifestName
            Save-ReleaseAsset $tag $manifestAsset $localManifest
            $manifest = Get-Content -LiteralPath $localManifest -Raw -Encoding UTF8 | ConvertFrom-Json
            if (($manifest.schemaVersion -isnot [int] -and $manifest.schemaVersion -isnot [long]) -or $manifest.schemaVersion -ne 1 -or
                $manifest.product -cne 'LifeStyle814' -or $manifest.platform -cne 'windows-x64' -or
                $manifest.tag -cne $tag -or $manifest.entryPoint -cne $entryPoint -or
                ($manifest.unpackedSizeBytes -isnot [int] -and $manifest.unpackedSizeBytes -isnot [long]) -or $manifest.unpackedSizeBytes -le 0 -or
                $manifest.archive.name -cne $archiveName -or ($manifest.archive.sizeBytes -isnot [int] -and $manifest.archive.sizeBytes -isnot [long]) -or
                $manifest.archive.sizeBytes -ne $archiveAsset.size -or
                $manifest.archive.sha256 -ne $archiveAsset.digest.Substring(7)) {
                throw 'Манифест не соответствует версии или архиву GitHub.'
            }

            $disk = New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($installRoot))
            if ($disk.AvailableFreeSpace -lt ([decimal] $archiveAsset.size + [decimal] $manifest.unpackedSizeBytes)) {
                throw 'На диске не хватает места для архива и распаковки новой версии.'
            }

            Write-Host "Скачиваю версию $tag."
            $archive = Join-Path $work $archiveName
            Save-ReleaseAsset $tag $archiveAsset $archive
            $stagedPlayer = Join-Path $work 'player'
            $candidateName = 'player-' + [Guid]::NewGuid().ToString('N')
            $candidate = Join-Path $installRoot $candidateName
            $inventory = @(Expand-Player $archive $stagedPlayer $manifest.unpackedSizeBytes)
            $newState = [pscustomobject]@{ directory = $candidateName; tag = $tag; archiveSha256 = $manifest.archive.sha256; files = $inventory }
            if (-not (Test-VerifiedPlayer $stagedPlayer $newState)) { throw 'Распакованные файлы игры не прошли проверку.' }
            $stagedState = Join-Path $work 'current.json'
            [IO.File]::WriteAllText($stagedState, ($newState | ConvertTo-Json -Depth 5 -Compress))
            [IO.Directory]::Move($stagedPlayer, $candidate)
            try {
                if ([IO.File]::Exists($statePath)) {
                    $backupState = Join-Path $work 'previous.json'
                    [IO.File]::Replace($stagedState, $statePath, $backupState)
                } else {
                    [IO.File]::Move($stagedState, $statePath)
                }
            } catch {
                try { Remove-OwnedDirectory $candidate } catch { Write-Warning 'Не удалось убрать папку незавершённой установки.' }
                throw 'Не удалось переключить версию игры. Прежняя установка сохранена. Закройте другие программы, которые используют папку игры, и попробуйте ещё раз.'
            }
            $player = $candidate
            Write-Host "Установлена версия $tag."

            if ($previousPath -and [IO.Directory]::Exists($previousPath)) {
                if (Test-VerifiedPlayer $previousPath $previous) {
                    try { Remove-OwnedDirectory $previousPath } catch { Write-Warning 'Прежняя папка занята, поэтому её удаление отложено.' }
                } else {
                    Write-Warning "Прежняя папка сохранена, поскольку её содержимое изменилось. $previousPath"
                }
            }
        }
        if ($Launch) { Start-Process -FilePath (Join-Path $player $entryPoint) -WorkingDirectory $player }
    } finally {
        try {
            if ($work) {
                try { Remove-OwnedDirectory $work } catch { Write-Warning 'Не удалось убрать временную папку загрузки.' }
            }
        } finally {
            $lock.Dispose()
        }
    }
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
}
