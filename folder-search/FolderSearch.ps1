<#
.SYNOPSIS
  フォルダ検索（Windows 用）

.DESCRIPTION
  指定した場所の下をすべてたどって、名前にキーワードを含むフォルダを一覧にします。
  引数なしで実行するとウィンドウが開きます。-NoGui を付けるとコンソールに結果を出します。

  ・キーワードは部分一致です。大文字と小文字、全角と半角（英数字・カタカナ）は区別しません。
  ・スペースで区切ると「すべてを含む」で探します（例: 2026 日報）。
  ・* と ? のワイルドカードも使えます（例: 日報_202?）。

.EXAMPLE
  .\FolderSearch.ps1
  ウィンドウを開きます。

.EXAMPLE
  .\FolderSearch.ps1 -Root C:\Users\me\Documents -Keyword "日報 2026" -NoGui
  コンソールに見つかったフォルダのパスを出します。
#>
[CmdletBinding()]
param(
    [string]$Root,
    [string]$Keyword,
    [switch]$IncludeFiles,
    [switch]$NoGui,
    [int]$MaxResults = 10000
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# 検索本体。画面を固まらせないよう、別スレッド（ランスペース）でも動かせる形にしてある。
# 見つかったものは $Results（ConcurrentQueue）に入れ、進み具合は $Progress（同期ハッシュテーブル）に書く。
# ---------------------------------------------------------------------------
$SearchScript = {
    param(
        [string]$Root,
        [string]$Keyword,
        [bool]$IncludeFiles,
        $Results,
        $Progress,
        [int]$MaxResults
    )

    function ConvertTo-SearchText([string]$s) {
        # NFKC で全角英数字・半角カナ・全角スペースをそろえ、小文字にする
        try { return $s.Normalize([Text.NormalizationForm]::FormKC).ToLowerInvariant() }
        catch { return $s.ToLowerInvariant() }
    }

    $matchers = @()
    foreach ($t in ((ConvertTo-SearchText $Keyword) -split '\s+')) {
        if ($t -eq '') { continue }
        if ($t -match '[\*\?]') {
            # ワイルドカード。[ ] ` は文字そのものとして扱う
            $matchers += , @($true, ('*' + ($t -replace '([\[\]`])', '`$1') + '*'))
        } else {
            $matchers += , @($false, $t)
        }
    }

    $reparse = [IO.FileAttributes]::ReparsePoint
    $pending = New-Object 'System.Collections.Generic.Queue[System.IO.DirectoryInfo]'

    try {
        if ($Root -match '^[A-Za-z]:$') { $Root += '\' }
        $pending.Enqueue((New-Object System.IO.DirectoryInfo -ArgumentList $Root))

        # 浅い場所から順に（幅優先で）たどるので、近いフォルダほど先に出てくる
        :walk while ($pending.Count -gt 0) {
            if ($Progress.Cancel) { break }
            $dir = $pending.Dequeue()
            $Progress.Current = $dir.FullName
            try {
                if ($IncludeFiles) { $entries = $dir.EnumerateFileSystemInfos() }
                else { $entries = $dir.EnumerateDirectories() }

                foreach ($e in $entries) {
                    $isDir = $e -is [System.IO.DirectoryInfo]
                    # ジャンクション等の中には入らない（同じ場所をぐるぐる回るのを防ぐ）
                    if ($isDir -and -not ($e.Attributes -band $reparse)) { $pending.Enqueue($e) }

                    $name = ConvertTo-SearchText $e.Name
                    $hit = $true
                    foreach ($m in $matchers) {
                        if ($m[0]) { if (-not ($name -like $m[1])) { $hit = $false; break } }
                        elseif ($name.IndexOf($m[1], [StringComparison]::Ordinal) -lt 0) { $hit = $false; break }
                    }
                    if (-not $hit) { continue }

                    $lastWrite = $null
                    try { $lastWrite = $e.LastWriteTime } catch { }
                    $Results.Enqueue([pscustomobject]@{
                        Name      = $e.Name
                        Parent    = [IO.Path]::GetDirectoryName($e.FullName)
                        FullName  = $e.FullName
                        IsDir     = $isDir
                        LastWrite = $lastWrite
                    })
                    $Progress.Found++
                    if ($Progress.Found -ge $MaxResults) { $Progress.Truncated = $true; break walk }
                }
                $Progress.Scanned++
            } catch {
                # アクセス権がない・パスが長すぎる等のフォルダは飛ばす
                $Progress.Skipped++
            }
        }
    } catch {
        $Progress.Error = $_.Exception.Message
    }
}

function New-SearchState {
    [hashtable]::Synchronized(@{
        Cancel = $false; Scanned = 0; Found = 0; Skipped = 0
        Truncated = $false; Error = $null; Current = ''
    })
}

# ---------------------------------------------------------------------------
# コンソールで使うとき
# ---------------------------------------------------------------------------
if ($NoGui) {
    if (-not $Root -or -not $Keyword) {
        throw '-NoGui のときは -Root と -Keyword を指定してください。'
    }
    if (-not [IO.Directory]::Exists($Root)) { throw "フォルダが見つかりません: $Root" }

    $results = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    $progress = New-SearchState
    & $SearchScript $Root $Keyword $IncludeFiles.IsPresent $results $progress $MaxResults

    $item = $null
    while ($results.TryDequeue([ref]$item)) { $item.FullName }

    if ($progress.Error) { Write-Error $progress.Error }
    if ($progress.Truncated) { Write-Warning "見つかった数が $MaxResults 件に達したので、途中で止めました。" }
    if ($progress.Skipped -gt 0) { Write-Warning "アクセスできないフォルダ $($progress.Skipped) 件は飛ばしました。" }
    return
}

# ---------------------------------------------------------------------------
# ここから画面
# ---------------------------------------------------------------------------

# クリップボードやフォルダ選択ダイアログは STA でないと動かないので、必要なら -STA で開き直す
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $exe = (Get-Process -Id $PID).Path
    Start-Process -FilePath $exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', ('"{0}"' -f $PSCommandPath))
    return
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# 高解像度の画面で文字がぼやけないようにする
try {
    Add-Type -Namespace FolderSearch -Name Native -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();'
    [void][FolderSearch.Native]::SetProcessDPIAware()
} catch { }

[System.Windows.Forms.Application]::EnableVisualStyles()

# 前回の検索場所などを覚えておく
$settingsDir = Join-Path $env:APPDATA 'FolderSearch'
$settingsPath = Join-Path $settingsDir 'settings.json'
$settings = [pscustomobject]@{ Root = [Environment]::GetFolderPath('UserProfile'); IncludeFiles = $false }
try {
    if (Test-Path -LiteralPath $settingsPath) {
        $saved = Get-Content -LiteralPath $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($saved.Root) { $settings.Root = [string]$saved.Root }
        $settings.IncludeFiles = [bool]$saved.IncludeFiles
    }
} catch { }
if ($Root) { $settings.Root = $Root }
if ($IncludeFiles) { $settings.IncludeFiles = $true }

function Save-Settings {
    try {
        if (-not (Test-Path -LiteralPath $settingsDir)) { [void](New-Item -ItemType Directory -Path $settingsDir) }
        [pscustomobject]@{ Root = $txtRoot.Text.Trim(); IncludeFiles = $chkFiles.Checked } |
            ConvertTo-Json | Set-Content -LiteralPath $settingsPath -Encoding UTF8
    } catch { }
}

# ---- 部品 ----
$form = New-Object System.Windows.Forms.Form
$form.Text = 'フォルダ検索'
$form.Font = New-Object System.Drawing.Font('Yu Gothic UI', 10)
$form.StartPosition = 'CenterScreen'
$form.Size = New-Object System.Drawing.Size(980, 640)
$form.MinimumSize = New-Object System.Drawing.Size(640, 400)
$form.KeyPreview = $true

$top = New-Object System.Windows.Forms.TableLayoutPanel
$top.Dock = 'Top'
$top.AutoSize = $true
$top.Padding = New-Object System.Windows.Forms.Padding(10, 10, 10, 4)
$top.ColumnCount = 3
[void]$top.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('AutoSize')))
[void]$top.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100)))
[void]$top.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('AutoSize')))

