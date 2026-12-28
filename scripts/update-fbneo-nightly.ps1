# scripts/update-fbneo-nightly.ps1
# FBNeo nightly を自リポジトリの Release にミラーし、マニフェストを更新する。
# 最新2世代（最新版＋1世代前）だけを保持する。
#
# 必要環境変数:
#   GH_REPO            : ミラー先＝マニフェストリポジトリ(A) "owner/repo"
#   GITHUB_TOKEN       : gh CLI 用トークン（A への release 書き込み権限が必要）
#   MANIFEST_REPO_DIR  : チェックアウト済みマニフェストリポジトリ(A)のローカルパス
#
# -CleanupOnly を付けると、ミラー内の古いアセット削除だけを実行する。
# 削除はワークフローでマニフェストを push した後に呼び出すこと。

[CmdletBinding()]
param(
    [switch]$CleanupOnly
)

$ProgressPreference = 'SilentlyContinue'
. "$PSScriptRoot\_common.ps1"

# ---- 設定 ----------------------------------------------------------
$mirrorTag     = 'fbneo-nightly-latest'
$keepVersions  = 2   # 最新版 + 1世代前
$ghRepo        = $env:GH_REPO
$browserUA     = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36'
$versionRegex  = 'v[0-9]{14}-[0-9a-f]{7,40}'
$apiHeaders    = @{
    'User-Agent' = $browserUA
    'Accept'     = 'application/vnd.github+json'
}

$repoRoot    = Get-ManifestRepoRoot
$updaterRoot = Split-Path $PSScriptRoot -Parent
$bucketPath  = Join-Path $repoRoot 'bucket'
$logDir      = Join-Path $updaterRoot 'logs'
$logFile     = Join-Path $logDir 'update_log.txt'
$jsonPath    = Join-Path $bucketPath 'fbneo-nightly.json'
$fileName    = 'fbneo-nightly.json'
$workDir     = Join-Path ([System.IO.Path]::GetTempPath()) "fbneo-nightly-mirror-$PID"
$date        = Get-Date -Format 'yyyy/MM/dd HH:mm:ss'

if (-not (Test-Path $logDir)) {
    New-Item -ItemType Directory -Path $logDir -ErrorAction Stop | Out-Null
}

# Scoop と同じ4スペース整形でマニフェストを書き出す（利用できなければ ConvertTo-Json にフォールバック）
$scoopCurrent = Split-Path (Split-Path (Get-CheckverScript) -Parent) -Parent
$scoopJsonLib = Join-Path $scoopCurrent 'lib\json.ps1'
if (Test-Path $scoopJsonLib) {
    . $scoopJsonLib
}

# ---- ヘルパー関数 --------------------------------------------------

function Get-MirrorRelease {
    # Release が存在しなければ $null を返す
    $out = & gh api "repos/$ghRepo/releases/tags/$mirrorTag" 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        if ($out -match 'HTTP 404|Not Found') {
            return $null
        }
        throw "Failed to query mirror release '$mirrorTag': $($out.Trim())"
    }
    return $out | ConvertFrom-Json
}

function Get-AssetSha256 {
    param(
        [Parameter(Mandatory)]$Asset
    )
    if ($Asset.digest -and $Asset.digest -match '^sha256:([0-9a-fA-F]{64})$') {
        return $Matches[1].ToLower()
    }
    if ($Asset.browser_download_url) {
        return Get-RemoteSha256 -Url $Asset.browser_download_url -UserAgent $browserUA
    }
    throw "Cannot determine SHA256 for asset '$($Asset.name)'."
}

