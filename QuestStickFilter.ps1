$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

[xml]$layout = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'QuestStickFilter.xaml'))
$reader = New-Object Xml.XmlNodeReader($layout)
$window = [Windows.Markup.XamlReader]::Load($reader)
$reader.Dispose()
$ui = @{}
foreach ($name in @('Header','LeftHand','RightHand','Calibrate','CenterX','CenterY','Register','Unregister',
    'Minimize','Close','TuningFields','LiveCharts','CurveChart','CurveSummary','EnabledToggle','Apply',
    'StatusDot','Connection','Notice')) {
    $ui[$name] = $window.FindName($name)
}
$brushes = @{}
function Brush($hex) {
    if (-not $brushes.ContainsKey($hex)) {
        $value = [Windows.Media.BrushConverter]::new().ConvertFromString($hex)
        $value.Freeze()
        $brushes[$hex] = $value
    }
    $brushes[$hex]
}
$culture = [Globalization.CultureInfo]::InvariantCulture
$handNames = @('左手', '右手')
$hands = @(
    @{Inner=25; Outer=100; Gamma=100; CenterX=0; CenterY=0}
    @{Inner=25; Outer=100; Gamma=100; CenterX=0; CenterY=0}
)
$selected = 0
$enabled = $true
$loading = $false
$installedPath = Join-Path $PSScriptRoot 'driver'
$vrPaths = Join-Path $env:LOCALAPPDATA 'openvr\openvrpaths.vrpath'
$settingsPath = Join-Path $PSScriptRoot 'settings.dat'
$statusMap = $null
$statusView = $null
$nextConnect = 0
$lastHeartbeat = 0
$lastHeartbeatAt = 0
$samples = @($null, $null)
$charts = @()
$fields = @(
    @{Key='Inner'; Label='内死区'; Min=0; Max=95; Scale=1; Unit='%'}
    @{Key='Outer'; Label='满幅半径'; Min=3; Max=100; Scale=1; Unit='%'}
    @{Key='Gamma'; Label='曲线指数 γ'; Min=25; Max=400; Scale=100; Unit=''}
)

function Set-Notice($message) {
    $ui.Notice.Text = $message
    $ui.Notice.ToolTip = $message
}

function Get-DriverRegistry {
    if (Test-Path -LiteralPath $vrPaths) {
        Get-Content -LiteralPath $vrPaths -Raw | ConvertFrom-Json
    }
}

function Find-RegisteredDriver($registry) {
    @($registry.external_drivers) | Where-Object {
        $_ -and (Test-Path -LiteralPath (Join-Path $_ 'bin\win64\driver_QuestStickFilter.dll'))
    } | Select-Object -First 1
}