function New-Label([string]$text) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.AutoSize = $true
    $l.Anchor = 'Left'
    $l.Margin = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $l
}
function New-Button([string]$text) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.AutoSize = $true
    $b.MinimumSize = New-Object System.Drawing.Size(96, 32)
    $b.Anchor = 'Left, Right'
    $b
}

$txtRoot = New-Object System.Windows.Forms.TextBox
$txtRoot.Dock = 'Fill'
$txtRoot.Text = $settings.Root
$txtRoot.AllowDrop = $true
$btnBrowse = New-Button '参照...'

$txtKey = New-Object System.Windows.Forms.TextBox
$txtKey.Dock = 'Fill'
if ($Keyword) { $txtKey.Text = $Keyword }
$btnSearch = New-Button '検索'

$opts = New-Object System.Windows.Forms.FlowLayoutPanel
$opts.AutoSize = $true
$opts.Dock = 'Fill'
$opts.WrapContents = $true
$opts.Margin = New-Object System.Windows.Forms.Padding(0)
$chkFiles = New-Object System.Windows.Forms.CheckBox
$chkFiles.Text = 'ファイルも探す'
$chkFiles.AutoSize = $true
$chkFiles.Checked = $settings.IncludeFiles
$hint = New-Object System.Windows.Forms.Label
$hint.Text = '部分一致。スペース区切りで「すべて含む」、* ? も使えます。全角/半角・大文字/小文字は区別しません。'
$hint.AutoSize = $true
$hint.ForeColor = [System.Drawing.SystemColors]::GrayText
$hint.Margin = New-Object System.Windows.Forms.Padding(12, 5, 0, 0)
$opts.Controls.Add($chkFiles)
$opts.Controls.Add($hint)