function Get-UpstreamRelease {
    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/finalburnneo/FBNeo/releases/tags/latest' `
        -Headers $apiHeaders -ErrorAction Stop
    if (-not $release.published_at) {
        throw 'Upstream release has no published_at.'
    }
    $commit = [string]$release.target_commitish
    if ($commit -notmatch '^[0-9a-fA-F]{7,40}$') {
        throw "Unexpected target_commitish '$commit'."
    }
    $published = [datetimeoffset]$release.published_at
    $version = 'v{0}-{1}' -f $published.ToUniversalTime().ToString('yyyyMMddHHmmss'), $commit.Substring(0, 7).ToLower()

    $assets = @()
    foreach ($spec in @(
        @{ Arch = '64bit'; FileArch = 'x86_64'; UpstreamName = 'windows-x86_64.zip' },
        @{ Arch = '32bit'; FileArch = 'x86_32'; UpstreamName = 'windows-x86_32.zip' }
    )) {
        $asset = @($release.assets) | Where-Object { $_.name -eq $spec.UpstreamName } | Select-Object -First 1
        if (-not $asset) {
            throw "Upstream release is missing asset '$($spec.UpstreamName)'."
        }
        if ($asset.browser_download_url -notmatch '^https://github\.com/finalburnneo/FBNeo/releases/download/') {
            throw "Unexpected download URL for '$($spec.UpstreamName)': $($asset.browser_download_url)"
        }
        if (-not $asset.digest -or $asset.digest -notmatch '^sha256:([0-9a-fA-F]{64})$') {
            throw "Upstream asset '$($spec.UpstreamName)' has no sha256 digest."
        }
        $assets += [PSCustomObject]@{
            Arch         = $spec.Arch
            FileArch     = $spec.FileArch
            UpstreamName = $spec.UpstreamName
            UpstreamUrl  = [string]$asset.browser_download_url
            Sha256       = $Matches[1].ToLower()
            Size         = [int64]$asset.size
        }
    }

    return [PSCustomObject]@{
        Version = $version
        Assets  = $assets
    }
}