function Resolve-SettingsPath {
    $registered = Find-RegisteredDriver (Get-DriverRegistry)
    if ($registered) {
        $script:settingsPath = Join-Path (Split-Path -Parent $registered.TrimEnd('\', '/')) 'settings.dat'
    } else {
        $script:settingsPath = Join-Path $PSScriptRoot 'settings.dat'
    }
}

function Invoke-DriverRegistration($action) {
    try {
        $registry = Get-DriverRegistry
        if (-not $registry) { throw '请先正常启动一次 SteamVR。' }
        $registered = Find-RegisteredDriver $registry
        if ($action -eq 'adddriver' -and $registered) {
            Set-Notice '驱动已注册，参数将保存到已注册的驱动目录。'
            return
        }
        if ($action -eq 'removedriver' -and -not $registered) {
            Set-Notice '当前没有已注册的 Quest 摇杆漂移修正驱动。'
            return
        }
        if ($action -eq 'adddriver' -and -not (Test-Path -LiteralPath (Join-Path $installedPath 'bin\win64\driver_QuestStickFilter.dll'))) {
            throw '驱动 DLL 缺失，请完整解压压缩包。'
        }
        $vrpathreg = $registry.runtime | ForEach-Object { Join-Path $_ 'bin\win64\vrpathreg.exe' } |
            Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
        if (-not $vrpathreg) { throw '找不到 SteamVR 的 vrpathreg.exe。' }
        $target = if ($action -eq 'adddriver') { $installedPath } else { $registered }
        $output = & $vrpathreg $action $target 2>&1 | Out-String
        if ($LASTEXITCODE) { throw "SteamVR 返回错误 $LASTEXITCODE。$output" }
        if ($action -eq 'adddriver') {
            Resolve-SettingsPath
            Set-Notice '已注册驱动。请完全退出并重新打开 SteamVR。'
        } else {
            Set-Notice '已注销驱动。重启 SteamVR 后生效。'
        }
    } catch { Set-Notice $_.Exception.Message }
}

function Test-Hand($hand) {
    $hand.Inner -ge 0 -and $hand.Inner -le 95 -and
    $hand.Outer -le 100 -and $hand.Outer - $hand.Inner -ge 3 -and
    $hand.Gamma -ge 25 -and $hand.Gamma -le 400 -and
    [Math]::Abs([long]$hand.CenterX) -le 75 -and [Math]::Abs([long]$hand.CenterY) -le 75
}

function Format-Field($value, $scale) {
    if ($scale -eq 1) { ([int]$value).ToString($culture) }
    else { ($value / [double]$scale).ToString('0.00', $culture) }
}

function Read-Editors {
    $draft = @{}
    foreach ($field in $fields) {
        $number = 0.0
        $ok = [double]::TryParse($field.Box.Text.Replace(',', '.'), [Globalization.NumberStyles]::Float, $culture, [ref]$number)
        if (-not $ok -or [double]::IsNaN($number) -or [double]::IsInfinity($number) -or
            $number * $field.Scale -lt $field.Min -or $number * $field.Scale -gt $field.Max) {
            throw "$($field.Label)超出范围。"
        }
        $draft[$field.Key] = [int][Math]::Round($number * $field.Scale)
    }
    foreach ($key in @('CenterX','CenterY')) {
        $number = 0
        if (-not [int]::TryParse($ui[$key].Text, [ref]$number) -or $number -lt -75 -or $number -gt 75) {
            throw '原点坐标应为 −75 到 75 之间的整数。'
        }
        $draft[$key] = $number
    }
    if (-not (Test-Hand $draft)) { throw '满幅半径至少要比内死区大 3 个百分点。' }
    $hands[$selected] = $draft
}

function Write-Settings {
    try {
        Read-Editors
        Resolve-SettingsPath
        $values = [Collections.Generic.List[int]]::new()
        $values.Add(1)
        $values.Add([int]$enabled)
        foreach ($hand in $hands) {
            foreach ($key in @('Inner','Outer','Gamma','CenterX','CenterY')) {
                $values.Add($hand[$key])
            }
        }
        $bytes = New-Object byte[] 48
        [Buffer]::BlockCopy($values.ToArray(), 0, $bytes, 0, $bytes.Length)
        $temporary = "$settingsPath.$PID.tmp"
        try {
            [IO.File]::WriteAllBytes($temporary, $bytes)
            if ([IO.File]::Exists($settingsPath)) { [IO.File]::Replace($temporary, $settingsPath, [NullString]::Value) }
            else { [IO.File]::Move($temporary, $settingsPath) }
        } finally {
            if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
        }
        Show-Editors
        Set-Notice '已保存。下一批摇杆数据会使用新设置。'
    } catch { Set-Notice $_.Exception.Message }
}

function Read-Settings {
    if (-not (Test-Path -LiteralPath $settingsPath)) { return }
    try {
        $bytes = [IO.File]::ReadAllBytes($settingsPath)
        if ($bytes.Length -ne 48) { throw '配置格式无效。' }
        $values = New-Object int[] 12
        [Buffer]::BlockCopy($bytes, 0, $values, 0, $bytes.Length)
        if ($values[0] -ne 1 -or $values[1] -notin 0,1) { throw '配置格式无效。' }
        $next = @()
        for ($i = 0; $i -lt 2; $i++) {
            $n = 2 + 5 * $i
            $hand = @{Inner=$values[$n]; Outer=$values[$n+1]; Gamma=$values[$n+2]; CenterX=$values[$n+3]; CenterY=$values[$n+4]}
            if (-not (Test-Hand $hand)) { throw '配置数值无效。' }
            $next += $hand
        }
        $script:hands = $next
        $script:enabled = $values[1] -eq 1
    } catch { Set-Notice $_.Exception.Message }
}

function New-Ring($canvas, $size, $stroke, $fill, $weight) {
    $ellipse = [Windows.Shapes.Ellipse]::new()
    $ellipse.Width = $size
    $ellipse.Height = $size
    if ($stroke) { $ellipse.Stroke = Brush $stroke }
    if ($fill) { $ellipse.Fill = Brush $fill }
    $ellipse.StrokeThickness = $weight
    [void]$canvas.Children.Add($ellipse)
    $ellipse
}

function Position-Ring($element, $cx, $cy) {
    [Windows.Controls.Canvas]::SetLeft($element, $cx - $element.Width / 2)
    [Windows.Controls.Canvas]::SetTop($element, $cy - $element.Height / 2)
}

function Add-Line($canvas, $x1, $y1, $x2, $y2, $color, $size=1) {
    $line = [Windows.Shapes.Line]::new()
    $line.X1=$x1; $line.Y1=$y1; $line.X2=$x2; $line.Y2=$y2
    $line.Stroke=Brush $color
    $line.StrokeThickness=$size
    [void]$canvas.Children.Add($line)
    $line
}

function New-Text($text, $size, $color) {
    $label = [Windows.Controls.TextBlock]::new()
    $label.Text = $text
    $label.FontSize = $size
    $label.Foreground = Brush $color
    $label
}

function Make-Chart($name, $column) {
    $card = [Windows.Controls.Border]::new()
    $card.CornerRadius = [Windows.CornerRadius]::new(17)
    $card.Background = Brush '#202022'
    $card.BorderBrush = Brush '#343437'
    $card.BorderThickness = [Windows.Thickness]::new(1)
    $card.Padding = [Windows.Thickness]::new(10,9,10,7)
    [Windows.Controls.Grid]::SetColumn($card,$column)
    [void]$ui.LiveCharts.Children.Add($card)
    $grid = [Windows.Controls.Grid]::new()
    foreach ($height in @('Auto','*','Auto')) {
        $row = [Windows.Controls.RowDefinition]::new()
        $row.Height = [Windows.GridLengthConverter]::new().ConvertFromString($height)
        [void]$grid.RowDefinitions.Add($row)
    }
    $card.Child = $grid
    $heading = New-Text $name 13 '#F1F1F2'
    $heading.FontWeight = [Windows.FontWeights]::SemiBold
    $heading.HorizontalAlignment = 'Center'
    [void]$grid.Children.Add($heading)
    $view = [Windows.Controls.Viewbox]::new()
    $view.Margin = [Windows.Thickness]::new(10,4,10,3)
    [Windows.Controls.Grid]::SetRow($view,1)
    [void]$grid.Children.Add($view)
    $canvas = [Windows.Controls.Canvas]::new()
    $canvas.Width=222; $canvas.Height=194; $canvas.ClipToBounds=$true
    $view.Child=$canvas
    $inner = New-Ring $canvas 0 '#64646A' '#303033' 1
    $outer = New-Ring $canvas 168 '#73737A' $null 1.2
    Position-Ring $outer 111 97
    $guide = New-Ring $canvas 84 '#3D3D41' $null 1
    Position-Ring $guide 111 97
    [void](Add-Line $canvas 19 97 203 97 '#3D3D41')
    [void](Add-Line $canvas 111 5 111 189 '#3D3D41')
    $center = New-Ring $canvas 5 $null '#77777E' 0
    $raw = New-Ring $canvas 7 $null '#D2D2D6' 0
    $processed = New-Ring $canvas 13 '#A9C9FF' $null 2
    $raw.Visibility='Collapsed'
    $processed.Visibility='Collapsed'
    $live = New-Text '等待摇杆输入' 11 '#A7A7AB'
    $live.HorizontalAlignment = 'Center'
    $live.TextAlignment = 'Center'
    [Windows.Controls.Grid]::SetRow($live,2)
    [void]$grid.Children.Add($live)
    @{Card=$card; Inner=$inner; Center=$center; Raw=$raw; Out=$processed; Live=$live}
}

function Draw-Charts {
    for ($i = 0; $i -lt 2; $i++) {
        $chart = $charts[$i]
        $hand = $hands[$i]
        $data = $samples[$i]
        $cx = 111 + .84 * $hand.CenterX
        $cy = 97 - .84 * $hand.CenterY
        $chart.Inner.Width = 1.68 * $hand.Inner
        $chart.Inner.Height = $chart.Inner.Width
        Position-Ring $chart.Inner $cx $cy
        Position-Ring $chart.Center $cx $cy
        if ($data -and $data.Seen) {
            Position-Ring $chart.Raw (111 + 84 * $data.RawX) (97 - 84 * $data.RawY)
            Position-Ring $chart.Out (111 + 84 * $data.OutX) (97 - 84 * $data.OutY)
            $chart.Raw.Visibility = 'Visible'
            $chart.Out.Visibility = 'Visible'
            $chart.Live.Text = "原始  {0:+0.00;-0.00;0.00}, {1:+0.00;-0.00;0.00}`n修正  {2:+0.00;-0.00;0.00}, {3:+0.00;-0.00;0.00}" -f
                $data.RawX, $data.RawY, $data.OutX, $data.OutY
        } else {
            $chart.Raw.Visibility = 'Collapsed'
            $chart.Out.Visibility = 'Collapsed'
            $chart.Live.Text = '等待摇杆输入'
        }
    }
}

function Draw-Curve {
    if (-not $curveLine) { return }
    $hand = $hands[$selected]
    $inner = $hand.Inner / 100.0
    $outer = [Math]::Max($inner + .03, $hand.Outer / 100.0)
    $gamma = $hand.Gamma / 100.0
    $ui.CurveSummary.Text = "$($handNames[$selected])  ·  γ $(Format-Field $hand.Gamma 100)"
    $points = [Windows.Media.PointCollection]::new()
    for ($i = 0; $i -le 100; $i++) {
        $magnitude = $i / 100.0
        $value = if ($enabled) {
            [Math]::Pow([Math]::Min(1.0,[Math]::Max(0.0,($magnitude-$inner)/($outer-$inner))),$gamma)
        } else { $magnitude }
        $points.Add([Windows.Point]::new(27 + 467 * $magnitude, 53 - 45 * $value))
    }
    $curveLine.Points = $points
    $deadLine.X1 = $deadLine.X2 = 27 + 467 * $inner
    $deadLine.Visibility = if ($enabled) { 'Visible' } else { 'Collapsed' }
}

function Show-Editors {
    $script:loading = $true
    try {
        $hand = $hands[$selected]
        foreach ($field in $fields) {
            $field.Slider.Value = $hand[$field.Key]
            $field.Box.Text = Format-Field $hand[$field.Key] $field.Scale
        }
        $ui.CenterX.Text = [string]$hand.CenterX
        $ui.CenterY.Text = [string]$hand.CenterY
        for ($i = 0; $i -lt 2; $i++) {
            $button = @($ui.LeftHand,$ui.RightHand)[$i]
            $button.Background = Brush $(if ($i -eq $selected) { '#353535' } else { '#252527' })
            $button.Foreground = Brush $(if ($i -eq $selected) { '#FFFFFF' } else { '#A7A7AB' })
            $button.BorderBrush = Brush $(if ($i -eq $selected) { '#77777E' } else { '#363638' })
            $charts[$i].Card.BorderBrush = Brush $(if ($i -eq $selected) { '#6A6A70' } else { '#343437' })
        }
        $ui.EnabledToggle.Content = if ($enabled) {'修正已启用'} else {'修正已关闭'}
        Draw-Charts
        Draw-Curve
    } finally { $script:loading = $false }
}

function Select-Hand($index) {
    if ($index -eq $selected) { return }
    try {
        Read-Editors
        $script:selected = $index
        Show-Editors
    } catch { Set-Notice $_.Exception.Message }
}

function Set-Origin {
    $sample = $samples[$selected]
    if (-not $sample -or -not $sample.Seen) {
        Set-Notice "还未收到$($handNames[$selected])摇杆输入。请连接 Quest 并唤醒手柄。"
        return
    }
    $x = [int][Math]::Round($sample.RawX * 100)
    $y = [int][Math]::Round($sample.RawY * 100)
    if ([Math]::Abs($x) -gt 75 -or [Math]::Abs($y) -gt 75) {
        Set-Notice '当前位置超出原点校准范围，请先松开摇杆。'
        return
    }
    $hands[$selected].CenterX=$x
    $hands[$selected].CenterY=$y
    $ui.CenterX.Text=[string]$x
    $ui.CenterY.Text=[string]$y
    Draw-Charts
    Set-Notice "已记录$($handNames[$selected])原点 ($x%, $y%)。点击「应用设置」生效。"
}

function Close-Telemetry {
    if ($statusView) { $statusView.Dispose() }
    if ($statusMap) { $statusMap.Dispose() }
    $script:statusView = $null
    $script:statusMap = $null
}

function Read-Telemetry {
    $now = [Diagnostics.Stopwatch]::GetTimestamp()
    if (-not $statusView) {
        if ($now -lt $nextConnect) { return }
        $script:nextConnect = $now + [Diagnostics.Stopwatch]::Frequency
        try {
            $script:statusMap = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting(
                'Local\QuestStickFilter.v1', [IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
            $script:statusView = $statusMap.CreateViewAccessor(0, 88, [IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
        } catch { Close-Telemetry; return }
    }
    $seq = $statusView.ReadInt32(0)
    if (($seq % 2) -ne 0) { return }
    $version = $statusView.ReadInt32(4)
    $heartbeat = $statusView.ReadUInt64(8)
    $captured = $statusView.ReadInt32(80)
    $data = @()
    for ($i = 0; $i -lt 2; $i++) {
        $base = 16 + 32 * $i
        $data += @{
            Seen = $statusView.ReadInt32($base)
            RawX = $statusView.ReadSingle($base + 4)
            RawY = $statusView.ReadSingle($base + 8)
            OutX = $statusView.ReadSingle($base + 12)
            OutY = $statusView.ReadSingle($base + 16)
            Tick = $statusView.ReadUInt64($base + 24)
        }
    }
    if ($seq -ne $statusView.ReadInt32(0)) { return }
    if ($heartbeat -ne $lastHeartbeat) {
        $script:lastHeartbeat = $heartbeat
        $script:lastHeartbeatAt = $now
    }
    if ($version -ne 1 -or $heartbeat -eq 0 -or $now - $lastHeartbeatAt -gt 2 * [Diagnostics.Stopwatch]::Frequency) {
        Close-Telemetry
        $script:samples = @($null,$null)
        $ui.Connection.Text = '等待 SteamVR 驱动'
        $ui.StatusDot.Fill = Brush '#8E8E94'
    } else {
        foreach ($sample in $data) {
            if ($heartbeat -gt $sample.Tick + 2000) { $sample.Seen = 0 }
        }
        $script:samples = $data
        $ui.Connection.Text = if ($captured) { "SteamVR 驱动在线 · 已捕获 $captured 组摇杆轴" } else { 'SteamVR 驱动在线 · 等待 Touch 输入' }
        $ui.StatusDot.Fill = Brush '#A9C9FF'
    }
    Draw-Charts
}

foreach ($w in @('*','10','*')) {
    $col = [Windows.Controls.ColumnDefinition]::new()
    $col.Width = [Windows.GridLengthConverter]::new().ConvertFromString($w)
    [void]$ui.LiveCharts.ColumnDefinitions.Add($col)
}
$charts = @((Make-Chart '左手' 0), (Make-Chart '右手' 2))
$canvas = $ui.CurveChart
[void](Add-Line $canvas 27 8 494 8 '#38383B')
[void](Add-Line $canvas 27 30.5 494 30.5 '#38383B')
[void](Add-Line $canvas 27 53 494 53 '#505056')
$deadLine = Add-Line $canvas 27 8 27 53 '#65656C'
$deadLine.StrokeDashArray = [Windows.Media.DoubleCollection]::new([double[]]@(2,3))
foreach ($item in @(@('100%',0,0),@('0%',4,43),@('0',27,55),@('100% 输入',452,55))) {
    $text = New-Text $item[0] 9 '#A7A7AB'
    [Windows.Controls.Canvas]::SetLeft($text,$item[1])
    [Windows.Controls.Canvas]::SetTop($text,$item[2])
    [void]$canvas.Children.Add($text)
}
$curveLine = [Windows.Shapes.Polyline]::new()
$curveLine.Stroke = Brush '#A9C9FF'
$curveLine.StrokeThickness = 1.6
$curveLine.StrokeLineJoin = 'Round'
[void]$canvas.Children.Add($curveLine)

$grid = $ui.TuningFields
foreach ($w in @('83','*','11','59','16')) {
    $col = [Windows.Controls.ColumnDefinition]::new()
    $col.Width = [Windows.GridLengthConverter]::new().ConvertFromString($w)
    [void]$grid.ColumnDefinitions.Add($col)
}
for ($i = 0; $i -lt $fields.Count; $i++) {
    $field = $fields[$i]
    $row = [Windows.Controls.RowDefinition]::new()
    $row.Height = [Windows.GridLength]::new(40)
    [void]$grid.RowDefinitions.Add($row)
    $label = New-Text $field.Label 12 '#DADADD'
    $label.VerticalAlignment = 'Center'
    $slider = [Windows.Controls.Slider]::new()
    $slider.Minimum = $field.Min
    $slider.Maximum = $field.Max
    [Windows.Automation.AutomationProperties]::SetName($slider, $field.Label)
    $box = [Windows.Controls.TextBox]::new()
    $box.MaxLength = 6
    [Windows.Automation.AutomationProperties]::SetName($box, "$($field.Label)数值")
    $unit = New-Text $field.Unit 11 '#A7A7AB'
    $unit.Margin = [Windows.Thickness]::new(5,0,0,0)
    $unit.VerticalAlignment = 'Center'
    $field.Slider=$slider
    $field.Box=$box
    $slider.Tag=$field
    $slider.Add_ValueChanged({
        param($sender,$event)
        if ($loading) { return }
        $definition = $sender.Tag
        $value = [int]$sender.Value
        $definition.Box.Text = Format-Field $value $definition.Scale
        $hands[$selected][$definition.Key] = $value
        Draw-Charts
        Draw-Curve
    })
    foreach ($item in @(@($label,0),@($slider,1),@($box,3),@($unit,4))) {
        [Windows.Controls.Grid]::SetRow($item[0],$i)
        [Windows.Controls.Grid]::SetColumn($item[0],$item[1])
        [void]$grid.Children.Add($item[0])
    }
}

$ui.LeftHand.Add_Click({ Select-Hand 0 })
$ui.RightHand.Add_Click({ Select-Hand 1 })
$ui.Calibrate.Add_Click({ Set-Origin })
$ui.EnabledToggle.Add_Click({
    $script:enabled = -not $enabled
    $ui.EnabledToggle.Content = if ($enabled) {'修正已启用'} else {'修正已关闭'}
    Draw-Curve
})
$ui.Apply.Add_Click({ Write-Settings })
$ui.Register.Add_Click({ Invoke-DriverRegistration 'adddriver' })
$ui.Unregister.Add_Click({ Invoke-DriverRegistration 'removedriver' })
$ui.Minimize.Add_Click({ $window.WindowState = 'Minimized' })
$ui.Close.Add_Click({ $window.Close() })
$ui.Header.Add_MouseLeftButtonDown({ if ($_.LeftButton -eq 'Pressed') { $window.DragMove() } })
$timer = [Windows.Threading.DispatcherTimer]::new()
$timer.Interval = [TimeSpan]::FromMilliseconds(100)
$timer.Add_Tick({ Read-Telemetry })
$window.Add_Closed({ $timer.Stop(); Close-Telemetry })
try { Resolve-SettingsPath; Read-Settings } catch { Set-Notice $_.Exception.Message }
Show-Editors
$timer.Start()
[void]$window.ShowDialog()