$top.Controls.Add((New-Label '検索する場所'), 0, 0)
$top.Controls.Add($txtRoot, 1, 0)
$top.Controls.Add($btnBrowse, 2, 0)
$top.Controls.Add((New-Label 'キーワード'), 0, 1)
$top.Controls.Add($txtKey, 1, 1)
$top.Controls.Add($btnSearch, 2, 1)
$top.Controls.Add($opts, 1, 2)

$list = New-Object System.Windows.Forms.ListView
$list.Dock = 'Fill'
$list.View = 'Details'
$list.FullRowSelect = $true
$list.HideSelection = $false
$list.MultiSelect = $false
[void]$list.Columns.Add('名前', 260)
[void]$list.Columns.Add('場所', 430)
[void]$list.Columns.Add('更新日時', 150)
[void]$list.Columns.Add('種類', 70)

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miOpen = $menu.Items.Add('開く')
$miReveal = $menu.Items.Add('ある場所を開く')
$miCopy = $menu.Items.Add('パスをコピー')
$list.ContextMenuStrip = $menu

$status = New-Object System.Windows.Forms.StatusStrip
$statusText = New-Object System.Windows.Forms.ToolStripStatusLabel
$statusText.Spring = $true
$statusText.TextAlign = 'MiddleLeft'
$statusText.Text = 'キーワードを入れて Enter で検索します。結果はダブルクリックで開きます。'
[void]$status.Items.Add($statusText)

$form.Controls.Add($list)
$form.Controls.Add($top)
$form.Controls.Add($status)
$list.BringToFront()   # 一覧を最後に配置して、残りの広さをすべて使わせる

# ---- 検索の開始・中止 ----
$script:job = $null        # 動いている検索（PowerShell インスタンス）
$script:handle = $null
$script:results = $null
$script:progress = $null
$script:clock = $null
$script:sortCol = -1
$script:sortDesc = $false

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 150

function Set-Running([bool]$running) {
    $btnSearch.Text = if ($running) { '中止' } else { '検索' }
    $btnBrowse.Enabled = -not $running
    $txtRoot.ReadOnly = $running
    $chkFiles.Enabled = -not $running
}