function Save-UpstreamAsset {
    param(
        [Parameter(Mandatory)]$Asset,
        [Parameter(Mandatory)][string]$Destination
    )
    $maxRetries = 3
    for ($i = 1; $i -le $maxRetries; $i++) {
        try {
            if (Test-Path $Destination) {
                Remove-Item $Destination -Force -ErrorAction Stop
            }
            Invoke-WebRequest -Uri $Asset.UpstreamUrl -OutFile $Destination -UserAgent $browserUA `
                -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop
            break
        } catch {
            if ($i -eq $maxRetries) {
                throw
            }
            Write-Info "[$fileName] Download failed for $($Asset.UpstreamName): $_. Retrying ($i/$maxRetries)..." $logFile
            Start-Sleep -Seconds (5 * $i)
        }
    }

    $actual = (Get-FileHash -Path $Destination -Algorithm SHA256).Hash.ToLower()
    if ($actual -ne $Asset.Sha256) {
        Remove-Item $Destination -Force -ErrorAction SilentlyContinue
        throw "Downloaded '$($Asset.UpstreamName)' SHA256 mismatch (expected $($Asset.Sha256), actual $actual). Upstream may have been replaced during download."
    }
    return $actual
}

function Invoke-MirrorCleanup {
    $json = Get-Content $jsonPath -Raw -ErrorAction Stop | ConvertFrom-Json
    $currentVersion = [string]$json.version

    $release = Get-MirrorRelease
    if (-not $release) {
        Write-Info "[$fileName] Mirror release '$mirrorTag' does not exist; nothing to clean." $logFile
        return
    }

    $versioned = @()
    foreach ($asset in @($release.assets)) {
        if ($asset.name -match "^windows-x86_(?:64|32)-($versionRegex)\.zip$") {
            $versioned += [PSCustomObject]@{
                Name    = $asset.name
                Version = $Matches[1]
            }
        }
    }

    $versions = @($versioned | Select-Object -ExpandProperty Version -Unique | Sort-Object -Descending)
    $keep = @($versions | Select-Object -First $keepVersions)
    # 現在マニフェストが参照している世代は、並び順に関係なく必ず残す
    if ($currentVersion -and ($versions -contains $currentVersion) -and ($keep -notcontains $currentVersion)) {
        $keep += $currentVersion
    }

    $toDelete = @($versioned | Where-Object { $keep -notcontains $_.Version })
    if ($toDelete.Count -eq 0) {
        Write-Info "[$fileName] No old mirror assets to delete (keep: $($keep -join ', '))." $logFile
        return
    }

    foreach ($old in $toDelete) {
        $out = & gh release delete-asset $mirrorTag $old.Name --repo $ghRepo --yes 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to delete mirror asset '$($old.Name)': $($out.Trim())"
        }
        Write-Info "[$fileName] Deleted old mirror asset: $($old.Name)" $logFile
    }
}

# ---- メイン --------------------------------------------------------

try {
    if (-not $ghRepo) {
        throw 'Environment variable GH_REPO is not set.'
    }

    if ($CleanupOnly) {
        Write-Info "$date - [FBNeo] Mirror Cleanup Started" $logFile
        Invoke-MirrorCleanup
        Write-Info "--------------------------------------------------" $logFile
        return
    }

    Write-Info "$date - [FBNeo] Mirror & Update Started" $logFile

    # 1) upstream の最新リリース情報を取得
    $upstream = Get-UpstreamRelease
    $newVersion = $upstream.Version
    if ($newVersion -notmatch "^$versionRegex$") {
        throw "Unexpected version format '$newVersion'."
    }

    $json = Get-Content $jsonPath -Raw -ErrorAction Stop | ConvertFrom-Json
    $oldVersion = [string]$json.version
    Write-Info "[$fileName] Current=$oldVersion  Latest=$newVersion" $logFile

    $mirrorAssets = @()
    foreach ($asset in @($upstream.Assets)) {
        $mirrorName = "windows-$($asset.FileArch)-$newVersion.zip"
        $mirrorAssets += [PSCustomObject]@{
            Arch         = $asset.Arch
            Name         = $mirrorName
            UpstreamName = $asset.UpstreamName
            UpstreamUrl  = $asset.UpstreamUrl
            Sha256       = $asset.Sha256
            Size         = $asset.Size
            MirrorUrl    = "https://github.com/$ghRepo/releases/download/$mirrorTag/$mirrorName"
            LocalPath    = Join-Path $workDir $mirrorName
        }
    }

    # 2) 既にミラー・マニフェストとも最新か確認
    $manifestUpToDate = $true
    foreach ($asset in $mirrorAssets) {
        $arch = $json.architecture.($asset.Arch)
        if (-not $arch) {
            $manifestUpToDate = $false
            continue
        }
        $manifestHash = ([string]$arch.hash).ToLower()
        if ([string]$arch.url -ne $asset.MirrorUrl -or $manifestHash -ne $asset.Sha256) {
            $manifestUpToDate = $false
        }
    }

    $release = Get-MirrorRelease
    $mirrorUpToDate = ($null -ne $release)
    if ($release) {
        foreach ($asset in $mirrorAssets) {
            $existing = @($release.assets) | Where-Object { $_.name -eq $asset.Name } | Select-Object -First 1
            if (-not $existing) {
                $mirrorUpToDate = $false
                continue
            }
            $existingHash = Get-AssetSha256 -Asset $existing
            if ($existingHash -ne $asset.Sha256) {
                throw "Mirror asset '$($asset.Name)' already exists with different SHA256 ($existingHash). Refusing to overwrite."
            }
        }
    }

    if ($newVersion -eq $oldVersion -and $manifestUpToDate -and $mirrorUpToDate) {
        Write-Info "[$fileName] $newVersion (Up to date, mirror exists)" $logFile
        Write-Info "--------------------------------------------------" $logFile
        return
    }

    if ($newVersion -eq $oldVersion) {
        Write-Info "[$fileName] $newVersion (version same, mirror or manifest needs refresh)" $logFile
    } else {
        Write-Info "[$fileName] New version detected: $oldVersion -> $newVersion" $logFile
    }

    # 3) upstream からダウンロードし、upstream の digest と照合
    if (Test-Path $workDir) {
        Remove-Item $workDir -Recurse -Force -ErrorAction Stop
    }
    New-Item -ItemType Directory -Path $workDir -ErrorAction Stop | Out-Null

    foreach ($asset in $mirrorAssets) {
        Write-Info "[$fileName] Downloading $($asset.UpstreamName) ..." $logFile
        $null = Save-UpstreamAsset -Asset $asset -Destination $asset.LocalPath
    }

    # 4) ミラー Release を用意してアップロード（同じバージョンの上書きはしない）
    $release = Get-MirrorRelease
    if (-not $release) {
        Write-Info "[$fileName] Creating release tag $mirrorTag ..." $logFile
        $createOut = & gh release create $mirrorTag --repo $ghRepo `
            --title "FBNeo nightly mirror" `
            --notes "Auto-mirrored from https://github.com/finalburnneo/FBNeo (retains latest 2 nightly builds for hash-verified installs)." `
            2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            $release = Get-MirrorRelease
            if (-not $release) {
                throw "gh release create failed. Output: $($createOut.Trim())"
            }
        } else {
            $release = Get-MirrorRelease
            if (-not $release) {
                throw "Mirror release '$mirrorTag' was created but could not be read back."
            }
        }
    }

    $toUpload = @()
    foreach ($asset in $mirrorAssets) {
        $existing = @($release.assets) | Where-Object { $_.name -eq $asset.Name } | Select-Object -First 1
        if ($existing) {
            $existingHash = Get-AssetSha256 -Asset $existing
            if ($existingHash -ne $asset.Sha256) {
                throw "Mirror asset '$($asset.Name)' already exists with different SHA256 ($existingHash). Refusing to overwrite."
            }
            Write-Info "[$fileName] Mirror asset already exists with matching SHA256: $($asset.Name)" $logFile
        } else {
            $toUpload += $asset.LocalPath
        }
    }

    if ($toUpload.Count -gt 0) {
        Write-Info "[$fileName] Uploading $($toUpload.Count) asset(s) to $ghRepo (tag: $mirrorTag) ..." $logFile
        $uploadArgs = @('release', 'upload', $mirrorTag) + $toUpload + @('--repo', $ghRepo)
        $uploadOut = & gh @uploadArgs 2>&1 | Out-String
        Write-Info "[$fileName] gh upload output: $($uploadOut.Trim())" $logFile
        if ($LASTEXITCODE -ne 0) {
            throw "gh release upload failed. Output: $($uploadOut.Trim())"
        }
    }

    # アップロード結果を API で確認
    $release = Get-MirrorRelease
    if (-not $release) {
        throw "Mirror release '$mirrorTag' not found after upload."
    }
    foreach ($asset in $mirrorAssets) {
        $existing = @($release.assets) | Where-Object { $_.name -eq $asset.Name } | Select-Object -First 1
        if (-not $existing) {
            throw "Mirror asset '$($asset.Name)' is missing after upload."
        }
        $remoteHash = Get-AssetSha256 -Asset $existing
        if ($remoteHash -ne $asset.Sha256) {
            throw "Mirror asset '$($asset.Name)' SHA256 mismatch after upload (expected $($asset.Sha256), actual $remoteHash)."
        }
    }

    # 5) マニフェスト更新（URL は不変なミラーURL、hash はミラーしたファイルの SHA256）
    $json.version = $newVersion
    foreach ($asset in $mirrorAssets) {
        $arch = $json.architecture.($asset.Arch)
        if (-not $arch) {
            throw "Manifest is missing architecture '$($asset.Arch)'."
        }
        $arch.url = $asset.MirrorUrl
        $arch | Add-Member -MemberType NoteProperty -Name 'hash' -Value $asset.Sha256 -Force
    }
    # 汎用 checkver -Update で upstream の可変URLに戻されないよう autoupdate は削除する
    if ($json.PSObject.Properties.Name -contains 'autoupdate') {
        $json.PSObject.Properties.Remove('autoupdate')
    }

    if (Get-Command ConvertToPrettyJson -ErrorAction SilentlyContinue) {
        $manifestText = ConvertToPrettyJson $json
    } else {
        $manifestText = $json | ConvertTo-Json -Depth 10
    }
    Set-Content -Path $jsonPath -Value $manifestText -Encoding utf8 -ErrorAction Stop
    Write-Info "[$fileName] Updated: $oldVersion -> $newVersion" $logFile
    Write-Info "--------------------------------------------------" $logFile
} catch {
    Write-Info "$date - [FBNeo] ERROR: $_" $logFile
    Write-Host "::error::[FBNeo] $_"
    throw
} finally {
    if (Test-Path $workDir) {
        Remove-Item $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