function Start-Search {
    $rootPath = $txtRoot.Text.Trim().Trim('"')
    $kw = $txtKey.Text.Trim()
    if ($kw -eq '') {
        $statusText.Text = 'キーワードを入れてください。'
        [void]$txtKey.Focus()
        return
    }
    if ($rootPath -match '^[A-Za-z]:$') { $rootPath += '\' }
    if (-not [IO.Directory]::Exists($rootPath)) {
        [void][System.Windows.Forms.MessageBox]::Show($form, "検索する場所が見つかりません。`n$rootPath", 'フォルダ検索', 'OK', 'Warning')
        [void]$txtRoot.Focus()
        return
    }
    $txtRoot.Text = $rootPath
    Save-Settings

    $list.Items.Clear()
    $list.ListViewItemSorter = $null
    $script:sortCol = -1
    $script:results = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    $script:progress = New-SearchState
    $script:clock = [Diagnostics.Stopwatch]::StartNew()

    $script:job = [powershell]::Create()
    [void]$script:job.AddScript($SearchScript.ToString())
    foreach ($a in @($rootPath, $kw, $chkFiles.Checked, $script:results, $script:progress, $MaxResults)) {
        [void]$script:job.AddArgument($a)
    }
    $script:handle = $script:job.BeginInvoke()

    Set-Running $true
    $timer.Start()
}

function Stop-Search {
    if ($script:progress) { $script:progress.Cancel = $true }
}

function Add-Results {
    $batch = New-Object 'System.Collections.Generic.List[System.Windows.Forms.ListViewItem]'
    $r = $null
    while ($batch.Count -lt 3000 -and $script:results.TryDequeue([ref]$r)) {
        $it = New-Object System.Windows.Forms.ListViewItem($r.Name)
        [void]$it.SubItems.Add($r.Parent)
        [void]$it.SubItems.Add($(if ($r.LastWrite) { $r.LastWrite.ToString('yyyy/MM/dd HH:mm') } else { '' }))
        [void]$it.SubItems.Add($(if ($r.IsDir) { 'フォルダ' } else { 'ファイル' }))
        $it.Tag = $r
        $it.ToolTipText = $r.FullName
        $batch.Add($it)
    }
    if ($batch.Count -gt 0) {
        $list.BeginUpdate()
        $list.Items.AddRange($batch.ToArray())
        $list.EndUpdate()
    }
}

$timer.Add_Tick({
    if (-not $script:job) { $timer.Stop(); return }
    $finished = $script:handle.IsCompleted   # 先に見ておく（この後に入る結果はない）
    Add-Results
    $p = $script:progress
    $sec = '{0:N1}' -f $script:clock.Elapsed.TotalSeconds

    if (-not $finished -or -not $script:results.IsEmpty) {
        $statusText.Text = "検索中… $($p.Found) 件見つかりました（$($p.Scanned) フォルダを確認、$sec 秒）  $($p.Current)"
        return
    }

    $timer.Stop()
    try { [void]$script:job.EndInvoke($script:handle) } catch { if (-not $p.Error) { $p.Error = $_.Exception.Message } }
    $script:job.Dispose()
    $script:job = $null
    Set-Running $false

    $msg = if ($p.Cancel -and -not $p.Truncated) { '中止しました。' } else { '完了。' }
    $msg += " $($p.Found) 件（$($p.Scanned) フォルダを確認、$sec 秒）"
    if ($p.Truncated) { $msg += "  ※ $MaxResults 件に達したので途中で止めました。キーワードを増やして絞り込んでください。" }
    if ($p.Skipped -gt 0) { $msg += "  アクセスできないフォルダ $($p.Skipped) 件は飛ばしました。" }
    if ($p.Error) { $msg += "  エラー: $($p.Error)" }
    if ($p.Found -eq 0 -and -not $p.Cancel -and -not $p.Error) { $msg = "見つかりませんでした。（$($p.Scanned) フォルダを確認、$sec 秒）" }
    $statusText.Text = $msg
    if ($list.Items.Count -gt 0) { [void]$list.Focus(); $list.Items[0].Selected = $true; $list.Items[0].Focused = $true }
})

# ---- 結果の操作 ----
function Get-SelectedResult {
    if ($list.SelectedItems.Count -eq 0) { return $null }
    $list.SelectedItems[0].Tag
}

function Invoke-Safely([scriptblock]$action) {
    try { & $action }
    catch { [void][System.Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'フォルダ検索', 'OK', 'Warning') }
}

function Open-Selected {
    $r = Get-SelectedResult; if (-not $r) { return }
    Invoke-Safely {
        if ($r.IsDir) { Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $r.FullName) }
        else { Invoke-Item -LiteralPath $r.FullName }
    }
}
function Show-InExplorer {
    $r = Get-SelectedResult; if (-not $r) { return }
    Invoke-Safely { Start-Process -FilePath 'explorer.exe' -ArgumentList ('/select,"{0}"' -f $r.FullName) }
}
function Copy-SelectedPath {
    $r = Get-SelectedResult; if (-not $r) { return }
    Invoke-Safely {
        [System.Windows.Forms.Clipboard]::SetText($r.FullName)
        $statusText.Text = "コピーしました: $($r.FullName)"
    }
}

$miOpen.Add_Click({ Open-Selected })
$miReveal.Add_Click({ Show-InExplorer })
$miCopy.Add_Click({ Copy-SelectedPath })
$list.Add_DoubleClick({ Open-Selected })
$list.Add_KeyDown({
    param($s, $e)
    if ($e.KeyCode -eq 'Enter') { Open-Selected; $e.SuppressKeyPress = $true }
    elseif ($e.Control -and $e.KeyCode -eq 'C') { Copy-SelectedPath; $e.SuppressKeyPress = $true }
})

# 見出しクリックで並べ替え（もう一度押すと逆順）
$list.Add_ColumnClick({
    param($s, $e)
    if ($script:job) { return }   # 検索中は並べ替えない
    if ($script:sortCol -eq $e.Column) { $script:sortDesc = -not $script:sortDesc }
    else { $script:sortCol = $e.Column; $script:sortDesc = $false }
    $prop = switch ($e.Column) { 0 { 'Name' } 1 { 'FullName' } 2 { 'LastWrite' } 3 { 'IsDir' } }
    $items = @($list.Items | Sort-Object -Property { $_.Tag.$prop } -Descending:$script:sortDesc)
    $list.BeginUpdate()
    $list.Items.Clear()
    $list.Items.AddRange([System.Windows.Forms.ListViewItem[]]$items)
    $list.EndUpdate()
})

# ---- 入力欄・ボタン ----
$btnSearch.Add_Click({ if ($script:job) { Stop-Search } else { Start-Search } })
$btnBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '検索する場所を選んでください'
    if ([IO.Directory]::Exists($txtRoot.Text)) { $dlg.SelectedPath = $txtRoot.Text }
    if ($dlg.ShowDialog($form) -eq 'OK') { $txtRoot.Text = $dlg.SelectedPath; Save-Settings }
    $dlg.Dispose()
})
$enterSearches = {
    param($s, $e)
    if ($e.KeyCode -eq 'Enter') { $e.SuppressKeyPress = $true; if (-not $script:job) { Start-Search } }
}
$txtKey.Add_KeyDown($enterSearches)
$txtRoot.Add_KeyDown($enterSearches)

# エクスプローラーからフォルダをドラッグして場所に入れられる
$txtRoot.Add_DragEnter({
    param($s, $e)
    if ($e.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) { $e.Effect = 'Copy' }
})
$txtRoot.Add_DragDrop({
    param($s, $e)
    $paths = $e.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
    if ($paths -and $paths.Count -gt 0) {
        $p = $paths[0]
        if (-not [IO.Directory]::Exists($p)) { $p = [IO.Path]::GetDirectoryName($p) }
        $txtRoot.Text = $p
    }
})

$form.Add_KeyDown({
    param($s, $e)
    if ($e.KeyCode -eq 'Escape' -and $script:job) { Stop-Search; $e.SuppressKeyPress = $true }
    elseif ($e.Control -and $e.KeyCode -eq 'F') { [void]$txtKey.Focus(); $txtKey.SelectAll(); $e.SuppressKeyPress = $true }
})
$form.Add_Shown({ [void]$txtKey.Focus() })
$form.Add_FormClosing({
    $timer.Stop()
    Stop-Search
    if ($script:job) { try { $script:job.Stop() } catch { }; $script:job.Dispose() }
    Save-Settings
})

[void]$form.ShowDialog()
$form.Dispose()
